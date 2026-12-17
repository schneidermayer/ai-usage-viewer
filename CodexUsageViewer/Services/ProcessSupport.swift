import Darwin
import Foundation

/// Shared process wrapper for short-lived CLI invocations with a 1 MB stdout cap.
@MainActor
final class ManagedProcess {
    let id = UUID()
    let process: Process
    let input: FileHandle
    let output: FileHandle
    let sharesHelperGroup: Bool
    var data = Data()
    var overflow = false

    init(process: Process, input: FileHandle, output: FileHandle, sharesHelperGroup: Bool) {
        self.process = process
        self.input = input
        self.output = output
        self.sharesHelperGroup = sharesHelperGroup
    }

    func append(_ chunk: Data) {
        guard !overflow else { return }
        guard data.count + chunk.count <= 1_048_576 else { overflow = true; data.removeAll(); return }
        data.append(chunk)
    }

    func close() {
        output.readabilityHandler = nil
        try? input.close()
        try? output.close()
        ProcessSupport.terminate(process, sharesHelperGroup: sharesHelperGroup)
        data.removeAll()
    }

    deinit {
        output.readabilityHandler = nil
        try? input.close()
        try? output.close()
        ProcessSupport.terminate(process, sharesHelperGroup: sharesHelperGroup)
    }
}

enum ProcessSupport {
    private static let fractionalISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let standardISO8601 = ISO8601DateFormatter()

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
        if let launcher = CodexConnection.workerLauncherURL {
            child.executableURL = launcher
            child.arguments = ["--codex-worker", String(getpid()), String(getpgrp()), executable.path] + arguments
            return true
        }
        child.executableURL = executable
        child.arguments = arguments
        return false
    }

    /// Spawns a managed child process wired to stdin/stdout pipes and registers its readability handler.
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
        let managed = ManagedProcess(
            process: child,
            input: stdin.fileHandleForWriting,
            output: stdout.fileHandleForReading,
            sharesHelperGroup: sharedGroup
        )
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak managed] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            Task { @MainActor [weak managed] in managed?.append(data) }
        }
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
        guard let date = fractionalISO8601.date(from: string) ?? standardISO8601.date(from: string),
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
