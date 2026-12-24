import Foundation

extension AccountSnapshot {
    /// Keep the same shortest-to-longest order in the dashboard and widgets,
    /// regardless of which slot the provider uses.
    var usageWindows: [QuotaWindow] {
        guard let bucket = primaryBucket else { return [] }
        return [bucket.primary, bucket.secondary].compactMap { $0 }
            .sorted { ($0.windowDurationMins ?? Int.max) < ($1.windowDurationMins ?? Int.max) }
    }

    var fiveHourWindow: QuotaWindow? {
        usageWindows.first { $0.windowDurationMins == 300 }
    }

    /// Weekly quota may occupy either slot; never substitute session usage.
    var weeklyWindow: QuotaWindow? {
        usageWindows.first { $0.windowDurationMins == 10_080 }
    }

    func weeklyUsage(at date: Date = .now) -> QuotaUsageState {
        usage(for: weeklyWindow, at: date)
    }

    /// Historical context for the app and Overview widget only. A failed or stale reading never becomes current again.
    func lastReportedRemainingPercent(for window: QuotaWindow, at date: Date) -> Int? {
        guard isConnected, issue != nil || isStale(at: date),
              let updatedAt, updatedAt <= date,
              let reset = window.resetDate, reset > date,
              window.usedPercent.isFinite, window.usedPercent >= 0 else { return nil }
        return window.remainingPercent
    }

    func usage(for window: QuotaWindow?, at date: Date = .now) -> QuotaUsageState {
        switch state {
        case .disconnected: return .disconnected
        case .needsSignIn: return .needsSignIn
        case .connected:
            guard issue == nil else { return .unavailable }
            guard updatedAt != nil else { return .waiting }
            guard !isStale(at: date) else { return .stale }
            guard let window else { return .notReported }
            guard window.usedPercent.isFinite, window.usedPercent >= 0 else { return .unavailable }
            guard !window.hasElapsed(at: date) else { return .resetElapsed }
            return .available(window)
        }
    }
}

enum QuotaUsageState: Equatable {
    case available(QuotaWindow)
    case disconnected, needsSignIn, waiting, stale, unavailable, notReported, resetElapsed

    var window: QuotaWindow? {
        if case .available(let window) = self { return window }
        return nil
    }

    var status: String? {
        switch self {
        case .available: return nil
        case .disconnected: return "Connect in app"
        case .needsSignIn: return "Sign in again"
        case .waiting: return "Waiting for usage"
        case .stale: return "Usage out of date"
        case .unavailable: return "Update unavailable"
        case .notReported: return "Usage not reported"
        case .resetElapsed: return "Reset passed · refresh"
        }
    }

    /// Short status for a widget's countdown slot.
    var compactStatus: String {
        switch self {
        case .available, .notReported: return "—"
        case .disconnected: return "Connect"
        case .needsSignIn: return "Sign in"
        case .waiting: return "Waiting"
        case .stale: return "Stale"
        case .unavailable: return "Unavailable"
        case .resetElapsed: return "Refresh"
        }
    }
}

struct QuotaResetProgress: Equatable {
    let duration: TimeInterval
    let secondsRemaining: TimeInterval

    init?(window: QuotaWindow, at date: Date = .now) {
        guard let minutes = window.windowDurationMins, minutes > 0,
              let resetDate = window.resetDate else { return nil }
        let remaining = resetDate.timeIntervalSince(date)
        guard remaining.isFinite, remaining > 0 else { return nil }
        duration = Double(minutes) * 60
        secondsRemaining = remaining
    }

    var fractionRemaining: Double { min(1, max(0, secondsRemaining / duration)) }

    var countdown: String {
        if secondsRemaining < 60 { return "<1m" }
        // Round down to avoid overstating time remaining.
        let minutes = Int(min(secondsRemaining / 60, Double(Int.max / 60)))
        let days = minutes / 1_440
        let hours = (minutes % 1_440) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes % 60)m" }
        return "\(minutes)m"
    }
}

enum WeeklyWidgetTimeline {
    static func dates(snapshot: UsageSnapshot, creative: [MediaServiceAccount] = [], now: Date, reloadAt: Date) -> [Date] {
        var dates = [now, reloadAt]
        // Update countdowns from cached data; the host controls delivery.
        var tick = now.addingTimeInterval(5 * 60)
        while tick < reloadAt {
            dates.append(tick)
            tick = tick.addingTimeInterval(5 * 60)
        }
        let timestamps = snapshot.accounts.compactMap(\.updatedAt)
            + [snapshot.localCodexCheckedAt, snapshot.localClaudeCheckedAt, snapshot.localGeminiCheckedAt].compactMap { $0 }
        for timestamp in timestamps {
            let staleAt = timestamp.addingTimeInterval(CodexUsageViewerConstants.staleInterval + 1)
            if staleAt > now && staleAt < reloadAt { dates.append(staleAt) }
        }
        for account in snapshot.accounts {
            let changes = [account.fiveHourWindow, account.weeklyWindow, account.fableWindow].map { $0?.resetDate }
                + [account.resetCredits, account.fableResetCredits].map { $0?.expiryDate }
            dates += changes.compactMap { $0 }.filter { $0 > now && $0 < reloadAt }
        }
        for account in creative where account.isConnected {
            let changes = [account.updatedAt?.addingTimeInterval(CodexUsageViewerConstants.staleInterval + 1)] + account.expiryBoundaries
            dates += changes.compactMap { $0 }.filter { $0 > now && $0 < reloadAt }
        }
        return Set(dates).sorted()
    }
}

/// One quota panel displayed in a widget column.
struct WidgetQuotaPanel: Equatable, Identifiable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case fiveHour, weekly, fable
    }

    let kind: Kind
    let window: QuotaWindow

    var id: Kind { kind }

    var title: String {
        switch kind {
        case .fable: return "Fable"
        case .fiveHour, .weekly: return window.label
        }
    }

    var shortLabel: String? {
        switch kind {
        case .fiveHour: return "5h"
        case .weekly: return "7d"
        case .fable: return nil
        }
    }

    var shortSymbol: String? {
        kind == .fable ? "sparkles" : nil
    }

    var resetSegments: Int {
        kind == .fiveHour ? 5 : 7
    }
}

/// One icon-and-value item in a widget's bottom resource row.
struct WidgetResource: Hashable {
    let symbol: String
    let text: String
    let label: String
    /// Earned resets align to the trailing edge.
    let trailing: Bool
}

extension AccountSnapshot {
    /// Quota panels displayed by widgets: five-hour above weekly, or for Claude plans
    /// without a five-hour limit, Fable above regular weekly usage.
    var widgetQuotaPanels: [WidgetQuotaPanel] {
        var panels: [WidgetQuotaPanel] = []
        if let fiveHour = fiveHourWindow {
            panels.append(WidgetQuotaPanel(kind: .fiveHour, window: fiveHour))
        } else if provider == .claude, let fable = fableWindow {
            panels.append(WidgetQuotaPanel(kind: .fable, window: fable))
        }
        if let weekly = weeklyWindow {
            panels.append(WidgetQuotaPanel(kind: .weekly, window: weekly))
        }
        return panels
    }

    var showsFablePanel: Bool {
        widgetQuotaPanels.contains { $0.kind == .fable }
    }

    /// Codex: credits and resets. Claude: Fable limit (when not shown as a panel), regular resets, and Fable resets. Gemini: AI credits.
    func widgetResources(at date: Date, short: Bool) -> [WidgetResource] {
        func item(_ symbol: String, _ value: AccountResourceValue, _ label: String, trailing: Bool) -> WidgetResource {
            WidgetResource(symbol: symbol, text: value.widgetText(short: short), label: "\(label): \(value.accessibilityText)", trailing: trailing)
        }
        switch provider {
        case .codex:
            let resets = item("arrow.counterclockwise", resetsValue(at: date), "Available usage resets", trailing: true)
            return [item("c.circle", creditsValue(at: date), "Available credits", trailing: false), resets]
        case .claude:
            let resets = item("arrow.counterclockwise", resetsValue(at: date), "Available usage resets", trailing: true)
            var items: [WidgetResource] = []
            if !showsFablePanel, let fable = fableWindow {
                let remaining = usage(for: fable, at: date).window?.remainingPercent
                items.append(WidgetResource(symbol: "sparkles", text: remaining.map { "\($0)%" } ?? "—",
                                            label: "Fable limit: \(remaining.map { "\($0) percent remaining" } ?? "unknown")", trailing: false))
            }
            if hasEarnedResets {
                items += [resets, item("sparkle", resetsValue(fable: true, at: date), "Available Fable resets", trailing: true)]
            }
            return items
        case .gemini:
            return [item("c.circle", creditsValue(at: date), "Available AI credits", trailing: false)]
        }
    }
}

extension AccountResourceValue {
    func widgetText(short: Bool) -> String {
        let text = short ? shortText : compactText
        // Keep scientific values readable in a column: 1.0E+030 becomes 1e30.
        let parts = text.split(separator: "E")
        guard parts.count == 2, let exponent = Int(parts[1]) else { return text }
        let mantissa = parts[0].hasSuffix(".0") ? String(parts[0].dropLast(2)) : String(parts[0])
        return "\(mantissa)e\(exponent)"
    }
}
