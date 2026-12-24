import Darwin
import Foundation

protocol ManagedProcessError: Error {
    static var stopped: Self { get }
    static var invalidResponse: Self { get }
    static var timedOut: Self { get }
}

/// One reader owns the pipe for the entire CLI session, including sign-in and ACP exchanges.
@MainActor
final class ManagedProcess {
    let id = UUID()
    let process: Process
    let input: FileHandle
    private let sharesHelperGroup: Bool
    private let reader: DispatchSourceRead
    private var data = Data()
    private var invalidOutput = false
    private var status: Int32?
    private var closed = false
    private var changes: AsyncStream<Void>.Continuation?

    fileprivate init(process: Process, input: FileHandle, output: FileHandle, sharesHelperGroup: Bool) {
        self.process = process
        self.input = input
        self.sharesHelperGroup = sharesHelperGroup
        reader = DispatchSource.makeReadSource(fileDescriptor: output.fileDescriptor, queue: .main)
        reader.setCancelHandler { try? output.close() }
        reader.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.drainOutput() }
        }
        reader.activate()
        process.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                // The exit notification can beat the last read. Drain all remaining bytes
                // without waiting for EOF from descendants that inherited the write end.
                self.drainOutput()
                self.reader.cancel()
                self.status = child.terminationStatus
                self.changes?.yield()
            }
        }
    }

    private func drainOutput() {
        guard !reader.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(Int32(reader.handle), &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN { break }
            if count == 0 { reader.cancel(); break }
            guard count > 0, data.count + count <= 1_048_576 else {
                invalidOutput = true
                data.removeAll()
                reader.cancel()
                break
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        changes?.yield()
    }

    /// Wait for a complete response, a process exit, or the deadline. Notifications can
    /// coalesce because the parser sees the entire bounded buffer on each wakeup.
    func wait<T, Failure: ManagedProcessError>(
        timeout: TimeInterval, errors: Failure.Type, until result: (Data, Int32?) throws -> T?
    ) async throws -> T {
        guard !closed, changes == nil else { throw Failure.stopped }
        guard timeout.isFinite, timeout > 0 else { throw Failure.timedOut }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = signal
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            signal.finish()
        }
        defer {
            timer.cancel()
            changes = nil
            signal.finish()
        }
        signal.yield()
        for await _ in events {
            try Task.checkCancellation()
            guard !closed else { throw Failure.stopped }
            guard !invalidOutput else { throw Failure.invalidResponse }
            if let value = try result(data, status) { return value }
            if status != nil { throw Failure.stopped }
        }
        try Task.checkCancellation()
        throw Failure.timedOut
    }

    func waitForExit<Failure: ManagedProcessError>(
        timeout: TimeInterval, errors: Failure.Type
    ) async throws -> (data: Data, status: Int32) {
        try await wait(timeout: timeout, errors: errors) { data, status in
            status.map { (data, $0) }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        reader.cancel()
        try? input.close()
        ProcessSupport.terminate(process, sharesHelperGroup: sharesHelperGroup)
        data.removeAll()
        changes?.yield()
    }

    isolated deinit { close() }
}

enum ProcessSupport {
    private static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISO8601 = Date.ISO8601FormatStyle()

    private static let httpsURLRegex = try! NSRegularExpression(
        pattern: #"https://[^\s\x00-\x1f<>\"']+(?=[\s\x00-\x1f<>\"'])"#
    )

    nonisolated static func terminate(_ process: Process, sharesHelperGroup: Bool) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let group = !sharesHelperGroup && getpgid(pid) == pid
        _ = kill(group ? -pid : pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            guard process.isRunning else { return }
            _ = kill(group && getpgid(pid) == pid ? -pid : pid, SIGKILL)
        }
    }

    /// Configures `child` to launch `executable`, wrapping with the helper worker launcher when active.
    @MainActor
    static func configureWorkerLaunch(_ child: Process, executable: URL, arguments: [String]) -> Bool {
        // Scheduled and manual reads share a CLI. Utility I/O can stall past
        // the request deadline under disk load, even during startup.
        child.qualityOfService = .default
        if let launcher = CodexConnection.workerLauncherURL {
            child.executableURL = launcher
            child.arguments = ["--codex-worker", String(getpid()), String(getpgrp()), executable.path] + arguments
            return true
        }
        child.executableURL = executable
        child.arguments = arguments
        return false
    }

    /// Spawns a managed child process wired to stdin/stdout pipes and a nonblocking stdout reader.
    @MainActor
    static func spawnManaged(
        executable: URL,
        arguments: [String],
        directory: URL,
        environment: [String: String],
        combineStdErr: Bool = false,
        unavailableError: Error
    ) throws -> ManagedProcess {
        let child = Process()
        let sharedGroup = configureWorkerLaunch(child, executable: executable, arguments: arguments)
        child.currentDirectoryURL = directory
        child.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = combineStdErr ? stdout : FileHandle.nullDevice
        let fd = stdout.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw unavailableError }
        let managed = ManagedProcess(
            process: child,
            input: stdin.fileHandleForWriting,
            output: stdout.fileHandleForReading,
            sharesHelperGroup: sharedGroup
        )
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try child.run()
        } catch {
            managed.close()
            throw unavailableError
        }
        return managed
    }

    static func preparePrivateDirectory(_ url: URL, error: Error) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            guard try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw error
            }
        } else {
            try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Prepares an app-owned sign-in slot.
    static func prepareAccountDirectory(in accountRoot: URL, accountID: String, error: Error) throws -> URL {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { throw error }
        let directory = accountRoot.appendingPathComponent(accountID, isDirectory: true)
        for path in [accountRoot.deletingLastPathComponent(), accountRoot, directory] { try preparePrivateDirectory(path, error: error) }
        return directory
    }

    static func validateParentDirectories(of root: URL, error: Error) throws {
        let manager = FileManager.default
        for parent in [root.deletingLastPathComponent(), root] where manager.fileExists(atPath: parent.path) {
            guard try manager.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw error
            }
        }
    }

    static func pathEnvironment(executableURL: URL, inherited: [String: String]) -> String {
        let paths = [
            executableURL.deletingLastPathComponent().path,
            executableURL.resolvingSymlinksInPath().deletingLastPathComponent().path,
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ] + (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }

    static func executableURL(at path: String) -> URL? {
        let expanded = NSString(string: path).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard expanded.hasPrefix("/"),
              FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: expanded) else { return nil }
        return URL(fileURLWithPath: expanded)
    }

    static func parseISO8601Timestamp(_ string: String) -> Int? {
        guard let date = (try? fractionalISO8601.parse(string)) ?? (try? standardISO8601.parse(string)),
              date.timeIntervalSince1970 >= 0,
              date.timeIntervalSince1970 < Double(Int.max) else { return nil }
        return Int(date.timeIntervalSince1970)
    }

    static func firstHTTPSURL(in data: Data, matching validate: (String) -> URL?) -> URL? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in httpsURLRegex.matches(in: text, range: range) {
            if let range = Range(match.range, in: text), let url = validate(String(text[range])) {
                return url
            }
        }
        return nil
    }

    final class NoRedirectsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
