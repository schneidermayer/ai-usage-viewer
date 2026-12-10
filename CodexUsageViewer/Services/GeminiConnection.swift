import Darwin
import Foundation
import Security

/// Antigravity CLI (`agy`) owns browser sign-in, token renewal, and Keychain storage.
/// Each app-owned account uses an isolated HOME under GeminiAccounts.
/// Local identity uses only read-only ACP initialize + session/list without touching credentials.
@MainActor
final class GeminiConnection: CodexAccountConnection {
    private let accountID: String
    private let executableURL: URL
    private let accountRoot: URL
    private let requestTimeout: TimeInterval
    private let loginTimeout: TimeInterval
    private let localUserDirectory: URL?
    private let keychainPassphrase: ((String) throws -> Data)?
    private var processes: [UUID: GeminiProcess] = [:]
    private var loginProcess: GeminiProcess?
    private var loginID: String?
    private var loginState: String?
    private var loginCodeSubmitted = false
    private var generation = UUID()

    private nonisolated static let keychainPassphraseService = "com.inndevs.codexusageviewer.gemini-keychain"

    nonisolated static var accountRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexUsageViewer/GeminiAccounts", isDirectory: true)
    }

    init(accountID: String, executableURL: URL, accountRoot: URL = GeminiConnection.accountRoot,
         requestTimeout: TimeInterval = 30, loginTimeout: TimeInterval = 900,
         keychainPassphrase: ((String) throws -> Data)? = nil) {
        self.accountID = accountID
        self.executableURL = executableURL
        self.accountRoot = accountRoot
        self.requestTimeout = requestTimeout
        self.loginTimeout = loginTimeout
        self.localUserDirectory = nil
        self.keychainPassphrase = keychainPassphrase
    }

    private init(localIdentityExecutable: URL, userDirectory: URL, requestTimeout: TimeInterval) {
        accountID = "local-gemini"
        executableURL = localIdentityExecutable
        accountRoot = userDirectory
        self.requestTimeout = requestTimeout
        loginTimeout = 0
        localUserDirectory = userDirectory
        keychainPassphrase = nil
    }

    /// Read the default local Gemini identity via read-only ACP initialize + session/list.
    static func readLocalIdentity(executableURL: URL, userDirectory: URL? = nil,
                                  requestTimeout: TimeInterval = 10) async throws -> CodexIdentity? {
        let home = userDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        let manager = FileManager.default
        let scopeFile = home.appendingPathComponent("Library/Application Support/antigravity/credential-user-scope")
        let cliDir = home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        var cliIsDir: ObjCBool = false
        let hasCliDir = manager.fileExists(atPath: cliDir.path, isDirectory: &cliIsDir) && cliIsDir.boolValue
        guard manager.fileExists(atPath: scopeFile.path) || hasCliDir else { return nil }
        let connection = GeminiConnection(localIdentityExecutable: executableURL, userDirectory: home,
                                          requestTimeout: requestTimeout)
        defer { connection.stop() }
        return try await connection.readLocalACPIdentity()
    }

    private func readLocalACPIdentity() async throws -> CodexIdentity? {
        guard let localUserDirectory else { throw GeminiConnectionError.readOnly }
        let logURL = try Self.makeTempLogFile()
        defer { try? FileManager.default.removeItem(at: logURL) }

        let process = try start(["acp", "--log-file", logURL.path], directory: localUserDirectory)
        defer { cleanup(process) }

        // Keep stdin open until the JSON-RPC response arrives; EOF cancels agy's keyring context.
        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientCapabilities": [:]]
        ])
        _ = try await waitForRPCResponse(id: 1, on: process)

        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 2, "method": "session/list",
            "params": ["cwd": NSTemporaryDirectory()]
        ])
        let listResponse = try await waitForRPCResponse(id: 2, on: process)
        cleanup(process)

        if let error = listResponse["error"] as? [String: Any], error["code"] as? Int == -32000 {
            return nil
        }
        guard let email = Self.readLogEmail(at: logURL) else { return nil }
        return CodexIdentity(email: email, planType: nil, type: "gemini")
    }

    func account() async throws -> CodexIdentity? {
        guard localUserDirectory == nil else { throw GeminiConnectionError.readOnly }
        let directory = try prepareDirectory()
        try await ensureIsolatedKeychain(in: directory)
        let logURL = try Self.makeTempLogFile()
        defer { try? FileManager.default.removeItem(at: logURL) }

        let process = try start(["acp", "--log-file", logURL.path], directory: directory)
        defer { cleanup(process) }

        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientCapabilities": [:]]
        ])
        _ = try await waitForRPCResponse(id: 1, on: process)

        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 2, "method": "session/new",
            "params": ["cwd": directory.path, "mcpServers": []]
        ])
        let sessionResponse = try await waitForRPCResponse(id: 2, on: process)

        if let error = sessionResponse["error"] as? [String: Any] {
            if error["code"] as? Int == -32000 { return nil }
            throw GeminiConnectionError.invalidResponse
        }
        guard let result = sessionResponse["result"] as? [String: Any] else {
            throw GeminiConnectionError.invalidResponse
        }
        if let sessionID = result["sessionId"] as? String, !sessionID.isEmpty {
            try? sendRPC(to: process, message: [
                "jsonrpc": "2.0", "id": 3, "method": "session/close",
                "params": ["sessionId": sessionID]
            ])
        }
        cleanup(process)

        let tierName = ((result["_meta"] as? [String: Any])?["antigravity"] as? [String: Any])?["tier"]
            .flatMap { $0 as? [String: Any] }?["name"] as? String
        let normalizedTier = tierName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let email = Self.readLogEmail(at: logURL) else {
            throw GeminiConnectionError.invalidResponse
        }
        return CodexIdentity(
            email: email,
            planType: (normalizedTier?.isEmpty == false) ? normalizedTier : nil,
            type: "gemini"
        )
    }

    func readLimits() async throws -> RateLimitsResponse {
        guard localUserDirectory == nil else { throw GeminiConnectionError.readOnly }
        let attempt = generation
        let directory = try prepareDirectory()
        try await ensureIsolatedKeychain(in: directory)
        let usageLogURL = try Self.makeTempLogFile()
        defer { try? FileManager.default.removeItem(at: usageLogURL) }

        let usageResult = try await run(["--log-file", usageLogURL.path, "usage", "--json"], directory: directory)
        try ensureCurrent(attempt)

        if usageResult.status != 0 {
            if Self.looksLikeSignInRequired(usageResult.data) { throw GeminiConnectionError.signInRequired }
            throw GeminiConnectionError.invalidResponse
        }

        var limits = try GeminiUsageParser.parse(usageResult.data)

        // Credits are optional so an unavailable balance never hides quota windows.
        do {
            let creditsLogURL = try Self.makeTempLogFile()
            defer { try? FileManager.default.removeItem(at: creditsLogURL) }
            let creditsResult = try await run(["--log-file", creditsLogURL.path, "-p", "/credits", "--output-format", "json"], directory: directory)
            try ensureCurrent(attempt)
            if creditsResult.status == 0, let credits = GeminiCreditParser.parse(creditsResult.data) {
                limits.rateLimits.credits = credits
                if var primary = limits.rateLimitsByLimitId?["gemini"] {
                    primary.credits = credits
                    limits.rateLimitsByLimitId?["gemini"] = primary
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { try ensureCurrent(attempt) }

        return limits
    }

    func beginLogin() async throws -> CodexLogin {
        guard localUserDirectory == nil else { throw GeminiConnectionError.readOnly }
        guard loginProcess == nil else { throw GeminiConnectionError.loginInProgress }
        let directory = try prepareDirectory()
        try await ensureIsolatedKeychain(in: directory)
        let process = try start(["acp", "--login"], directory: directory, combineStdErr: true)
        loginProcess = process
        let id = UUID().uuidString
        loginID = id
        loginState = nil
        loginCodeSubmitted = false
        let deadline = Date().addingTimeInterval(requestTimeout)
        do {
            while Date() < deadline {
                try Task.checkCancellation()
                guard loginID == id else { throw GeminiConnectionError.stopped }
                if let url = Self.loginURL(in: process.data) {
                    return try preparedLogin(id: id, url: url)
                }
                if process.overflow { throw GeminiConnectionError.invalidResponse }
                if !process.process.isRunning {
                    try await Task.sleep(for: .milliseconds(50))
                    if let url = Self.loginURL(in: process.data) { return try preparedLogin(id: id, url: url) }
                    throw GeminiConnectionError.loginFailed
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw GeminiConnectionError.timedOut
        } catch {
            cleanup(process)
            loginProcess = nil
            loginID = nil
            loginState = nil
            loginCodeSubmitted = false
            throw error
        }
    }

    private func preparedLogin(id: String, url: URL) throws -> CodexLogin {
        guard let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "state" })?.value, !state.isEmpty else {
            throw GeminiConnectionError.invalidResponse
        }
        loginState = state
        return CodexLogin(loginId: id, authURL: url)
    }

    /// Send the authorization code or callback URL only to this attempt's CLI stdin; never persist or echo it.
    func submitLoginCode(code: String, loginID: String) async throws {
        try Task.checkCancellation()
        guard self.loginID == loginID, let process = loginProcess, processes[process.id] != nil,
              process.process.isRunning, let expectedState = loginState else { throw GeminiConnectionError.stopped }
        guard !loginCodeSubmitted else { throw GeminiConnectionError.loginCodeAlreadySubmitted }
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 8_192,
              !value.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw GeminiConnectionError.invalidLoginCode
        }
        if let components = URLComponents(string: value),
           let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
           let returnedState = components.queryItems?.first(where: { $0.name == "state" })?.value {
            guard returnedState == expectedState else { throw GeminiConnectionError.loginCodeMismatch }
        }
        do { try process.input.write(contentsOf: Data((value + "\n").utf8)) }
        catch { throw GeminiConnectionError.stopped }
        loginCodeSubmitted = true
    }

    func waitForLogin(loginID: String) async throws {
        guard self.loginID == loginID, let process = loginProcess else { throw GeminiConnectionError.stopped }
        defer {
            cleanup(process)
            if self.loginID == loginID {
                self.loginProcess = nil; self.loginID = nil; self.loginState = nil; self.loginCodeSubmitted = false
            }
        }
        let result = try await wait(process, timeout: loginTimeout)
        guard result.status == 0 else { throw GeminiConnectionError.loginFailed }
    }

    func cancelLogin(loginID: String) async {
        guard self.loginID == loginID else { return }
        if let process = loginProcess { cleanup(process) }
        loginProcess = nil
        self.loginID = nil
        loginState = nil
        loginCodeSubmitted = false
    }

    func disconnect() async throws {
        guard localUserDirectory == nil else { throw GeminiConnectionError.readOnly }
        if let loginID { await cancelLogin(loginID: loginID) }
        let directory = try prepareDirectory()
        try await ensureIsolatedKeychain(in: directory)
        let logURL = try Self.makeTempLogFile()
        defer { try? FileManager.default.removeItem(at: logURL) }

        let process = try start(["acp", "--log-file", logURL.path], directory: directory)
        defer { cleanup(process) }

        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientCapabilities": [:]]
        ])
        _ = try await waitForRPCResponse(id: 1, on: process)

        try sendRPC(to: process, message: [
            "jsonrpc": "2.0", "id": 2, "method": "logout", "params": [:]
        ])
        let response = try await waitForRPCResponse(id: 2, on: process)
        if response["error"] != nil { throw GeminiConnectionError.logoutFailed }
    }

    func stop() {
        generation = UUID()
        for process in Array(processes.values) { cleanup(process) }
        loginProcess = nil
        loginID = nil
        loginState = nil
        loginCodeSubmitted = false
    }

    private func ensureCurrent(_ attempt: UUID) throws {
        try Task.checkCancellation()
        guard generation == attempt else { throw GeminiConnectionError.stopped }
    }

    private func prepareDirectory() throws -> URL {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { throw GeminiConnectionError.invalidAccount }
        let directory = accountRoot.appendingPathComponent(accountID, isDirectory: true)
        for path in [accountRoot.deletingLastPathComponent(), accountRoot, directory] {
            let manager = FileManager.default
            if manager.fileExists(atPath: path.path) {
                guard try manager.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeDirectory else {
                    throw GeminiConnectionError.invalidAccount
                }
            } else {
                try manager.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        return directory
    }

    /// Provision and unlock a private per-slot macOS Keychain under the slot's isolated HOME
    /// so `agy` never touches the user's login Keychain or triggers "Keychain Not Found".
    private func ensureIsolatedKeychain(in directory: URL) async throws {
        let resolvedHome = directory.standardizedFileURL.resolvingSymlinksInPath()
        let manager = FileManager.default
        let libraryDir = resolvedHome.appendingPathComponent("Library", isDirectory: true)
        let keychainsDir = libraryDir.appendingPathComponent("Keychains", isDirectory: true)
        let preferencesDir = libraryDir.appendingPathComponent("Preferences", isDirectory: true)
        for dir in [libraryDir, keychainsDir, preferencesDir] {
            if !manager.fileExists(atPath: dir.path) {
                try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }

        let keychainURL = keychainsDir.appendingPathComponent("gemini.keychain")
        let keychainDBURL = keychainsDir.appendingPathComponent("gemini.keychain-db")
        let passphrase = try loadSlotPassphrase()

        if !manager.fileExists(atPath: keychainURL.path), !manager.fileExists(atPath: keychainDBURL.path) {
            var created: SecKeychain?
            let createStatus = passphrase.withUnsafeBytes { buf in
                SecKeychainCreate(keychainURL.path, UInt32(buf.count), buf.baseAddress, false, nil, &created)
            }
            guard createStatus == errSecSuccess, let created else {
                throw GeminiConnectionError.keychainUnavailable
            }
            var settings = SecKeychainSettings(
                version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
                lockOnSleep: false,
                useLockInterval: false,
                lockInterval: UInt32(INT32_MAX)
            )
            _ = SecKeychainSetSettings(created, &settings)
        }

        var opened: SecKeychain?
        guard SecKeychainOpen(keychainURL.path, &opened) == errSecSuccess, let opened else {
            throw GeminiConnectionError.keychainUnavailable
        }
        let unlockStatus = passphrase.withUnsafeBytes { buf in
            SecKeychainUnlock(opened, UInt32(buf.count), buf.baseAddress, true)
        }
        guard unlockStatus == errSecSuccess else {
            throw GeminiConnectionError.keychainUnavailable
        }

        let securityPlistURL = preferencesDir.appendingPathComponent("com.apple.security.plist")
        if !manager.fileExists(atPath: securityPlistURL.path) {
            let securityTool = URL(fileURLWithPath: "/usr/bin/security")
            let defaultResult = try await runSystemUtility(securityTool, arguments: ["default-keychain", "-s", keychainURL.path], directory: resolvedHome)
            guard defaultResult.status == 0 else { throw GeminiConnectionError.keychainUnavailable }
            let listResult = try await runSystemUtility(securityTool, arguments: ["list-keychains", "-s", keychainURL.path], directory: resolvedHome)
            guard listResult.status == 0 else { throw GeminiConnectionError.keychainUnavailable }
        }
    }

    private func loadSlotPassphrase() throws -> Data {
        if let keychainPassphrase {
            return try keychainPassphrase(accountID)
        }
        return try Self.slotKeychainPassphrase(accountID: accountID)
    }

    private static func slotKeychainPassphrase(accountID: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainPassphraseService,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, !data.isEmpty {
            return data
        }
        guard status == errSecItemNotFound else {
            throw GeminiConnectionError.keychainUnavailable
        }
        var randomBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess else {
            throw GeminiConnectionError.keychainUnavailable
        }
        let encoded = Data(randomBytes).base64EncodedData()
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainPassphraseService,
            kSecAttrAccount as String: accountID,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: encoded
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw GeminiConnectionError.keychainUnavailable
        }
        return encoded
    }

    private func runSystemUtility(_ executable: URL, arguments: [String], directory: URL) async throws -> (data: Data, status: Int32) {
        let child = Process()
        var args = arguments
        child.executableURL = executable
        let sharedGroup = CodexConnection.workerLauncherURL != nil
        if let launcher = CodexConnection.workerLauncherURL {
            child.executableURL = launcher
            args = ["--codex-worker", String(getpid()), String(getpgrp()), executable.path] + args
        }
        child.arguments = args
        child.currentDirectoryURL = directory
        child.environment = Self.isolatedEnvironment(executableURL: executableURL, accountDirectory: directory)
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        let captured = GeminiProcess(process: child, input: stdin.fileHandleForWriting,
                                     output: stdout.fileHandleForReading, sharesHelperGroup: sharedGroup)
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak captured] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            Task { @MainActor [weak captured] in captured?.append(data) }
        }
        processes[captured.id] = captured
        do { try child.run() }
        catch { cleanup(captured); throw GeminiConnectionError.keychainUnavailable }
        defer { cleanup(captured) }
        return try await wait(captured, timeout: requestTimeout)
    }

    private func start(_ arguments: [String], directory: URL, combineStdErr: Bool = false) throws -> GeminiProcess {
        if localUserDirectory != nil {
            guard arguments.first == "acp", !arguments.contains("--login") else {
                throw GeminiConnectionError.readOnly
            }
        }
        let child = Process()
        var args = arguments
        child.executableURL = executableURL
        let sharedGroup = CodexConnection.workerLauncherURL != nil
        if let launcher = CodexConnection.workerLauncherURL {
            child.executableURL = launcher
            args = ["--codex-worker", String(getpid()), String(getpgrp()), executableURL.path] + args
        }
        child.arguments = args
        child.currentDirectoryURL = directory
        child.environment = localUserDirectory == nil
            ? Self.isolatedEnvironment(executableURL: executableURL, accountDirectory: directory)
            : Self.localIdentityEnvironment(executableURL: executableURL, homeDirectory: directory)
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = combineStdErr ? stdout : FileHandle.nullDevice
        let captured = GeminiProcess(process: child, input: stdin.fileHandleForWriting,
                                     output: stdout.fileHandleForReading, sharesHelperGroup: sharedGroup)
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        stdout.fileHandleForReading.readabilityHandler = { [weak captured] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            Task { @MainActor [weak captured] in captured?.append(data) }
        }
        processes[captured.id] = captured
        do { try child.run() }
        catch { cleanup(captured); throw GeminiConnectionError.unavailable }
        return captured
    }

    private func sendRPC(to process: GeminiProcess, message: [String: Any]) throws {
        guard process.process.isRunning else { throw GeminiConnectionError.stopped }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        do { try process.input.write(contentsOf: data) }
        catch { throw GeminiConnectionError.stopped }
    }

    private func waitForRPCResponse(id: Int, on process: GeminiProcess) async throws -> [String: Any] {
        let attempt = generation, deadline = Date().addingTimeInterval(requestTimeout)
        var framer = CodexRPCFramer()
        var cursor = 0
        while Date() < deadline {
            try ensureCurrent(attempt)
            guard processes[process.id] != nil else { throw GeminiConnectionError.stopped }
            if process.overflow { throw GeminiConnectionError.invalidResponse }
            if process.data.count > cursor {
                let chunk = process.data.subdata(in: cursor..<process.data.count)
                cursor = process.data.count
                let lines = (try? framer.append(chunk)) ?? []
                for line in lines {
                    if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       let responseID = object["id"] as? Int, responseID == id {
                        return object
                    }
                }
            }
            if !process.process.isRunning {
                try await Task.sleep(for: .milliseconds(50))
                try ensureCurrent(attempt)
                if process.data.count > cursor {
                    let chunk = process.data.subdata(in: cursor..<process.data.count)
                    cursor = process.data.count
                    let lines = (try? framer.append(chunk)) ?? []
                    for line in lines {
                        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                           let responseID = object["id"] as? Int, responseID == id {
                            return object
                        }
                    }
                }
                throw GeminiConnectionError.stopped
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw GeminiConnectionError.timedOut
    }

    private func run(_ arguments: [String], directory: URL) async throws -> (data: Data, status: Int32) {
        let process = try start(arguments, directory: directory)
        defer { cleanup(process) }
        return try await wait(process, timeout: requestTimeout)
    }

    private func wait(_ process: GeminiProcess, timeout: TimeInterval) async throws -> (data: Data, status: Int32) {
        let attempt = generation, deadline = Date().addingTimeInterval(timeout)
        while process.process.isRunning {
            try ensureCurrent(attempt)
            guard processes[process.id] != nil else { throw GeminiConnectionError.stopped }
            if process.overflow { throw GeminiConnectionError.invalidResponse }
            guard Date() < deadline else { throw GeminiConnectionError.timedOut }
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(50))
        try ensureCurrent(attempt)
        guard processes[process.id] != nil else { throw GeminiConnectionError.stopped }
        guard !process.overflow else { throw GeminiConnectionError.invalidResponse }
        return (process.data, process.process.terminationStatus)
    }

    private func cleanup(_ process: GeminiProcess) {
        processes.removeValue(forKey: process.id)
        process.close()
    }

    private static func makeTempLogFile() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aiuv-agy-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            throw GeminiConnectionError.unavailable
        }
        return url
    }

    private static func readLogEmail(at url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 2_097_152,
              let data = try? Data(contentsOf: url) else { return nil }
        return GeminiLogParser.email(from: data)
    }

    private static func looksLikeSignInRequired(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8)?.lowercased() else { return false }
        return text.contains("please sign in") || text.contains("authentication required")
    }

    static func credentialExists(accountID: String) -> Bool {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { return false }
        let scopeFile = accountRoot.appendingPathComponent(accountID, isDirectory: true)
            .appendingPathComponent("Library/Application Support/antigravity/credential-user-scope")
        return FileManager.default.fileExists(atPath: scopeFile.path)
    }

    /// Forget only an explicitly removed app-owned slot, even when the CLI is unavailable.
    static func removeCredentials(accountID: String) throws {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { throw GeminiConnectionError.invalidAccount }
        let manager = FileManager.default
        let directory = accountRoot.appendingPathComponent(accountID, isDirectory: true)
        for parent in [accountRoot.deletingLastPathComponent(), accountRoot] where manager.fileExists(atPath: parent.path) {
            guard try manager.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw GeminiConnectionError.invalidAccount
            }
        }
        if manager.fileExists(atPath: directory.path) {
            try manager.removeItem(at: directory)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainPassphraseService,
            kSecAttrAccount as String: accountID
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    static func isolatedEnvironment(executableURL: URL, accountDirectory: URL,
                                    inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = sanitizedEnvironment(executableURL: executableURL, inherited: inherited)
        environment["HOME"] = accountDirectory.path
        return environment
    }

    static func localIdentityEnvironment(executableURL: URL,
                                         homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                         inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = sanitizedEnvironment(executableURL: executableURL, inherited: inherited)
        environment["HOME"] = homeDirectory.path
        return environment
    }

    private static func sanitizedEnvironment(executableURL: URL, inherited: [String: String]) -> [String: String] {
        var environment = inherited.filter { key, _ in
            let upper = key.uppercased()
            return !["GEMINI_", "GOOGLE_", "AGY_", "ANTIGRAVITY_", "CLAUDE", "ANTHROPIC_", "CODEX_", "OPENAI_", "CHATGPT_", "OAI_", "AZURE_OPENAI_", "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH"].contains(where: upper.hasPrefix)
                && !["ACCESS_TOKEN", "BEARER_TOKEN", "NODE_OPTIONS", "BUN_OPTIONS", "NODE_EXTRA_CA_CERTS", "NODE_TLS_REJECT_UNAUTHORIZED"].contains(upper)
        }
        environment["BROWSER"] = "/usr/bin/true"
        environment["NO_COLOR"] = "1"
        let paths = [executableURL.deletingLastPathComponent().path,
                     executableURL.resolvingSymlinksInPath().deletingLastPathComponent().path,
                     "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            + (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        environment["PATH"] = paths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }

    static func locateExecutable(override: String?) -> URL? {
        locateExecutable(override: override, environment: ProcessInfo.processInfo.environment,
                         userDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func locateExecutable(override: String?, environment: [String: String], userDirectory: URL) -> URL? {
        func candidate(_ path: String) -> URL? {
            let expanded = NSString(string: path).expandingTildeInPath
            var directory: ObjCBool = false
            guard expanded.hasPrefix("/"), FileManager.default.fileExists(atPath: expanded, isDirectory: &directory),
                  !directory.boolValue, FileManager.default.isExecutableFile(atPath: expanded) else { return nil }
            return URL(fileURLWithPath: expanded)
        }
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return candidate(override.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let paths = (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/agy" }
            + [userDirectory.appendingPathComponent(".local/bin/agy").path,
               "/opt/homebrew/bin/agy",
               "/usr/local/bin/agy"]
        return paths.lazy.compactMap(candidate).first
    }

    static func validatedLoginURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), host == "accounts.google.com",
              parts.path == "/o/oauth2/auth",
              let state = parts.queryItems?.first(where: { $0.name == "state" })?.value, !state.isEmpty else {
            return nil
        }
        return parts.url
    }

    static func loginURL(in data: Data) -> URL? {
        guard let text = String(data: data, encoding: .utf8),
              // A URL is complete only after its whitespace or terminal-escape delimiter arrives.
              let expression = try? NSRegularExpression(pattern: #"https://[^\s\x00-\x1f<>\"']+(?=[\s\x00-\x1f<>\"'])"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).lazy.compactMap { match -> URL? in
            guard let range = Range(match.range, in: text) else { return nil }
            return validatedLoginURL(String(text[range]))
        }.first
    }
}

enum GeminiLogParser {
    static func email(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              let expression = try? NSRegularExpression(pattern: #"applyAuthResult:\s*email=([^\s,]+)"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        for match in expression.matches(in: text, range: range).reversed() {
            guard match.numberOfRanges >= 2, let emailRange = Range(match.range(at: 1), in: text) else { continue }
            let email = String(text[emailRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !email.isEmpty, email.contains("@") { return email }
        }
        return nil
    }
}

enum GeminiCreditParser {
    static func parse(_ data: Data) -> CreditBalance? {
        struct CreditData: Decodable { let remaining_credits: Decimal? }
        struct Command: Decodable { let data: CreditData? }
        struct Envelope: Decodable { let status: String?; let command: Command? }
        guard data.count <= 1_048_576,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.status == "SUCCESS",
              let amount = envelope.command?.data?.remaining_credits,
              !amount.isNaN, amount >= 0 else { return nil }
        return CreditBalance(
            hasCredits: amount > 0,
            unlimited: false,
            balance: NSDecimalNumber(decimal: amount).stringValue,
            currency: nil
        )
    }
}

enum GeminiUsageParser {
    static func parse(_ data: Data) throws -> RateLimitsResponse {
        struct Bucket: Decodable {
            let id: String?
            let name: String?
            let window: String?
            let remaining_fraction: Double
            let reset_time: String?
        }
        struct Group: Decodable {
            let name: String
            let buckets: [Bucket]
        }
        struct UsageData: Decodable {
            let groups: [Group]
        }
        struct Command: Decodable {
            let data: UsageData?
        }
        struct Envelope: Decodable {
            let status: String?
            let error: String?
            let command: Command?
        }

        guard data.count <= 1_048_576,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw GeminiConnectionError.invalidResponse
        }
        if envelope.status != "SUCCESS" {
            let message = envelope.error?.lowercased() ?? ""
            if message.contains("sign in") || message.contains("authentication required") {
                throw GeminiConnectionError.signInRequired
            }
            throw GeminiConnectionError.invalidResponse
        }
        guard let groups = envelope.command?.data?.groups, !groups.isEmpty else {
            throw GeminiConnectionError.invalidResponse
        }

        func timestamp(_ string: String) throws -> Int {
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = format.date(from: string) ?? ISO8601DateFormatter().date(from: string),
                  date.timeIntervalSince1970 >= 0, date.timeIntervalSince1970 < Double(Int.max) else {
                throw GeminiConnectionError.invalidResponse
            }
            return Int(date.timeIntervalSince1970)
        }

        func quotaWindow(from bucket: Bucket) throws -> QuotaWindow {
            guard bucket.remaining_fraction.isFinite,
                  bucket.remaining_fraction >= -0.001,
                  bucket.remaining_fraction <= 1.001 else {
                throw GeminiConnectionError.invalidResponse
            }
            let clampedRemaining = max(0.0, min(1.0, bucket.remaining_fraction))
            let usedPercent = (1.0 - clampedRemaining) * 100.0
            let durationMins: Int? = switch bucket.window?.lowercased() {
            case "5h": 300
            case "weekly": 10_080
            default: nil
            }
            let resetsAt = try bucket.reset_time.flatMap { $0.isEmpty ? nil : try timestamp($0) }
            return QuotaWindow(usedPercent: usedPercent, windowDurationMins: durationMins, resetsAt: resetsAt)
        }

        func makeUsageBucket(id: String, name: String, from group: Group) throws -> UsageBucket {
            var fiveHour: QuotaWindow?
            var weekly: QuotaWindow?
            for item in group.buckets {
                let window = try quotaWindow(from: item)
                if item.window?.lowercased() == "5h" || (window.windowDurationMins == nil && fiveHour == nil) {
                    fiveHour = window
                } else {
                    weekly = window
                }
            }
            return UsageBucket(limitId: id, limitName: name, primary: fiveHour, secondary: weekly)
        }

        let primaryIndex = groups.firstIndex(where: { $0.name.lowercased().contains("gemini") }) ?? 0
        let primary = try makeUsageBucket(id: "gemini", name: "Gemini", from: groups[primaryIndex])

        var bucketsByID: [String: UsageBucket] = ["gemini": primary]
        for (index, group) in groups.enumerated() where index != primaryIndex {
            let slug = group.name.lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            let id = slug.isEmpty ? "gemini_group_\(index)" : "gemini_\(slug)"
            bucketsByID[id] = try makeUsageBucket(id: id, name: group.name, from: group)
        }

        return RateLimitsResponse(rateLimits: primary, rateLimitsByLimitId: bucketsByID)
    }
}

enum GeminiConnectionError: LocalizedError, Equatable {
    case invalidAccount, unavailable, invalidResponse, signInRequired, keychainUnavailable
    case stopped, timedOut, loginInProgress, loginFailed, logoutFailed
    case invalidLoginCode, loginCodeMismatch, loginCodeAlreadySubmitted, readOnly

    var errorDescription: String? {
        switch self {
        case .invalidAccount: return "This Gemini account’s private sign-in folder is unavailable."
        case .readOnly: return "The local Gemini identity connection is read-only."
        case .unavailable: return "Antigravity CLI (agy) could not start. Choose its executable in Settings."
        case .invalidResponse: return "Gemini returned an unreadable response. Try refreshing."
        case .signInRequired: return "Gemini sign-in has expired or is unavailable."
        case .keychainUnavailable: return "Gemini’s private Keychain could not be opened. Unlock your login Keychain and refresh."
        case .stopped: return "The Gemini connection closed. Try refreshing."
        case .timedOut: return "Gemini took too long to respond. Try again."
        case .loginInProgress: return "Sign-in is already in progress for this Gemini account."
        case .loginFailed: return "Gemini sign-in did not complete. Start sign-in again."
        case .invalidLoginCode: return "Paste the authorization code or callback URL from Google."
        case .loginCodeMismatch: return "This authorization link belongs to a different sign-in attempt. Use the link from this window."
        case .loginCodeAlreadySubmitted: return "The authorization code has already been submitted. Wait for sign-in to finish."
        case .logoutFailed: return "Gemini could not disconnect this account. Try again."
        }
    }
}

@MainActor
private final class GeminiProcess {
    let id = UUID()
    let process: Process
    let input: FileHandle
    let output: FileHandle
    let sharesHelperGroup: Bool
    var data = Data()
    var overflow = false

    init(process: Process, input: FileHandle, output: FileHandle, sharesHelperGroup: Bool) {
        self.process = process; self.input = input; self.output = output; self.sharesHelperGroup = sharesHelperGroup
    }

    func append(_ chunk: Data) {
        guard !overflow else { return }
        guard data.count + chunk.count <= 1_048_576 else { overflow = true; data.removeAll(); return }
        data.append(chunk)
    }

    func close() {
        output.readabilityHandler = nil
        try? input.close(); try? output.close()
        Self.terminate(process, sharesHelperGroup: sharesHelperGroup)
        data.removeAll()
    }

    private nonisolated static func terminate(_ process: Process, sharesHelperGroup: Bool) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let group = !sharesHelperGroup && getpgid(pid) == pid
        _ = kill(group ? -pid : pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            guard process.isRunning else { return }
            _ = kill(group && getpgid(pid) == pid ? -pid : pid, SIGKILL)
        }
    }

    deinit {
        output.readabilityHandler = nil
        try? input.close(); try? output.close()
        Self.terminate(process, sharesHelperGroup: sharesHelperGroup)
    }
}
