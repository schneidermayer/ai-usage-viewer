import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

/// Claude Code owns browser sign-in, token renewal, and credential storage.
/// Account operations use an app-owned CLAUDE_CONFIG_DIR. Local identity uses only auth status.
@MainActor
final class ClaudeConnection: CodexAccountConnection {
    private let accountID: String
    private let executableURL: URL
    private let accountRoot: URL
    private let requestTimeout: TimeInterval
    private let loginTimeout: TimeInterval
    private let loadCredential: ((URL) async throws -> ClaudeOAuthCredential?)?
    private let fetchUsage: ((URLRequest) async throws -> (Data, HTTPURLResponse))?
    private let localConfigDirectory: URL?
    private var processes: [UUID: ManagedProcess] = [:]
    private var loginProcess: ManagedProcess?
    private var loginID: String?
    private var loginState: String?
    private var loginCodeSubmitted = false
    private var generation = UUID()
    private var userAgent: String?

    /// Refresh tokens work once. Within about five minutes of expiry any CLI command, even `auth status`, may
    /// spend the stored one and exit before saving its replacement. Renew earlier so that never comes up.
    private static let renewalLead: TimeInterval = 30 * 60
    private static let cliRenewalWindow: TimeInterval = 6 * 60
    /// The CLI gives the sign-in server 30 seconds. Leave it time to start, and to save the answer.
    private static let renewalTimeout: TimeInterval = 120
    private static var unfinishedCommands = 0
    /// Set while the Mac sleeps: a brief dark wake can end between spending a token and saving the next one.
    static var pausesRenewal = false

    nonisolated static var accountRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexUsageViewer/ClaudeAccounts", isDirectory: true)
    }

    init(accountID: String, executableURL: URL, accountRoot: URL = ClaudeConnection.accountRoot,
         requestTimeout: TimeInterval = 30, loginTimeout: TimeInterval = 900,
         loadCredential: ((URL) async throws -> ClaudeOAuthCredential?)? = nil,
         fetchUsage: ((URLRequest) async throws -> (Data, HTTPURLResponse))? = nil) {
        self.accountID = accountID
        self.executableURL = executableURL
        self.accountRoot = accountRoot
        self.requestTimeout = requestTimeout
        self.loginTimeout = loginTimeout
        self.loadCredential = loadCredential
        self.fetchUsage = fetchUsage
        self.localConfigDirectory = nil
    }

    private init(localIdentityExecutable: URL, configDirectory: URL, requestTimeout: TimeInterval) {
        accountID = "local-identity"
        executableURL = localIdentityExecutable
        accountRoot = configDirectory
        self.requestTimeout = requestTimeout
        loginTimeout = 0
        loadCredential = nil
        fetchUsage = nil
        localConfigDirectory = configDirectory
    }

    /// Ask the CLI for its default identity; never read or renew its credentials ourselves.
    static func readLocalIdentity(executableURL: URL, configDirectory: URL? = nil,
                                  requestTimeout: TimeInterval = 45) async throws -> CodexIdentity? {
        let directory = configDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let connection = ClaudeConnection(localIdentityExecutable: executableURL, configDirectory: directory,
                                          requestTimeout: requestTimeout)
        defer { connection.stop() }
        return try await connection.status()
    }

    func account() async throws -> CodexIdentity? {
        let attempt = generation
        if localConfigDirectory == nil { try await renewIfNeeded() }
        try ensureCurrent(attempt)
        return try await status()
    }

    private func status() async throws -> CodexIdentity? {
        let directory = try localConfigDirectory ?? prepareDirectory()
        let arguments = ["auth", "status", "--json"]
        // The default login can be due for renewal at any time, and only the CLI may renew it. Let it finish.
        let result = localConfigDirectory == nil
            ? try await run(arguments)
            : try await runToCompletion(arguments, timeout: requestTimeout)
        return try Self.identity(from: result.data, expectedDirectory: directory, exitCode: result.status)
    }

    static func identity(from data: Data, expectedDirectory: URL, exitCode: Int32) throws -> CodexIdentity? {
        struct Status: Decodable {
            let loggedIn: Bool
            let authMethod: String
            let email: String?
            let subscriptionType: String?
            let configDirectory: String?
        }
        guard data.count <= 1_048_576, let status = try? JSONDecoder().decode(Status.self, from: data) else {
            throw ClaudeConnectionError.invalidResponse
        }
        // v2.1.268+ reports the directory. Refuse older versions rather than risk a shared account.
        guard let reported = status.configDirectory,
              URL(fileURLWithPath: reported).standardizedFileURL.resolvingSymlinksInPath() == expectedDirectory.standardizedFileURL.resolvingSymlinksInPath() else {
            throw ClaudeConnectionError.outdatedCLI
        }
        guard status.loggedIn else { return nil }
        guard exitCode == 0, status.authMethod == "claude.ai" else { throw ClaudeConnectionError.subscriptionRequired }
        guard let email = status.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            throw ClaudeConnectionError.invalidResponse
        }
        return CodexIdentity(email: email, planType: status.subscriptionType, type: "claude")
    }

    func readLimits() async throws -> RateLimitsResponse {
        guard localConfigDirectory == nil else { throw ClaudeConnectionError.readOnly }
        let attempt = generation
        let directory = try prepareDirectory()
        guard var credential = try await credential(in: directory) else { throw ClaudeConnectionError.signInRequired }
        if credential.expiresAt.map({ $0 <= Date().addingTimeInterval(60) }) ?? true {
            credential = try await renew(credential, directory: directory)
        }
        if userAgent == nil {
            // The usage endpoint reports earned resets only to Claude Code's client identity.
            let version = try await cliVersion()
            userAgent = "claude-cli/\(version.range(of: #"\A[0-9A-Za-z.+-]{1,40}\z"#, options: .regularExpression) == nil ? "unknown" : version) (external, cli)"
        }
        try ensureCurrent(attempt)
        let (data, response) = try await usageRequest(token: credential.accessToken)
        try ensureCurrent(attempt)
        guard response.statusCode == 200 else {
            if response.statusCode == 401 || response.statusCode == 403 { throw ClaudeConnectionError.signInRequired }
            throw ClaudeConnectionError.http(response.statusCode)
        }
        var limits = try ClaudeUsageParser.parse(data)
        // Purchased credits are a separate prepaid balance, not monthly spend-limit headroom.
        // Billing data is optional so an unavailable balance never hides the plan's usage windows.
        do {
            let credits = try await readCredits(token: credential.accessToken, attempt: attempt)
            try ensureCurrent(attempt)
            limits.rateLimits.credits = credits
            if var primary = limits.rateLimitsByLimitId?["claude"] {
                primary.credits = credits
                limits.rateLimitsByLimitId?["claude"] = primary
            }
        } catch is CancellationError { throw CancellationError() }
        catch { try ensureCurrent(attempt) }
        return limits
    }

    private func cliVersion() async throws -> String {
        let output = try await run(["--version"]).data
        return String(decoding: output, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
    }

    private func renewIfNeeded() async throws {
        let directory = try prepareDirectory()
        guard let credential = try await credential(in: directory) else { return }
        func remaining() -> TimeInterval { credential.expiresAt?.timeIntervalSinceNow ?? 0 }
        guard remaining() <= Self.renewalLead else { return }
        do { _ = try await renew(credential, directory: directory) }
        catch {
            // The current token still works, and later passes try again before the CLI would step in.
            guard !(error is CancellationError), remaining() > Self.cliRenewalWindow else { throw error }
        }
    }

    private func renew(_ credential: ClaudeOAuthCredential, directory: URL) async throws -> ClaudeOAuthCredential {
        guard let refreshToken = credential.refreshToken, !refreshToken.isEmpty, !credential.scopes.isEmpty else {
            throw ClaudeConnectionError.signInRequired
        }
        guard !Self.pausesRenewal else { throw ClaudeConnectionError.renewalFailed }
        // Older versions ignore the account directory and would save over the default login.
        guard try await cliVersion().compare("2.1.268", options: .numeric) != .orderedAscending else {
            throw ClaudeConnectionError.outdatedCLI
        }
        // A CLI-supported refresh never opens a browser. Secrets remain in child memory, never argv or logs.
        let result = try await runToCompletion(["auth", "login", "--claudeai"], extraEnvironment: [
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN": refreshToken,
            "CLAUDE_CODE_OAUTH_SCOPES": credential.scopes.joined(separator: " "),
            // Without an access token the CLI also renews the stored login as it starts, sending this
            // single-use refresh token twice. The loser of that race can clear the login.
            "CLAUDE_CODE_OAUTH_TOKEN": credential.accessToken
        ], timeout: Self.renewalTimeout, combineStdErr: true)
        // The CLI clears a login that has ended. Judge the outcome by what it stored, not only by its exit code.
        guard let stored = try await self.credential(in: directory) else { throw ClaudeConnectionError.signInRequired }
        if stored.accessToken != credential.accessToken, let expiry = stored.expiresAt, expiry > Date() { return stored }
        // Only a refusal by the sign-in server ends the login. Offline and slow servers are worth another try.
        let refused = String(decoding: result.data, as: UTF8.self)
            .range(of: #"status code 40[01]\b|invalid_grant"#, options: .regularExpression) != nil
        throw refused ? ClaudeConnectionError.signInRequired : ClaudeConnectionError.renewalFailed
    }

    func beginLogin() async throws -> CodexLogin {
        guard localConfigDirectory == nil else { throw ClaudeConnectionError.readOnly }
        guard loginProcess == nil else { throw ClaudeConnectionError.loginInProgress }
        // Verify directory isolation before allowing the CLI to write any credentials.
        _ = try await status()
        // Claude Code 2.1.330+ shortens sign-in URLs by default, hiding the state needed to validate pasted codes.
        let process = try start(["auth", "login", "--claudeai"], extraEnvironment: ["CLAUDE_CODE_FULL_SIGN_IN_LINK": "1"])
        loginProcess = process
        let id = UUID().uuidString
        loginID = id
        loginState = nil
        loginCodeSubmitted = false
        do {
            let url: URL = try await process.wait(timeout: requestTimeout, errors: ClaudeConnectionError.self) { data, status in
                if let url = Self.loginURL(in: data) { return url }
                if status != nil { throw ClaudeConnectionError.loginFailed }
                return nil
            }
            guard loginID == id else { throw ClaudeConnectionError.stopped }
            return try preparedLogin(id: id, url: url)
        } catch {
            cleanup(process)
            guard loginID == id else { throw error }
            loginProcess = nil
            loginID = nil
            loginState = nil
            loginCodeSubmitted = false
            throw error
        }
    }

    private func preparedLogin(id: String, url: URL) throws -> CodexLogin {
        guard let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "state" })?.value, !state.isEmpty else { throw ClaudeConnectionError.invalidResponse }
        loginState = state
        return CodexLogin(loginId: id, authURL: url)
    }

    /// Send the one-time browser code only to this attempt's CLI stdin; never persist or echo it.
    func submitLoginCode(code: String, loginID: String) async throws {
        try Task.checkCancellation()
        guard self.loginID == loginID, let process = loginProcess, processes[process.id] != nil,
              process.process.isRunning, let expectedState = loginState else { throw ClaudeConnectionError.stopped }
        guard !loginCodeSubmitted else { throw ClaudeConnectionError.loginCodeAlreadySubmitted }
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: "#", omittingEmptySubsequences: false)
        guard value.utf8.count <= 8_192, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw ClaudeConnectionError.invalidLoginCode
        }
        guard parts[1] == expectedState else { throw ClaudeConnectionError.loginCodeMismatch }
        do { try process.input.write(contentsOf: Data((value + "\n").utf8)) }
        catch { throw ClaudeConnectionError.stopped }
        loginCodeSubmitted = true
    }

    func waitForLogin(loginID: String) async throws {
        guard self.loginID == loginID, let process = loginProcess else { throw ClaudeConnectionError.stopped }
        defer {
            cleanup(process)
            if self.loginID == loginID {
                self.loginProcess = nil; self.loginID = nil; self.loginState = nil; self.loginCodeSubmitted = false
            }
        }
        let result = try await process.waitForExit(timeout: loginTimeout, errors: ClaudeConnectionError.self)
        guard result.status == 0 else { throw ClaudeConnectionError.loginFailed }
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
        guard localConfigDirectory == nil else { throw ClaudeConnectionError.readOnly }
        if let loginID { await cancelLogin(loginID: loginID) }
        // Directory validation is also enforced before logout, so default credentials cannot be changed.
        _ = try await status()
        let result = try await run(["auth", "logout"])
        guard result.status == 0 else { throw ClaudeConnectionError.logoutFailed }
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
        guard generation == attempt else { throw ClaudeConnectionError.stopped }
    }

    private func prepareDirectory() throws -> URL {
        try ProcessSupport.prepareAccountDirectory(in: accountRoot, accountID: accountID, error: ClaudeConnectionError.invalidAccount)
    }

    private func start(_ arguments: [String], executable: URL? = nil, extraEnvironment: [String: String] = [:],
                       combineStdErr: Bool = false) throws -> ManagedProcess {
        if localConfigDirectory != nil {
            guard arguments == ["auth", "status", "--json"], executable == nil, extraEnvironment.isEmpty else {
                throw ClaudeConnectionError.readOnly
            }
        }
        let directory = try localConfigDirectory ?? prepareDirectory()
        let environment = (localConfigDirectory == nil
            ? Self.isolatedEnvironment(executableURL: executableURL, accountDirectory: directory)
            : Self.localIdentityEnvironment(executableURL: executableURL))
            .merging(extraEnvironment) { _, new in new }
        let captured = try ProcessSupport.spawnManaged(
            executable: executable ?? executableURL,
            arguments: arguments,
            directory: directory,
            environment: environment,
            combineStdErr: combineStdErr,
            unavailableError: ClaudeConnectionError.unavailable
        )
        processes[captured.id] = captured
        return captured
    }

    private func run(_ arguments: [String], executable: URL? = nil, extraEnvironment: [String: String] = [:]) async throws -> (data: Data, status: Int32) {
        let process = try start(arguments, executable: executable, extraEnvironment: extraEnvironment)
        defer { cleanup(process) }
        return try await process.waitForExit(timeout: requestTimeout, errors: ClaudeConnectionError.self)
    }

    /// Ending a renewal after the server has replaced the token, but before the CLI has saved it, signs the
    /// account out. Neither cancellation nor `stop()` reaches these commands; only their own timeout does.
    private func runToCompletion(_ arguments: [String], extraEnvironment: [String: String] = [:], timeout: TimeInterval,
                                 combineStdErr: Bool = false) async throws -> (data: Data, status: Int32) {
        let process = try start(arguments, extraEnvironment: extraEnvironment, combineStdErr: combineStdErr)
        processes.removeValue(forKey: process.id)
        Self.unfinishedCommands += 1
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Finishing a Claude sign-in check")
        return try await Task {
            defer {
                process.close()
                ProcessInfo.processInfo.endActivity(activity)
                Self.unfinishedCommands -= 1
            }
            return try await process.waitForExit(timeout: timeout, errors: ClaudeConnectionError.self)
        }.value
    }

    /// The helper's children end with it, so let a renewal save its result before exiting.
    static func finishCommands(within limit: Duration) async {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while unfinishedCommands > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func cleanup(_ process: ManagedProcess) {
        processes.removeValue(forKey: process.id)
        process.close()
    }

    private func credential(in directory: URL) async throws -> ClaudeOAuthCredential? {
        guard localConfigDirectory == nil else { throw ClaudeConnectionError.readOnly }
        if let loadCredential { return try await loadCredential(directory) }
        let service = Self.keychainService(for: directory)
        let result = try await run(["find-generic-password", "-a", Self.keychainAccount, "-w", "-s", service],
                                   executable: URL(fileURLWithPath: "/usr/bin/security"))
        if result.status == 0 { return try ClaudeOAuthCredential.parse(result.data) }
        // Only fall back when the scoped entry is absent; a locked Keychain isn't an absent login.
        guard result.status == 44 else { throw ClaudeConnectionError.keychainUnavailable }
        let file = directory.appendingPathComponent(".credentials.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 1_048_576 else { throw ClaudeConnectionError.invalidResponse }
        return try ClaudeOAuthCredential.parse(Data(contentsOf: file))
    }

    private func usageRequest(token: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")!)
        request.timeoutInterval = requestTimeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return try await apiRequest(request)
    }

    private func readCredits(token: String, attempt: UUID) async throws -> CreditBalance? {
        // Match Claude Code 2.1.325's read-only OAuth profile and prepaid/credits requests.
        var profile = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        profile.timeoutInterval = min(requestTimeout, 10)
        profile.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        profile.setValue("application/json", forHTTPHeaderField: "Content-Type")
        profile.setValue("application/json", forHTTPHeaderField: "Accept")
        profile.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        profile.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await apiRequest(profile)
        try ensureCurrent(attempt)
        guard response.statusCode == 200,
              let organization = ClaudeCreditParser.organization(from: data) else { return nil }

        var prepaid = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/organizations/\(organization)/prepaid/credits")!)
        prepaid.timeoutInterval = min(requestTimeout, 5)
        prepaid.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        prepaid.setValue(organization, forHTTPHeaderField: "x-organization-uuid")
        prepaid.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        prepaid.setValue("claude_code_cli", forHTTPHeaderField: "anthropic-client-platform")
        prepaid.setValue("application/json", forHTTPHeaderField: "Content-Type")
        prepaid.setValue("application/json", forHTTPHeaderField: "Accept")
        prepaid.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (balance, balanceResponse) = try await apiRequest(prepaid)
        try ensureCurrent(attempt)
        guard balanceResponse.statusCode == 200 else { return nil }
        return ClaudeCreditParser.parse(balance)
    }

    private func apiRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let fetchUsage {
            let result = try await fetchUsage(request)
            guard result.0.count <= 1_048_576 else { throw ClaudeConnectionError.invalidResponse }
            return result
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ProcessSupport.NoRedirectsDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, data.count <= 1_048_576 else { throw ClaudeConnectionError.invalidResponse }
            return (data, http)
        } catch is CancellationError { throw CancellationError() }
        catch let error as ClaudeConnectionError { throw error }
        catch { throw ClaudeConnectionError.network }
    }

    static var keychainAccount: String {
        let user = NSUserName()
        return user.range(of: #"\A[a-zA-Z0-9._-]+\z"#, options: .regularExpression) == nil ? "claude-code-user" : user
    }

    static func keychainService(for directory: URL) -> String {
        let normalized = directory.path.precomposedStringWithCanonicalMapping
        let hash = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-\(hash.prefix(8))"
    }

    static func credentialExists(accountID: String) -> Bool {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { return false }
        let directory = accountRoot.appendingPathComponent(accountID, isDirectory: true)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".credentials.json").path) { return true }
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService(for: directory),
                                    kSecAttrAccount as String: keychainAccount,
                                    kSecReturnAttributes as String: true,
                                    kSecUseAuthenticationContext as String: context]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// Forget only an explicitly removed app-owned slot, even when the CLI is unavailable.
    static func removeCredentials(accountID: String) throws {
        guard CodexUsageViewerConstants.accountIDs.contains(accountID) else { throw ClaudeConnectionError.invalidAccount }
        let directory = accountRoot.appendingPathComponent(accountID, isDirectory: true)
        try ProcessSupport.validateParentDirectories(of: accountRoot, error: ClaudeConnectionError.invalidAccount)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService(for: directory),
                                    kSecAttrAccount as String: keychainAccount]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ClaudeConnectionError.keychainUnavailable }
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    static func isolatedEnvironment(executableURL: URL, accountDirectory: URL,
                                    inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = inherited.filter { key, _ in
            let upper = key.uppercased()
            return !["CLAUDE", "ANTHROPIC_", "CODEX_", "OPENAI_", "CHATGPT_", "OAI_", "AZURE_OPENAI_", "USE_LOCAL_OAUTH", "USE_STAGING_OAUTH"].contains(where: upper.hasPrefix)
                && !["ACCESS_TOKEN", "BEARER_TOKEN", "NODE_OPTIONS", "BUN_OPTIONS", "NODE_EXTRA_CA_CERTS", "NODE_TLS_REJECT_UNAUTHORIZED"].contains(upper)
        }
        environment["CLAUDE_CONFIG_DIR"] = accountDirectory.path.precomposedStringWithCanonicalMapping
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["CLAUDE_CODE_SAFE_MODE"] = "1"
        environment["BROWSER"] = "/usr/bin/true"
        environment["NO_COLOR"] = "1"
        environment["PATH"] = ProcessSupport.pathEnvironment(executableURL: executableURL, inherited: inherited)
        return environment
    }

    static func localIdentityEnvironment(executableURL: URL,
                                          inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = isolatedEnvironment(executableURL: executableURL,
                                               accountDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude"),
                                               inherited: inherited)
        // Setting CLAUDE_CONFIG_DIR would select scoped storage, even for the default path.
        environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        return environment
    }

    static func locateExecutable(override: String?) -> URL? {
        locateExecutable(override: override, environment: ProcessInfo.processInfo.environment,
                         userDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func locateExecutable(override: String?, environment: [String: String], userDirectory: URL) -> URL? {
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ProcessSupport.executableURL(at: override.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let paths = (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/claude" }
            + [userDirectory.appendingPathComponent(".local/bin/claude").path, "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
               userDirectory.appendingPathComponent(".npm-global/bin/claude").path]
        if let found = paths.lazy.compactMap(ProcessSupport.executableURL).first { return found }
        let versions = userDirectory.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        let installed = (try? FileManager.default.contentsOfDirectory(at: versions, includingPropertiesForKeys: nil)) ?? []
        return installed.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
            .lazy.compactMap { ProcessSupport.executableURL(at: $0.appendingPathComponent("bin/claude").path) }.first
    }

    static func validatedLoginURL(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(),
              ["claude.ai", "claude.com", "console.anthropic.com", "platform.claude.com"].contains(host) else { return nil }
        return parts.url
    }

    static func loginURL(in data: Data) -> URL? {
        ProcessSupport.firstHTTPSURL(in: data) { candidate in
            guard let url = validatedLoginURL(candidate),
                  ["/oauth/authorize", "/cai/oauth/authorize"].contains(url.path) else { return nil }
            return url
        }
    }
}

struct ClaudeOAuthCredential {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let scopes: [String]

    static func parse(_ data: Data) throws -> ClaudeOAuthCredential? {
        struct OAuth: Decodable { let accessToken: String; let refreshToken: String?; let expiresAt: Double?; let scopes: [String]? }
        struct Document: Decodable { let claudeAiOauth: OAuth? }
        guard data.count <= 1_048_576, let doc = try? JSONDecoder().decode(Document.self, from: data) else {
            throw ClaudeConnectionError.invalidResponse
        }
        guard let oauth = doc.claudeAiOauth else { return nil }
        // Claude Code clears these fields when a refresh grant can no longer be used.
        if oauth.accessToken.isEmpty, oauth.refreshToken == "", oauth.expiresAt == 0 { return nil }
        guard !oauth.accessToken.isEmpty,
              oauth.accessToken.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              oauth.expiresAt.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw ClaudeConnectionError.invalidResponse }
        return Self(accessToken: oauth.accessToken, refreshToken: oauth.refreshToken,
                    expiresAt: oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) }, scopes: oauth.scopes ?? [])
    }
}

enum ClaudeCreditParser {
    /// Resolve the organization from the official profile for this same app-owned OAuth token.
    static func organization(from data: Data) -> String? {
        struct Account: Decodable { let uuid: String; let email: String }
        struct Organization: Decodable { let uuid: String }
        struct Profile: Decodable { let account: Account; let organization: Organization }
        guard data.count <= 1_048_576, let profile = try? JSONDecoder().decode(Profile.self, from: data),
              !profile.account.uuid.isEmpty, !profile.account.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.organization.uuid.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        return profile.organization.uuid
    }

    static func parse(_ data: Data) -> CreditBalance? {
        struct Balance: Decodable { let amount: Decimal; let currency: String }
        guard data.count <= 1_048_576, let prepaid = try? JSONDecoder().decode(Balance.self, from: data),
              !prepaid.amount.isNaN,
              prepaid.currency.range(of: #"\A[A-Za-z]{3}\z"#, options: .regularExpression) != nil else { return nil }
        let currency = prepaid.currency.uppercased()
        // Claude Code's balance formatter treats `amount` as minor units, with these
        // zero-decimal currencies; it never derives prepaid funds from a monthly cap.
        let divisor = ["JPY", "KRW", "VND"].contains(currency) ? Decimal(1) : Decimal(100)
        let amount = max(0, prepaid.amount) / divisor
        return CreditBalance(hasCredits: amount > 0, unlimited: false,
                             balance: NSDecimalNumber(decimal: amount).stringValue, currency: currency)
    }
}

enum ClaudeUsageParser {
    static func parse(_ data: Data) throws -> RateLimitsResponse {
        struct Window: Decodable { let utilization: Double; let resets_at: String? }
        struct Usage: Decodable {
            let five_hour: Window?
            let seven_day: Window?
            let seven_day_opus: Window?
            let seven_day_sonnet: Window?
        }
        // Model-scoped limits and earned resets are optional; a shape change leaves them unknown.
        struct Model: Decodable { let display_name: String? }
        struct Scope: Decodable { let model: Model? }
        struct Limit: Decodable { let kind: String?; let percent: Double?; let resets_at: String?; let scope: Scope? }
        struct Grant: Decodable { let resets_left: Int; let ends_at: String?; let paused: Bool?; let gives_back_weekly: Bool? }
        struct Resets: Decodable { let grants: [Grant]? }
        struct Extras: Decodable { let limits: [Limit]?; let cedar_ember: Resets? }
        guard data.count <= 1_048_576, let usage = try? JSONDecoder().decode(Usage.self, from: data) else {
            throw ClaudeConnectionError.invalidResponse
        }
        let extras = try? JSONDecoder().decode(Extras.self, from: data)
        func timestamp(_ string: String) throws -> Int {
            guard let value = ProcessSupport.parseISO8601Timestamp(string) else { throw ClaudeConnectionError.invalidResponse }
            return value
        }
        func window(_ value: Window?, minutes: Int) throws -> QuotaWindow? {
            guard let value else { return nil }
            guard value.utilization.isFinite, value.utilization >= 0 else { throw ClaudeConnectionError.invalidResponse }
            return QuotaWindow(usedPercent: value.utilization, windowDurationMins: minutes, resetsAt: try value.resets_at.map(timestamp))
        }
        // Earned resets: a Fable reset gives back Fable usage; all others refill regular limits.
        func resets(fable: Bool) throws -> RateLimitResetCredits? {
            guard let grants = extras?.cedar_ember?.grants else { return nil }
            let held = grants.filter { ($0.gives_back_weekly ?? false) == fable && !($0.paused ?? false) && $0.resets_left > 0 }
            return RateLimitResetCredits(availableCount: held.reduce(0) { $0 + $1.resets_left },
                                         earliestExpiresAt: try held.compactMap { try $0.ends_at.map(timestamp) }.min())
        }
        let primary = try UsageBucket(limitId: "claude", limitName: "Claude", primary: window(usage.five_hour, minutes: 300),
                                      secondary: window(usage.seven_day, minutes: 10_080))
        let fable = extras?.limits?.first {
            $0.kind == "weekly_scoped" && $0.scope?.model?.display_name?.lowercased().hasPrefix("fable") == true
        }
        var buckets = ["claude": primary]
        for (id, name, value) in [("claude_fable", "Fable", fable?.percent.map { Window(utilization: $0, resets_at: fable?.resets_at) }),
                                  ("claude_opus", "Opus", usage.seven_day_opus), ("claude_sonnet", "Sonnet", usage.seven_day_sonnet)] {
            if let quota = try? window(value, minutes: 10_080) { buckets[id] = UsageBucket(limitId: id, limitName: name, secondary: quota) }
        }
        return RateLimitsResponse(rateLimits: primary, rateLimitsByLimitId: buckets,
                                  rateLimitResetCredits: try? resets(fable: false), fableResetCredits: try? resets(fable: true))
    }
}

enum ClaudeConnectionError: LocalizedError, Equatable, ManagedProcessError {
    case invalidAccount, unavailable, outdatedCLI, invalidResponse, subscriptionRequired, signInRequired, renewalFailed
    case keychainUnavailable, network, stopped, timedOut, loginInProgress, loginFailed, logoutFailed
    case invalidLoginCode, loginCodeMismatch, loginCodeAlreadySubmitted, readOnly
    case http(Int)
    var errorDescription: String? {
        switch self {
        case .invalidAccount: return "This Claude account’s private sign-in folder is unavailable."
        case .readOnly: return "The local Claude identity connection is read-only."
        case .unavailable: return "Claude Code could not start. Choose its executable in Settings."
        case .outdatedCLI: return "Update Claude Code to version 2.1.268 or later to use isolated accounts."
        case .invalidResponse: return "Claude returned an unreadable response. Try refreshing."
        case .subscriptionRequired: return "Sign in with a Claude subscription account to read usage limits."
        case .signInRequired: return "Claude sign-in has expired or is unavailable."
        case .renewalFailed: return "Claude sign-in couldn’t be renewed yet. The app will keep trying."
        case .keychainUnavailable: return "Claude credentials are unavailable. Unlock your login Keychain and refresh."
        case .network: return "Claude usage could not be reached. Check your connection and refresh."
        case .stopped: return "The Claude connection closed. Try refreshing."
        case .timedOut: return "Claude took too long to respond. Try again."
        case .loginInProgress: return "Sign-in is already in progress for this Claude account."
        case .loginFailed: return "Claude sign-in did not complete. Start sign-in again."
        case .invalidLoginCode: return "Paste the complete authentication code, including the part after #."
        case .loginCodeMismatch: return "This code belongs to a different sign-in attempt. Use the browser link from this window."
        case .loginCodeAlreadySubmitted: return "The authentication code has already been submitted. Wait for sign-in to finish."
        case .logoutFailed: return "Claude could not disconnect this account. Try again."
        case .http(let code): return "Claude usage is unavailable (\(code)). Try refreshing later."
        }
    }
}
