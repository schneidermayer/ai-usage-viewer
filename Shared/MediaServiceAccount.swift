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

    var symbolName: String {
        switch self {
        case .higgsfield: return "wand.and.sparkles"
        case .runway: return "film"
        case .suno: return "waveform"
        case .mureka: return "music.note"
        }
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
        if expiryBoundaries.contains(where: { $0 <= date }) { return true }
        let age = date.timeIntervalSince(updatedAt)
        return age > CodexUsageViewerConstants.staleInterval || age < -60
    }

    /// Dates after which the balance needs another check.
    var expiryBoundaries: [Date] {
        var dates = [creditDetails?.resetsAt, billing?.periodEnd, billing?.endsAt, billing?.renewsAt].compactMap { $0 }
        if let bonus = creditDetails?.bonusExpiresAt, let updatedAt, bonus > updatedAt { dates.append(bonus) }
        return dates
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

    static func normalized(_ accounts: [MediaServiceAccount]) -> [MediaServiceAccount] {
        let byProvider = Dictionary(accounts.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
        return MediaServiceProvider.allCases.map { byProvider[$0] ?? MediaServiceAccount(provider: $0) }
    }

    /// The fields a service card displays. Excludes browser-session, price and seat details.
    var widgetSafe: MediaServiceAccount {
        var safe = self
        safe.usesSharedSession = nil
        safe.billing?.startedAt = nil
        safe.billing?.price = nil
        safe.billing?.currency = nil
        safe.billing?.seats = nil
        safe.billing?.pricePerSeatUSD = nil
        safe.creditDetails?.totalGold = nil
        safe.creditDetails?.usedGold = nil
        return safe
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

/// Values shared by the app's service cards and the Overview widget.
extension MediaServiceAccount {
    var usedCredits: Double? {
        if let used = creditDetails?.used { return used }
        guard let included = creditDetails?.planRemaining, let total = creditsTotal, total >= included else { return nil }
        return total - included
    }

    var billingEvent: (label: String, date: Date?) {
        if let end = billing?.endsAt { return ("Ends", end) }
        if billing?.status == .cancelled { return ("Ends", billing?.periodEnd) }
        if let renewal = billing?.renewsAt { return ("Renews", renewal) }
        return ("Period ends", billing?.periodEnd)
    }

    var resetLabel: String {
        if let end = billing?.endsAt, let reset = creditDetails?.resetsAt, reset >= end {
            return "Plan credits end"
        }
        return "Credit reset"
    }

    var resetFallback: String {
        if provider == .higgsfield, billing?.status == .active, billing?.cycle == "Monthly" { return "On renewal" }
        if provider == .mureka {
            if (creditsTotal ?? 0) > 0, creditDetails?.planRemaining != nil { return "Monthly" }
            if creditDetails?.additionalLimits?.contains(where: { $0.name == "Daily Gold" && ($0.total ?? 0) > 0 }) == true {
                return "Daily"
            }
        }
        return "Not reported"
    }
}
