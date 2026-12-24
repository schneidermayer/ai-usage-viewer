import Darwin
import Foundation

/// Web pages and private browser profiles. Never compiled into the widget.
extension MediaServiceProvider {
    var domain: String {
        switch self {
        case .higgsfield: return "higgsfield.ai"
        case .runway: return "app.runwayml.com"
        case .suno: return "suno.com"
        case .mureka: return "www.mureka.ai"
        }
    }

    var signInURL: URL {
        switch self {
        case .higgsfield: return URL(string: "https://higgsfield.ai/")!
        case .runway: return URL(string: "https://app.runwayml.com/login")!
        case .suno: return URL(string: "https://suno.com/create")!
        case .mureka: return URL(string: "https://www.mureka.ai/")!
        }
    }

    /// The home feeds often omit wallets, subscription status or the active workspace.
    var dashboardURL: URL {
        switch self {
        case .higgsfield: return URL(string: "https://higgsfield.ai/me/settings/subscription")!
        case .runway: return URL(string: "https://app.runwayml.com/manage-plan")!
        case .suno: return URL(string: "https://suno.com/account")!
        case .mureka: return URL(string: "https://www.mureka.ai/subscribe")!
        }
    }

    // Reuse an existing app-owned profile so upgrades can reuse its sign-in
    // session without reading or transferring cookies between profiles.
    static var sharedDataStoreID: UUID { MediaServiceProvider.higgsfield.dataStoreID }

    /// Original profile identifiers. Keep an existing connection on its original
    /// profile until the user signs in again.
    var dataStoreID: UUID {
        switch self {
        case .higgsfield: return UUID(uuidString: "A4D5E2C1-1001-4B7A-9C3D-1F8E2A4B5C01")!
        case .runway:     return UUID(uuidString: "A4D5E2C1-1002-4B7A-9C3D-1F8E2A4B5C02")!
        case .suno:       return UUID(uuidString: "A4D5E2C1-1003-4B7A-9C3D-1F8E2A4B5C03")!
        case .mureka:     return UUID(uuidString: "A4D5E2C1-1004-4B7A-9C3D-1F8E2A4B5C04")!
        }
    }

    /// Host suffixes whose JSON responses may contain account/billing/credit payloads.
    var apiHostSuffixes: [String] {
        switch self {
        case .higgsfield: return ["higgsfield.ai"]
        case .runway:     return ["runwayml.com", "runway.team", "runway.com"]
        case .suno:       return ["suno.com", "suno.ai"]
        case .mureka:     return ["mureka.ai", "mureka.cn"]
        }
    }

    func matchesHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return apiHostSuffixes.contains { lower == $0 || lower.hasSuffix("." + $0) }
    }
}

extension MediaServiceAccount {
    var sessionID: UUID {
        isConnected && usesSharedSession != true ? provider.dataStoreID : MediaServiceProvider.sharedDataStoreID
    }

    mutating func apply(_ observation: MediaServiceObservation, interactive: Bool = false, now: Date = .now) {
        if observation.hasUsageData {
            let previousLabel = isConnected && !interactive ? accountLabel : nil
            usesSharedSession = sessionID == MediaServiceProvider.sharedDataStoreID
            state = .connected
            accountLabel = observation.accountLabel ?? previousLabel
            plan = observation.plan
            billing = observation.billing
            creditsRemaining = observation.creditsRemaining
            creditsTotal = observation.creditsTotal
            creditsUnit = observation.creditsUnit
            creditDetails = observation.details
            updatedAt = observation.readAt ?? now
            issue = creditsRemaining == nil ? "Balance unavailable" : nil
        } else if observation.signedOut {
            state = .needsSignIn
            issue = "Sign in again to refresh credits."
        } else {
            issue = "Couldn’t refresh usage"
        }
    }
}

/// One queue for automatic and explicit syncs. A page keeps its own provider and
/// sign-in snapshot while it waits for one of the two WebKit slots.
struct MediaRefreshQueue {
    static let interval: TimeInterval = 300
    private var waiting: [MediaServiceAccount] = []
    private var running: Set<MediaServiceProvider> = []
    private var lastAttempt: [MediaServiceProvider: Date] = [:]

    var providers: Set<MediaServiceProvider> { running.union(waiting.map(\.provider)) }

    mutating func enqueue(_ accounts: [MediaServiceAccount], onlyIfNeeded: Bool, at now: Date = .now) {
        for account in accounts where account.isConnected && !providers.contains(account.provider) {
            if onlyIfNeeded {
                // A failed sync leaves updatedAt untouched. Switching windows must not
                // immediately start another round of page loads for the same failure.
                if let attempt = lastAttempt[account.provider],
                   (0..<60).contains(now.timeIntervalSince(attempt)) { continue }
                if let updated = account.updatedAt, !account.isStale(at: now),
                   now.timeIntervalSince(updated) < Self.interval { continue }
            }
            waiting.append(account)
        }
    }

    mutating func next() -> MediaServiceAccount? {
        guard running.count < 2, !waiting.isEmpty else { return nil }
        let account = waiting.removeFirst()
        running.insert(account.provider)
        return account
    }

    mutating func finish(_ provider: MediaServiceProvider, at now: Date = .now) {
        running.remove(provider)
        lastAttempt[provider] = now
    }
}

/// App-only private storage for full creative service snapshots. Widgets receive
/// a sanitized copy through `SharedSnapshotStore`.
enum MediaServiceStorage {
    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexUsageViewer/media-services.json")
    }

    static func load(from url: URL = defaultFileURL) -> [MediaServiceAccount] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([MediaServiceAccount].self, from: data) else {
            return MediaServiceAccount.defaults
        }
        return MediaServiceAccount.normalized(decoded)
    }

    static func save(_ accounts: [MediaServiceAccount], to url: URL = defaultFileURL) throws {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let data = try JSONEncoder().encode(MediaServiceAccount.normalized(accounts))
        let temp = directory.appendingPathComponent(".media-services-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: temp) }
        guard Darwin.rename(temp.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
