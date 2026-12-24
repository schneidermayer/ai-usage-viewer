import Darwin
import Foundation

enum MediaServiceProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case higgsfield, runway, suno, mureka

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .higgsfield: return "Higgsfield"
        case .runway: return "Runway"
        case .suno: return "Suno"
        case .mureka: return "Mureka"
        }
    }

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

    var symbolName: String {
        switch self {
        case .higgsfield: return "wand.and.sparkles"
        case .runway: return "film"
        case .suno: return "waveform"
        case .mureka: return "music.note"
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

enum MediaServiceState: String, Codable, Equatable, Sendable {
    case disconnected, connected, needsSignIn
}

struct MediaBilling: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case active = "Active", cancelled = "Cancelled", paused = "Paused", pastDue = "Past due", expired = "Expired"
    }

    var cycle: String?
    var status: Status?
    var startedAt: Date?
    var periodStart: Date?
    var periodEnd: Date?
    var renewsAt: Date?
    var endsAt: Date?
    var price: Double?
    var currency: String?
    var seats: Double?
    var pricePerSeatUSD: Double?

    mutating func merge(_ other: Self) {
        cycle = other.cycle ?? cycle
        // Some providers send a would-be charge date even on a cancelled subscription.
        if status != .cancelled { status = other.status ?? status }
        startedAt = other.startedAt ?? startedAt
        periodStart = other.periodStart ?? periodStart
        periodEnd = other.periodEnd ?? periodEnd
        endsAt = other.endsAt ?? endsAt
        price = other.price ?? price
        currency = other.currency ?? currency
        seats = other.seats ?? seats
        pricePerSeatUSD = other.pricePerSeatUSD ?? pricePerSeatUSD
        renewsAt = other.renewsAt ?? renewsAt
        if status == .cancelled || status == .paused || status == .expired || endsAt != nil {
            renewsAt = nil
        }
    }
}

struct MediaCreditDetails: Codable, Equatable, Sendable {
    var planRemaining: Double?
    var used: Double?
    var totalGold: Double?
    var usedGold: Double?
    var purchased: Double?
    var bonus: Double?
    var bonusExpiresAt: Date?
    var resetsAt: Date?
    var additionalLimits: [Limit]?

    struct Limit: Codable, Equatable, Sendable {
        var name: String
        var remaining: Double
        var total: Double?
        var resetsAt: Date?
    }
}

struct MediaServiceAccount: Codable, Equatable, Identifiable, Sendable {
    var provider: MediaServiceProvider
    var state: MediaServiceState = .disconnected
    var accountLabel: String?
    var plan: String?
    var creditsRemaining: Double?
    var creditsTotal: Double?
    var creditsUnit: String?
    var billing: MediaBilling?
    var creditDetails: MediaCreditDetails?
    var usesSharedSession: Bool?
    var updatedAt: Date?
    var issue: String?

    var id: String { provider.rawValue }
    var isConnected: Bool { state == .connected }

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

    var remainingFraction: Double? {
        guard let remaining = creditDetails?.planRemaining ?? creditsRemaining, let total = creditsTotal, total > 0 else { return nil }
        return min(1, max(0, remaining / total))
    }

    var formattedRemaining: String? {
        creditsRemaining.map { Self.formatNumber($0, unit: creditsUnit) }
    }

    var formattedTotal: String? {
        creditsTotal.map { Self.formatNumber($0, unit: creditsUnit) }
    }

    func isStale(at date: Date = .now) -> Bool {
        guard isConnected, let updatedAt, creditDetails != nil else { return true }
        // A failed attempt leaves the previous reading available only as history.
        if issue != nil, creditsRemaining != nil { return true }
        let boundaries = [creditDetails?.resetsAt, billing?.periodEnd, billing?.endsAt, billing?.renewsAt]
        if boundaries.compactMap({ $0 }).contains(where: { $0 <= date }) { return true }
        if let bonus = creditDetails?.bonusExpiresAt, bonus > updatedAt, bonus <= date { return true }
        let age = date.timeIntervalSince(updatedAt)
        return age > CodexUsageViewerConstants.staleInterval || age < -60
    }

    static func formatNumber(_ value: Double, unit: String? = nil) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        if let unit, unit.uppercased() == "USD" {
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US")
            formatter.numberStyle = .currency
            formatter.currencyCode = "USD"
            formatter.roundingMode = .down
            return formatter.string(from: NSNumber(value: value)) ?? String(format: "$%.2f", value)
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.roundingMode = .down
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: value)) ?? "—"
    }

    static var defaults: [MediaServiceAccount] {
        MediaServiceProvider.allCases.map { MediaServiceAccount(provider: $0) }
    }

    /// Clearly labeled synthetic sample data for Preview mode; never persisted.
    static var preview: [MediaServiceAccount] {
        let now = Date.now
        func days(_ count: Int) -> Date { now.addingTimeInterval(Double(count) * 86_400) }
        return [
            MediaServiceAccount(
                provider: .higgsfield, state: .connected, accountLabel: "studio@example.com",
                plan: "Ultra", creditsRemaining: 1_840.25, creditsTotal: 3_000,
                billing: MediaBilling(cycle: "Monthly", status: .active, periodStart: days(-16), periodEnd: days(14)),
                creditDetails: MediaCreditDetails(resetsAt: days(14)), updatedAt: now
            ),
            MediaServiceAccount(
                provider: .runway, state: .connected, accountLabel: "studio@example.com",
                plan: "Creators", creditsRemaining: 935, creditsTotal: 2_250,
                billing: MediaBilling(cycle: "Monthly", status: .cancelled, endsAt: days(9)),
                creditDetails: MediaCreditDetails(planRemaining: 835, purchased: 100, resetsAt: days(9)), updatedAt: now
            ),
            MediaServiceAccount(
                provider: .suno, state: .connected, accountLabel: "studio@example.com",
                plan: "Premier Plan", creditsRemaining: 8_420, creditsTotal: 10_000,
                billing: MediaBilling(cycle: "Annual", status: .active, renewsAt: days(265)),
                creditDetails: MediaCreditDetails(used: 1_580, resetsAt: days(21)), updatedAt: now
            ),
            MediaServiceAccount(
                provider: .mureka, state: .connected, accountLabel: "studio@example.com",
                plan: "Pro", creditsRemaining: 620, creditsTotal: 1_200, creditsUnit: "Gold",
                billing: MediaBilling(cycle: "Monthly", status: .active, periodStart: days(-12), renewsAt: days(18)),
                creditDetails: MediaCreditDetails(), updatedAt: now
            )
        ]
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

/// App-only private storage for creative service snapshots. Never written to the App Group or widgets.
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
        return normalize(decoded)
    }

    static func normalize(_ accounts: [MediaServiceAccount]) -> [MediaServiceAccount] {
        let byProvider = Dictionary(accounts.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
        return MediaServiceProvider.allCases.map { byProvider[$0] ?? MediaServiceAccount(provider: $0) }
    }

    static func save(_ accounts: [MediaServiceAccount], to url: URL = defaultFileURL) throws {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let data = try JSONEncoder().encode(normalize(accounts))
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
