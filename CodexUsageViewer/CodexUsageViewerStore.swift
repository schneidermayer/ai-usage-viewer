import AppKit
import Combine
import Foundation
import WidgetKit

struct PendingLogin: Identifiable, Codable, Sendable {
    var id: String
    var accountName: String
    var authURL: URL?
    var isWaiting: Bool
    var error: String?
    var attemptID: String? = nil
    var isSubmittingCode = false
}

@MainActor
struct CodexUsageViewerStoreDependencies {
    var loadSnapshot: () -> UsageSnapshot
    var saveSnapshot: (UsageSnapshot) throws -> Void
    var reloadWidgets: () -> Void
    var locateExecutable: (String?) -> URL?
    var makeConnection: (String, URL) -> any CodexAccountConnection
    var credentialExists: (String) -> Bool
    var discoverChromeProfiles: () -> [ChromeProfile]
    var now: () -> Date
    var readLocalIdentity: (URL) async throws -> CodexIdentity?
    var locateClaudeExecutable: (String?) -> URL? = { ClaudeConnection.locateExecutable(override: $0) }
    var makeClaudeConnection: (String, URL) -> any CodexAccountConnection = { ClaudeConnection(accountID: $0, executableURL: $1) }
    var claudeCredentialExists: (String) -> Bool = { ClaudeConnection.credentialExists(accountID: $0) }
    var readLocalClaudeIdentity: (URL) async throws -> CodexIdentity? = { _ in nil }
    var locateGeminiExecutable: (String?) -> URL? = { GeminiConnection.locateExecutable(override: $0) }
    var makeGeminiConnection: (String, URL) -> any CodexAccountConnection = { GeminiConnection(accountID: $0, executableURL: $1) }
    var geminiCredentialExists: (String) -> Bool = { GeminiConnection.credentialExists(accountID: $0) }
    var readLocalGeminiIdentity: (URL) async throws -> CodexIdentity? = { _ in nil }
    var removeCredentials: (String, AccountProvider) async throws -> Void = { _, _ in }

    func locateExecutable(for provider: AccountProvider, override: String?) -> URL? {
        switch provider {
        case .codex: locateExecutable(override)
        case .claude: locateClaudeExecutable(override)
        case .gemini: locateGeminiExecutable(override)
        }
    }

    func makeConnection(for provider: AccountProvider, accountID: String, executable: URL) -> any CodexAccountConnection {
        switch provider {
        case .codex: makeConnection(accountID, executable)
        case .claude: makeClaudeConnection(accountID, executable)
        case .gemini: makeGeminiConnection(accountID, executable)
        }
    }

    func credentialExists(for provider: AccountProvider, accountID: String) -> Bool {
        switch provider {
        case .codex: credentialExists(accountID)
        case .claude: claudeCredentialExists(accountID)
        case .gemini: geminiCredentialExists(accountID)
        }
    }

    func readLocalIdentity(for provider: AccountProvider, executable: URL) async throws -> CodexIdentity? {
        switch provider {
        case .codex: try await readLocalIdentity(executable)
        case .claude: try await readLocalClaudeIdentity(executable)
        case .gemini: try await readLocalGeminiIdentity(executable)
        }
    }

    static var live: Self {
        Self(loadSnapshot: SharedSnapshotStore.load, saveSnapshot: SharedSnapshotStore.save,
             reloadWidgets: { WidgetCenter.shared.reloadAllTimelines() },
             locateExecutable: CodexConnection.locateExecutable,
             makeConnection: { CodexConnection(accountID: $0, executableURL: $1) },
             credentialExists: { id in
                 guard CodexUsageViewerConstants.accountIDs.contains(id) else { return false }
                 let root = FileManager.default.homeDirectoryForCurrentUser
                     .appendingPathComponent("Library/Application Support/CodexUsageViewer/Accounts")
                 return FileManager.default.fileExists(atPath: root.appendingPathComponent(id).appendingPathComponent("auth.json").path)
             }, discoverChromeProfiles: ChromeProfile.discover, now: Date.init,
             readLocalIdentity: { try await CodexConnection.readLocalIdentity(executableURL: $0) },
             readLocalClaudeIdentity: { try await ClaudeConnection.readLocalIdentity(executableURL: $0) },
             readLocalGeminiIdentity: { try await GeminiConnection.readLocalIdentity(executableURL: $0) },
             removeCredentials: { id, provider in
                 // stop() terminates workers and escalates after one second. Let them exit before deleting sign-ins.
                 try await Task.sleep(for: .milliseconds(1_200))
                 switch provider {
                 case .codex: try CodexConnection.removeCredentials(accountID: id)
                 case .claude: try ClaudeConnection.removeCredentials(accountID: id)
                 case .gemini: try GeminiConnection.removeCredentials(accountID: id)
                 }
             })
    }
}

@MainActor
final class CodexUsageViewerStore: ObservableObject {
    private struct LocalIdentityState {
        var email: String?
        var checkedAt: Date?
        var status: String?
    }

    @Published var accounts: [AccountSnapshot]
    @Published var isRefreshing = false
    @Published var isDemo = false
    @Published var errorMessage: String?
    @Published var login: PendingLogin?
    @Published private(set) var backgroundStatus = "Background updates are managed by macOS."
    @Published private(set) var backgroundNeedsApproval = false
    @Published private(set) var backgroundConnected = false
    @Published private var localIdentities: [AccountProvider: LocalIdentityState] = [:]
    @Published private var executablePaths: [AccountProvider: String] = [:]
    @Published private(set) var availableProviders: [AccountProvider: Bool] = [:]
    @Published private(set) var chromeProfiles: [ChromeProfile]
    @Published private(set) var busyAccountIDs: Set<String> = []
    var openDashboardAction: (() -> Void)?

    private let dependencies: CodexUsageViewerStoreDependencies
    private let preferences: UserDefaults
    private let managesChromeProfiles: Bool
    private let background: (any BackgroundServing)?
    private let backgroundService: BackgroundServiceRegistration?
    private var applyingBackgroundState = false
    private var backgroundRequestID = 0
    private var appliedBackgroundRequestID = 0
    private var stopped = false
    private var connections: [String: any CodexAccountConnection] = [:]
    private var liveAccounts: [AccountSnapshot]
    private var pollTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var activeLoginID: String?
    private var loginAttemptID: UUID?
    private var pendingDisconnectIDs: Set<String> = []
    private var isChangingAccounts = false
    private var profileSelections: [String: String]
    private var localLookupIDs: [AccountProvider: UUID] = [:]

    var localCodexEmail: String? { localIdentities[.codex]?.email }
    var localCodexStatus: String? { localIdentities[.codex]?.status }
    var localCodexCheckedAt: Date? { localIdentities[.codex]?.checkedAt }
    var localClaudeEmail: String? { localIdentities[.claude]?.email }
    var localClaudeStatus: String? { localIdentities[.claude]?.status }
    var localClaudeCheckedAt: Date? { localIdentities[.claude]?.checkedAt }
    var localGeminiEmail: String? { localIdentities[.gemini]?.email }
    var localGeminiStatus: String? { localIdentities[.gemini]?.status }
    var localGeminiCheckedAt: Date? { localIdentities[.gemini]?.checkedAt }

    var availableCodex: Bool { availableProviders[.codex] ?? false }
    var availableClaude: Bool { availableProviders[.claude] ?? false }
    var availableGemini: Bool { availableProviders[.gemini] ?? false }

    var codexPath: String {
        get { executablePath(for: .codex) }
        set { setExecutablePath(newValue, for: .codex) }
    }
    var claudePath: String {
        get { executablePath(for: .claude) }
        set { setExecutablePath(newValue, for: .claude) }
    }
    var geminiPath: String {
        get { executablePath(for: .gemini) }
        set { setExecutablePath(newValue, for: .gemini) }
    }

    func executablePath(for provider: AccountProvider) -> String {
        executablePaths[provider] ?? ""
    }

    func isAvailable(_ provider: AccountProvider) -> Bool {
        availableProviders[provider] ?? false
    }

    func setExecutablePath(_ path: String, for provider: AccountProvider) {
        executablePaths[provider] = path
        guard !applyingBackgroundState else { return }
        preferences.set(path, forKey: Self.preferenceKey(for: provider))
        if background != nil {
            Task { await sendToBackground(.setExecutable(provider: provider, path: path)) }
            return
        }
        stopConnections(provider: provider)
        availableProviders[provider] = dependencies.locateExecutable(for: provider, override: path) != nil
        localIdentities[provider] = LocalIdentityState(
            email: nil,
            checkedAt: nil,
            status: "Refresh to check the local \(provider.displayName) account."
        )
        localLookupIDs[provider] = UUID()
    }

    func isLocalAccount(_ account: AccountSnapshot) -> Bool {
        guard !isDemo else { return false }
        return makeSnapshot(at: dependencies.now()).isLocalAccount(account, at: dependencies.now())
    }

    func localStatus(for provider: AccountProvider) -> String? {
        localIdentities[provider]?.status
    }

    var selectedChromeProfileID: String {
        get {
            guard let selected = login.flatMap({ profileSelections[$0.id] }),
                  chromeProfiles.contains(where: { $0.id == selected }) else { return "" }
            return selected
        }
        set {
            guard let id = login?.id else { return }
            objectWillChange.send()
            if chromeProfiles.contains(where: { $0.id == newValue }) {
                profileSelections[id] = newValue
            } else {
                profileSelections.removeValue(forKey: id)
            }
            preferences.set(profileSelections, forKey: "chromeProfiles")
        }
    }

    func openSignInInChrome() {
        guard let url = login?.authURL, !selectedChromeProfileID.isEmpty else { return }
        let profileID = selectedChromeProfileID
        guard chromeProfiles.contains(where: { $0.id == profileID }) else { return }
        let attempt = loginAttemptID
        let accountID = login?.id
        Task {
            do { try await ChromeProfile.open(url, profileID: profileID) }
            catch {
                guard loginAttemptID == attempt, login?.id == accountID, login?.authURL == url else { return }
                login?.error = "Chrome couldn’t open this profile. You can still copy the sign-in link and open it yourself."
            }
        }
    }

    convenience init() {
        self.init(dependencies: .live, preferences: .standard, startsPolling: true,
                  arguments: ProcessInfo.processInfo.arguments,
                  background: BackgroundClient(), managesBackgroundService: true)
    }

    init(dependencies: CodexUsageViewerStoreDependencies, preferences: UserDefaults,
         startsPolling: Bool = false, arguments: [String] = [],
         background: (any BackgroundServing)? = nil, managesBackgroundService: Bool = false,
         managesChromeProfiles: Bool = true) {
        self.dependencies = dependencies
        self.preferences = preferences
        self.managesChromeProfiles = managesChromeProfiles
        self.background = background
        backgroundService = managesBackgroundService ? BackgroundServiceRegistration() : nil
        profileSelections = managesChromeProfiles ? preferences.dictionary(forKey: "chromeProfiles") as? [String: String] ?? [:] : [:]
        let discoveredProfiles = managesChromeProfiles ? dependencies.discoverChromeProfiles() : []
        chromeProfiles = discoveredProfiles
        profileSelections = profileSelections.filter { _, profileID in discoveredProfiles.contains(where: { $0.id == profileID }) }
        if managesChromeProfiles { preferences.set(profileSelections, forKey: "chromeProfiles") }

        var paths: [AccountProvider: String] = [:]
        var available: [AccountProvider: Bool] = [:]
        for provider in AccountProvider.allCases {
            let path = preferences.string(forKey: Self.preferenceKey(for: provider)) ?? ""
            paths[provider] = path
            available[provider] = dependencies.locateExecutable(for: provider, override: path) != nil
        }

        let cachedSnapshot = SharedSnapshotStore.normalized(dependencies.loadSnapshot())
        var cached = cachedSnapshot.accounts
        // Check app-owned credential existence, without reading tokens.
        for index in cached.indices where cached[index].state == .disconnected {
            if dependencies.credentialExists(for: cached[index].provider, accountID: cached[index].id) {
                cached[index].state = .needsSignIn
            }
        }
        accounts = cached
        liveAccounts = cached
        executablePaths = paths
        availableProviders = available
        localIdentities[.codex] = LocalIdentityState(email: cachedSnapshot.localCodexEmail, checkedAt: cachedSnapshot.localCodexCheckedAt)
        localIdentities[.claude] = LocalIdentityState(email: cachedSnapshot.localClaudeEmail, checkedAt: cachedSnapshot.localClaudeCheckedAt)
        localIdentities[.gemini] = LocalIdentityState(email: cachedSnapshot.localGeminiEmail, checkedAt: cachedSnapshot.localGeminiCheckedAt)

        if arguments.contains("--demo") {
            isDemo = true
            accounts = UsageSnapshot.preview.accounts
        }
        updateAllLocalMatchStatuses()
        if startsPolling {
            pollTask = Task { [weak self] in
                await self?.backgroundService?.registerIfNeeded()
                while !Task.isCancelled {
                    if self?.background != nil {
                        await self?.sendToBackground(.state)
                    } else {
                        await self?.refresh()
                    }
                    let interval = self?.background == nil ? CodexUsageViewerConstants.refreshInterval : 2
                    do { try await Task.sleep(for: .seconds(interval)) }
                    catch { return }
                }
            }
        }
    }

    private func connection(for id: String) throws -> any CodexAccountConnection {
        if let connection = connections[id] { return connection }
        guard CodexUsageViewerConstants.accountIDs.contains(id),
              let account = accounts.first(where: { $0.id == id }) else { throw CodexConnectionError.invalidAccount }
        guard let executable = dependencies.locateExecutable(for: account.provider, override: executablePath(for: account.provider)) else {
            let cliName = account.provider == .gemini ? "Antigravity CLI (agy)" : "\(account.provider.displayName) CLI"
            throw NSError(domain: "CodexUsageViewer", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(cliName) wasn’t found. Choose its executable in Settings, then try again."])
        }
        let connection = dependencies.makeConnection(for: account.provider, accountID: id, executable: executable)
        connections[id] = connection
        return connection
    }

    private func stopConnections(provider: AccountProvider) {
        for account in accounts where account.provider == provider {
            connections.removeValue(forKey: account.id)?.stop()
        }
    }

    var canManageAccounts: Bool {
        !stopped && !isDemo && !isRefreshing && !isChangingAccounts && login == nil && loginTask == nil
            && busyAccountIDs.isEmpty && pendingDisconnectIDs.isEmpty
    }
    var canAddAccount: Bool { canManageAccounts && accounts.count < 3 }
    var canRemoveAccount: Bool { canManageAccounts && accounts.count > 1 }

    func addAccount(provider: AccountProvider) async {
        guard canAddAccount else { return }
        if background != nil { await sendToBackground(.addAccount(provider: provider)); return }
        guard let id = CodexUsageViewerConstants.accountIDs.first(where: { id in !accounts.contains { $0.id == id } }) else { return }
        accounts.append(AccountSnapshot(id: id, name: "Account", provider: provider))
        persist()
    }

    func setProvider(_ provider: AccountProvider, for id: String) async {
        guard canManageAccounts, let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].state == .disconnected, accounts[index].provider != provider else { return }
        if background != nil { await sendToBackground(.setProvider(accountID: id, provider: provider)); return }
        connections.removeValue(forKey: id)?.stop()
        accounts[index] = AccountSnapshot(id: id, name: accounts[index].name, provider: provider)
        profileSelections.removeValue(forKey: id)
        if managesChromeProfiles { preferences.set(profileSelections, forKey: "chromeProfiles") }
        persist()
    }

    func removeAccount(_ id: String) async {
        guard canRemoveAccount, let account = accounts.first(where: { $0.id == id }) else { return }
        if background != nil { await sendToBackground(.removeAccount(accountID: id)); return }
        isChangingAccounts = true
        pendingDisconnectIDs.insert(id)
        busyAccountIDs.insert(id)
        defer { pendingDisconnectIDs.remove(id); busyAccountIDs.remove(id); isChangingAccounts = false }
        connections.removeValue(forKey: id)?.stop()
        do {
            try await dependencies.removeCredentials(id, account.provider)
            guard !stopped else { return }
            accounts.removeAll { $0.id == id }
            profileSelections.removeValue(forKey: id)
            if managesChromeProfiles { preferences.set(profileSelections, forKey: "chromeProfiles") }
            updateAllLocalMatchStatuses()
            persist()
        } catch { errorMessage = "Couldn’t remove account: \(error.localizedDescription)" }
    }

    func refresh() async {
        guard !stopped, !isDemo, !isRefreshing, !isChangingAccounts else { return }
        if background != nil { await sendToBackground(.refresh); return }
        for provider in AccountProvider.allCases {
            availableProviders[provider] = dependencies.locateExecutable(for: provider, override: executablePath(for: provider)) != nil
        }
        isRefreshing = true
        defer { isRefreshing = false }
        async let codexLocal: Void = refreshLocalIdentity(for: .codex)
        async let claudeLocal: Void = refreshLocalIdentity(for: .claude)
        async let geminiLocal: Void = refreshLocalIdentity(for: .gemini)
        for id in accounts.map(\.id) {
            guard let account = accounts.first(where: { $0.id == id }),
                  account.state != .disconnected, login?.id != id else { continue }
            await refreshAccount(id)
        }
        await codexLocal
        await claudeLocal
        await geminiLocal
        updateAllLocalMatchStatuses()
        persist()
    }

    private func refreshLocalIdentity(for provider: AccountProvider) async {
        guard !stopped, !isDemo else { return }
        if provider != .codex, !accounts.contains(where: { $0.provider == provider }) { return }
        let lookup = UUID()
        localLookupIDs[provider] = lookup
        guard let executable = dependencies.locateExecutable(for: provider, override: executablePath(for: provider)) else {
            let missingMessage = provider == .gemini
                ? "Choose Antigravity CLI (agy) to detect your local Gemini account."
                : "Choose the \(provider.displayName) CLI to detect your local account."
            localIdentities[provider] = LocalIdentityState(email: nil, checkedAt: nil, status: missingMessage)
            return
        }
        do {
            let identity = try await dependencies.readLocalIdentity(for: provider, executable: executable)
            guard localLookupIDs[provider] == lookup, !stopped, !isDemo else { return }
            var state = localIdentities[provider] ?? LocalIdentityState()
            state.checkedAt = dependencies.now()
            guard let identity else {
                state.email = nil
                state.status = "Local \(provider.displayName) isn’t signed in."
                localIdentities[provider] = state
                return
            }
            guard identity.type == provider.identityType,
                  let email = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !email.isEmpty else {
                state.email = nil
                if provider == .codex && identity.type == "apiKey" {
                    state.status = "Local Codex uses API-key authentication."
                } else if provider == .claude {
                    state.status = "Local Claude didn’t return a subscription account email."
                } else {
                    state.status = "Local \(provider.displayName) didn’t return an account email."
                }
                localIdentities[provider] = state
                return
            }
            state.email = email
            localIdentities[provider] = state
            updateLocalMatchStatus(for: provider)
        } catch {
            guard localLookupIDs[provider] == lookup else { return }
            localIdentities[provider] = LocalIdentityState(
                email: nil,
                checkedAt: nil,
                status: "Local \(provider.displayName) identity couldn’t be read. Refresh to try again."
            )
        }
    }

    private func updateAllLocalMatchStatuses() {
        for provider in AccountProvider.allCases { updateLocalMatchStatus(for: provider) }
    }

    private func updateLocalMatchStatus(for provider: AccountProvider) {
        var state = localIdentities[provider] ?? LocalIdentityState()
        guard !isDemo else { state.status = nil; localIdentities[provider] = state; return }
        guard state.email != nil, let checkedAt = state.checkedAt else { return }
        let age = dependencies.now().timeIntervalSince(checkedAt)
        guard age >= -60, age <= CodexUsageViewerConstants.staleInterval else {
            state.status = "Refresh to check the local \(provider.displayName) account."
            localIdentities[provider] = state
            return
        }
        if let account = accounts.first(where: { $0.provider == provider && isLocalAccount($0) }) {
            state.status = "Local \(provider.displayName) is using \(account.displayName)."
        } else {
            state.status = "Local \(provider.displayName) uses an account that isn’t connected here."
        }
        localIdentities[provider] = state
    }

    private func refreshAccount(_ id: String) async {
        guard !busyAccountIDs.contains(id), !pendingDisconnectIDs.contains(id),
              let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        busyAccountIDs.insert(id)
        defer { busyAccountIDs.remove(id) }
        do {
            let worker = try connection(for: id)
            guard let identity = try await worker.account(), identity.type == accounts[index].provider.identityType else {
                accounts[index].state = .needsSignIn
                accounts[index].clearUsage()
                accounts[index].issue = "Sign in to reconnect this account."
                return
            }
            if accounts[index].email != identity.email || accounts[index].plan != identity.planType {
                accounts[index].clearUsage()
            }
            accounts[index].email = identity.email
            accounts[index].plan = identity.planType
            accounts[index].fullName = identity.fullName
            accounts[index].state = .connected
            let limits = try await worker.readLimits()
            accounts[index].buckets = limits.buckets
            accounts[index].resetCredits = limits.rateLimitResetCredits
            accounts[index].fableResetCredits = limits.fableResetCredits
            accounts[index].updatedAt = dependencies.now()
            accounts[index].issue = nil
        } catch {
            accounts[index].issue = error.localizedDescription
            if let claudeError = error as? ClaudeConnectionError,
               claudeError == .signInRequired || claudeError == .subscriptionRequired {
                accounts[index].state = .needsSignIn
                accounts[index].clearUsage()
            } else if let geminiError = error as? GeminiConnectionError,
                      geminiError == .signInRequired {
                accounts[index].state = .needsSignIn
                accounts[index].clearUsage()
            }
            // Transient failures preserve the last successful snapshot with its original age.
        }
    }

    func connect(_ accountID: String) async {
        guard !stopped, !isChangingAccounts, !isDemo, login == nil, loginTask == nil,
              !busyAccountIDs.contains(accountID), !pendingDisconnectIDs.contains(accountID),
              let account = accounts.first(where: { $0.id == accountID }) else { return }
        if managesChromeProfiles {
            chromeProfiles = dependencies.discoverChromeProfiles()
            profileSelections = profileSelections.filter { _, profileID in chromeProfiles.contains(where: { $0.id == profileID }) }
            preferences.set(profileSelections, forKey: "chromeProfiles")
        }
        if background != nil { await sendToBackground(.connect(accountID: accountID)); return }
        let attempt = UUID()
        loginAttemptID = attempt
        login = PendingLogin(id: accountID, accountName: account.displayName, isWaiting: true)
        loginTask = Task { [weak self] in
            guard let self else { return }
            defer { if loginAttemptID == attempt { loginTask = nil } }
            do {
                let worker = try connection(for: accountID)
                let result = try await worker.beginLogin()
                guard !Task.isCancelled, loginAttemptID == attempt else {
                    await worker.cancelLogin(loginID: result.loginId)
                    return
                }
                activeLoginID = result.loginId
                login?.attemptID = result.loginId
                login?.authURL = result.authURL
                try await worker.waitForLogin(loginID: result.loginId)
                guard !Task.isCancelled, loginAttemptID == attempt else { return }
                if let index = accounts.firstIndex(where: { $0.id == accountID }) {
                    accounts[index] = AccountSnapshot(id: accountID, name: accounts[index].name, state: .needsSignIn, provider: accounts[index].provider)
                }
                await refreshAccount(accountID)
                await refreshLocalIdentity(for: account.provider)
                persist()
                if accounts.first(where: { $0.id == accountID })?.isConnected == true {
                    login = nil
                    activeLoginID = nil
                } else {
                    login?.isSubmittingCode = false
                    login?.isWaiting = false
                    login?.error = accounts.first(where: { $0.id == accountID })?.issue ?? "Sign-in finished, but usage could not be read. Close this window and refresh to try again."
                }
            } catch {
                guard !Task.isCancelled, loginAttemptID == attempt else { return }
                login?.isSubmittingCode = false
                login?.isWaiting = false
                login?.error = error.localizedDescription
            }
        }
    }

    /// Codes cross the authenticated app/helper channel only; they are never stored in state or snapshots.
    func submitLoginCode(_ code: String, accountID: String? = nil, loginID: String? = nil) async {
        guard !stopped, !isDemo, let pending = login, pending.isWaiting, !pending.isSubmittingCode,
              let attempt = pending.attemptID,
              accountID == nil || accountID == pending.id,
              loginID == nil || loginID == attempt,
              let account = accounts.first(where: { $0.id == pending.id }),
              account.provider == .claude || account.provider == .gemini else { return }
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, code.utf8.count <= 8_192 else {
            login?.error = account.provider == .gemini
                ? "Paste the authorization code or callback URL from Google."
                : "Paste the complete authentication code from Claude."
            return
        }
        login?.isSubmittingCode = true
        login?.error = nil
        if background != nil {
            await sendToBackground(.submitLoginCode(accountID: pending.id, loginID: attempt, code: code))
            return
        }
        do {
            guard activeLoginID == attempt, let worker = connections[pending.id] else {
                throw account.provider == .gemini ? GeminiConnectionError.stopped : ClaudeConnectionError.stopped
            }
            try await worker.submitLoginCode(code: code, loginID: attempt)
        } catch {
            guard login?.id == pending.id, login?.attemptID == attempt else { return }
            login?.isSubmittingCode = false
            if let claudeError = error as? ClaudeConnectionError {
                login?.error = claudeError.localizedDescription
            } else if let geminiError = error as? GeminiConnectionError {
                login?.error = geminiError.localizedDescription
            } else {
                login?.error = account.provider == .gemini
                    ? "Gemini couldn’t accept this authorization code. Start sign-in again."
                    : "Claude couldn’t accept this authentication code. Start sign-in again."
            }
        }
    }

    func cancelLogin() async {
        if background != nil {
            guard login != nil else { return }
            await sendToBackground(.cancelLogin)
            return
        }
        guard let accountID = login?.id else { return }
        let loginID = activeLoginID
        let task = loginTask
        loginAttemptID = nil
        if loginID != nil { task?.cancel() }
        activeLoginID = nil
        login = nil
        if let loginID {
            await connections[accountID]?.cancelLogin(loginID: loginID)
        }
        await task?.value
        loginTask = nil
        if !isDemo, !pendingDisconnectIDs.contains(accountID) {
            await refreshAccount(accountID)
            if let index = accounts.firstIndex(where: { $0.id == accountID }), accounts[index].email == nil, accounts[index].state == .needsSignIn {
                accounts[index].state = .disconnected
                accounts[index].issue = nil
            }
            persist()
        }
    }

    func disconnect(_ accountID: String) async {
        guard !stopped, !isChangingAccounts, !isDemo, let index = accounts.firstIndex(where: { $0.id == accountID }),
              !pendingDisconnectIDs.contains(accountID) else { return }
        if background != nil { await sendToBackground(.disconnect(accountID: accountID)); return }
        pendingDisconnectIDs.insert(accountID)
        var ownsBusyState = false
        defer {
            pendingDisconnectIDs.remove(accountID)
            if ownsBusyState { busyAccountIDs.remove(accountID) }
        }
        if login?.id == accountID { await cancelLogin() }
        while busyAccountIDs.contains(accountID) {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        busyAccountIDs.insert(accountID)
        ownsBusyState = true
        do {
            let worker = try connection(for: accountID)
            try await worker.disconnect()
            worker.stop()
            connections.removeValue(forKey: accountID)
            accounts[index] = AccountSnapshot(id: accountID, name: accounts[index].name, provider: accounts[index].provider)
            updateAllLocalMatchStatuses()
            persist()
        } catch { errorMessage = "Couldn’t disconnect: \(error.localizedDescription)" }
    }

    func setDemo(_ enabled: Bool) {
        guard login == nil, loginTask == nil, !isRefreshing, busyAccountIDs.isEmpty, pendingDisconnectIDs.isEmpty else { return }
        if enabled && !isDemo {
            liveAccounts = accounts
            accounts = UsageSnapshot.preview.accounts
        } else if !enabled && isDemo {
            accounts = liveAccounts
        }
        isDemo = enabled
        updateAllLocalMatchStatuses()
    }

    func openDashboard() {
        openDashboardAction?()
        NSApp.activate(ignoringOtherApps: true)
    }

    func shutdown() {
        stopped = true
        pollTask?.cancel()
        background?.shutdown()
        loginTask?.cancel()
        localLookupIDs.removeAll()
        connections.values.forEach { $0.stop() }
    }

    /// Only the helper publishes widget snapshots; the app never opens account workers.
    func sendToBackground(_ command: BackgroundCommand) async {
        guard !stopped, let background else { return }
        if let service = backgroundService {
            backgroundNeedsApproval = service.needsApproval
            if let issue = service.issue {
                backgroundConnected = false
                backgroundStatus = issue
                errorMessage = issue
                return
            }
        }
        backgroundRequestID += 1
        let requestID = backgroundRequestID
        do {
            let state = try await background.send(command)
            guard !stopped, requestID >= appliedBackgroundRequestID else { return }
            appliedBackgroundRequestID = requestID
            liveAccounts = state.snapshot.accounts
            if !isDemo { accounts = liveAccounts }
            localIdentities[.codex] = LocalIdentityState(email: state.snapshot.localCodexEmail, checkedAt: state.snapshot.localCodexCheckedAt, status: state.localCodexStatus)
            localIdentities[.claude] = LocalIdentityState(email: state.snapshot.localClaudeEmail, checkedAt: state.snapshot.localClaudeCheckedAt, status: state.localClaudeStatus)
            localIdentities[.gemini] = LocalIdentityState(email: state.snapshot.localGeminiEmail, checkedAt: state.snapshot.localGeminiCheckedAt, status: state.localGeminiStatus)
            isRefreshing = state.isRefreshing
            busyAccountIDs = Set(state.busyAccountIDs)
            login = state.login
            availableProviders[.codex] = state.availableCodex
            availableProviders[.claude] = state.availableClaude
            availableProviders[.gemini] = state.availableGemini
            errorMessage = state.errorMessage
            applyingBackgroundState = true
            executablePaths[.codex] = state.codexPath
            executablePaths[.claude] = state.claudePath
            executablePaths[.gemini] = state.geminiPath
            applyingBackgroundState = false
            backgroundStatus = "Active · updates continue after you quit the app."
            backgroundNeedsApproval = false
            backgroundConnected = true
        } catch {
            guard !stopped, requestID >= appliedBackgroundRequestID else { return }
            appliedBackgroundRequestID = requestID
            backgroundConnected = false
            isRefreshing = false
            backgroundStatus = "Background helper unavailable. Reopen the app or check Login Items in System Settings."
            errorMessage = backgroundStatus
        }
    }

    func retryBackgroundService() async {
        await backgroundService?.registerIfNeeded()
        await sendToBackground(.state)
    }

    var backgroundState: BackgroundState {
        BackgroundState(
            snapshot: makeSnapshot(at: dependencies.now()),
            isRefreshing: isRefreshing,
            busyAccountIDs: Array(busyAccountIDs),
            login: login,
            availableCodex: availableCodex,
            localCodexStatus: localCodexStatus,
            errorMessage: errorMessage,
            codexPath: codexPath,
            availableClaude: availableClaude,
            claudePath: claudePath,
            localClaudeStatus: localClaudeStatus,
            availableGemini: availableGemini,
            geminiPath: geminiPath,
            localGeminiStatus: localGeminiStatus
        )
    }

    private func makeSnapshot(at date: Date) -> UsageSnapshot {
        var snapshot = UsageSnapshot(accounts: accounts, savedAt: date)
        snapshot.localCodexEmail = localCodexEmail
        snapshot.localCodexCheckedAt = localCodexCheckedAt
        snapshot.localClaudeEmail = localClaudeEmail
        snapshot.localClaudeCheckedAt = localClaudeCheckedAt
        snapshot.localGeminiEmail = localGeminiEmail
        snapshot.localGeminiCheckedAt = localGeminiCheckedAt
        return snapshot
    }

    private func persist() {
        guard !stopped, background == nil, !isDemo else { return }
        liveAccounts = accounts
        do {
            try dependencies.saveSnapshot(makeSnapshot(at: dependencies.now()))
            dependencies.reloadWidgets()
        } catch { errorMessage = error.localizedDescription }
    }

    private static func preferenceKey(for provider: AccountProvider) -> String {
        switch provider {
        case .codex: return "codexExecutable"
        case .claude: return "claudeExecutable"
        case .gemini: return "geminiExecutable"
        }
    }
}
