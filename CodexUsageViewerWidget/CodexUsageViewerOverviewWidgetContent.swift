import SwiftUI
import WidgetKit

/// The main window's cards in one extra-large widget: every account with all of its
/// limits and resources, above the creative services.
struct CodexUsageViewerOverviewWidgetContent: View {
    let snapshot: UsageSnapshot
    let creative: [MediaServiceAccount]
    var referenceDate: Date = .now

    @Environment(\.widgetRenderingMode) private var renderingMode

    private let spacing: CGFloat = 6
    private let creativeHeight: CGFloat = 121
    private var accounts: [AccountSnapshot] { Array(snapshot.accounts.prefix(3)) }

    var body: some View {
        VStack(spacing: spacing) {
            HStack(spacing: spacing) {
                ForEach(accounts) { account in
                    Link(destination: URL(string: "codexusageviewer://account/\(account.id)")!) {
                        OverviewAccountCard(
                            account: account,
                            wide: accounts.count == 1,
                            isLocal: snapshot.isLocalAccount(account, at: referenceDate),
                            accent: accent(CodexUsageViewerPalette.accent(for: CodexUsageViewerPalette.index(for: account.id))),
                            now: referenceDate
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxHeight: .infinity)
            HStack(spacing: spacing) {
                ForEach(creative) { service in
                    Link(destination: URL(string: "codexusageviewer://creative/\(service.id)")!) {
                        OverviewServiceCard(
                            account: service,
                            accent: accent(CodexUsageViewerPalette.accent(for: service.provider)),
                            now: referenceDate
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: creativeHeight)
        }
        .padding(8)
        .fontDesign(.rounded)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("AI usage, resets, credits, and creative services")
    }

    private func accent(_ color: Color) -> Color {
        renderingMode == .accented ? .primary : color
    }
}

private struct OverviewCardBackground: ViewModifier {
    let accent: Color

    func body(content: Content) -> some View {
        content
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.primary.opacity(0.035))
                    .overlay {
                        LinearGradient(colors: [accent.opacity(0.07), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.primary.opacity(0.065), lineWidth: 0.5)
                    }
                    .accessibilityHidden(true)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct OverviewPlanBadge: View {
    let plan: String
    let accent: Color

    var body: some View {
        Text(plan)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundStyle(accent)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(accent.opacity(0.13), in: Capsule())
            .accessibilityLabel("Subscription plan: \(plan)")
            .help(plan)
    }
}

private struct OverviewAccountCard: View {
    let account: AccountSnapshot
    /// A single account spans the widget, so its limits sit side by side.
    let wide: Bool
    let isLocal: Bool
    let accent: Color
    let now: Date

    private struct Limit: Identifiable {
        let id: String
        let title: String
        let window: QuotaWindow?
    }

    private struct Resource: Identifiable {
        let title: String
        let symbol: String
        let value: AccountResourceValue
        var expiry: Date? = nil
        var id: String { title }
    }

    /// The same limits, in the same order, as the account card in the main window.
    private var limits: [Limit] {
        var limits = account.usageWindows.enumerated().map { index, window in
            Limit(id: "window-\(index)", title: window.label, window: window)
        }
        if let fable = account.fableWindow { limits.append(Limit(id: "fable", title: "Fable", window: fable)) }
        return limits.isEmpty ? [Limit(id: "none", title: "Usage", window: nil)] : limits
    }

    private var resources: [Resource] {
        let credits = Resource(title: account.provider == .gemini ? "AI credits" : "Credits", symbol: "c.circle",
                               value: account.creditsValue(at: now))
        guard account.hasEarnedResets else { return [credits] }
        var items = [credits, Resource(title: "Usage resets", symbol: "arrow.counterclockwise",
                                       value: account.resetsValue(at: now), expiry: account.resetExpiry(at: now))]
        if account.provider == .claude {
            items.append(Resource(title: "Fable resets", symbol: "sparkle", value: account.resetsValue(fable: true, at: now),
                                  expiry: account.resetExpiry(fable: true, at: now)))
        }
        return items
    }

    private var needsAttention: Bool {
        account.isConnected && (account.issue != nil || account.isStale(at: now)
            || limits.contains { $0.window?.hasElapsed(at: now) == true })
    }

    var body: some View {
        let limits = limits
        let layout = wide ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 4))
        VStack(alignment: .leading, spacing: 5) {
            header
            layout {
                ForEach(limits) { limit in quota(limit, count: wide ? 1 : limits.count) }
            }
            .frame(maxHeight: .infinity)
            if account.isConnected {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(resources, content: resource)
                }
                .frame(height: 24, alignment: .top)
            }
        }
        .modifier(OverviewCardBackground(accent: accent))
        .accessibilityElement(children: .combine)
    }

    private var header: some View {
        HStack(spacing: 7) {
            CodexUsageViewerProviderMark(provider: account.provider)
                .fill(accent)
                .widgetAccentable()
                .frame(width: 14, height: 14)
                .frame(width: 27, height: 27)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                ViewThatFits(in: .horizontal) {
                    if let email = account.email, email != account.displayName {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            name.fixedSize()
                            Text(email)
                                .font(.system(size: 8.5))
                                .foregroundStyle(.secondary)
                                .help(email)
                                // Drop the email rather than leave an unreadable fragment.
                                .frame(minWidth: 50, idealWidth: 50, maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    name.minimumScaleFactor(0.85)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(account.provider.displayName)
                        .font(.system(size: 9, weight: .semibold))
                        .fixedSize()
                    if let plan = account.subscriptionDisplayName {
                        OverviewPlanBadge(plan: plan, accent: accent)
                    }
                    if isLocal {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(accent)
                            .widgetAccentable()
                            .accessibilityLabel("Logged In")
                            .help("Currently signed in to local \(account.provider.displayName)")
                    }
                    Spacer(minLength: 0)
                    if account.isConnected {
                        OverviewUpdated(date: account.updatedAt, issue: account.issue, attention: needsAttention, now: now)
                    }
                }
                .frame(height: 14)
            }
        }
        .frame(height: 29)
    }

    private var name: some View {
        let email = account.email.flatMap { $0 == account.displayName ? nil : $0 }
        return Text(account.displayName)
            .font(.system(size: 12, weight: .semibold))
            .accessibilityLabel([account.displayName, email].compactMap { $0 }.joined(separator: ", "))
            .help([account.displayName, email].compactMap { $0 }.joined(separator: "\n"))
    }

    private func quota(_ limit: Limit, count: Int) -> some View {
        let state = account.usage(for: limit.window, at: now)
        let reset = state.window.flatMap { QuotaResetProgress(window: $0, at: now) }
        let weekly = limit.window?.windowDurationMins == 10_080
        let detail = detail(for: limit.window, state: state, weekly: weekly)
        let percentSize: CGFloat = [1: 40, 2: 25][count] ?? 15
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 4) {
                Text(limit.title)
                    .font(.system(size: count == 1 ? 13 : 10.5, weight: .semibold))
                Spacer(minLength: 4)
                Text(state.window.map { "\($0.remainingPercent)%" } ?? "—")
                    .font(.system(size: percentSize, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(state.window == nil ? Color.secondary : accent)
                    .widgetAccentable()
            }
            .lineLimit(1)
            .frame(maxHeight: .infinity)
            HStack(spacing: 4) {
                Text(detail).foregroundStyle(.secondary)
                Spacer(minLength: 2)
                if let reset {
                    Text(reset.countdown).fontWeight(.medium).monospacedDigit().fixedSize()
                }
            }
            .font(.system(size: count > 2 ? 8 : 9))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.bottom, count > 2 ? 1.5 : 3)
            CodexUsageViewerResetTrack(fractionRemaining: reset?.fractionRemaining, accent: accent,
                                      segments: weekly ? 7 : 5, height: 3, spacing: 2, widgetAccentable: true)
        }
        .padding(.horizontal, 7)
        .padding(.top, count > 2 ? 1 : 4)
        .padding(.bottom, count > 2 ? 4 : 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            QuotaFillBackground(remaining: state.window?.remainingPercent, accent: accent, cornerRadius: 9,
                                lightTrackOpacity: 0.05, lightFillOpacity: 0.12, widgetAccentable: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([
            state.window.map { "\(limit.title), \($0.remainingPercent) percent remaining" } ?? "\(limit.title) usage unknown",
            detail, reset?.countdown
        ].compactMap { $0 }.joined(separator: ". "))
    }

    private func detail(for window: QuotaWindow?, state: QuotaUsageState, weekly: Bool) -> String {
        if let current = state.window {
            guard let date = current.resetDate else { return "Reset time not reported" }
            return weekly ? "Resets \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))" : "Resets in"
        }
        if let window, let percent = account.lastReportedRemainingPercent(for: window, at: now) {
            return "Last reported \(percent)% remaining"
        }
        return state.status ?? "Unavailable"
    }

    private func resource(_ item: Resource) -> some View {
        let expiry = item.expiry.map { "Expires \($0.formatted(date: .abbreviated, time: .shortened))" }
        return VStack(alignment: .leading, spacing: 1) {
            Text("\(Image(systemName: item.symbol))\u{2009}\(item.title)")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(item.value.compactText)
                    .font(.system(size: 11, weight: .medium))
                    .layoutPriority(1)
                if let date = item.expiry {
                    Text("exp \(date.formatted(.dateTime.month(.abbreviated).day()))")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Available \(item.title.lowercased()): \(item.value.accessibilityText)", expiry].compactMap { $0 }.joined(separator: ". "))
        .help(["\(item.title): \(item.value.accessibilityText)", expiry].compactMap { $0 }.joined(separator: ". "))
    }
}

/// When a reading was taken, marked when it needs another check.
private struct OverviewUpdated: View {
    let date: Date?
    let issue: String?
    let attention: Bool
    let now: Date

    var body: some View {
        let text = CodexUsageViewerFormatting.updated(date, now: now)
        HStack(spacing: 3) {
            if attention {
                Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange)
            }
            Text(date == nil ? "—" : text.replacingOccurrences(of: "Updated ", with: ""))
        }
        .font(.system(size: 8))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([issue, text].compactMap { $0 }.joined(separator: ". "))
        .help([issue, text].compactMap { $0 }.joined(separator: " · "))
    }
}

private struct OverviewServiceCard: View {
    let account: MediaServiceAccount
    let accent: Color
    let now: Date

    private var stale: Bool { account.isStale(at: now) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            header
            if account.isConnected {
                balance
                Spacer(minLength: 0)
                VStack(spacing: 1.5) {
                    let cycle = [account.billing?.cycle, account.billing?.status?.rawValue].compactMap { $0 }.joined(separator: " · ")
                    line("Billing", cycle.isEmpty ? "Not reported" : cycle)
                    line(account.billingEvent.label, account.billingEvent.date.map { CodexUsageViewerFormatting.day($0, now: now) } ?? "Not reported")
                    line(account.resetLabel, account.creditDetails?.resetsAt.map { CodexUsageViewerFormatting.day($0, now: now) } ?? account.resetFallback)
                }
                .font(.system(size: 8.5))
                footer
            } else {
                Spacer(minLength: 0)
                Text(account.state == .needsSignIn ? "Sign in again in the app" : "Connect in the app")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .modifier(OverviewCardBackground(accent: accent))
        .accessibilityElement(children: .combine)
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: account.provider.symbolName)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(accent)
                .widgetAccentable()
                .frame(width: 17, height: 17)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(account.provider.displayName)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
            if account.isConnected, let plan = account.plan {
                OverviewPlanBadge(plan: plan, accent: accent)
            }
        }
        .frame(height: 17)
    }

    @ViewBuilder private var balance: some View {
        let unit = account.creditsUnit ?? "credits"
        let details = account.creditDetails
        // As in the main window: with extras, the bar and its caption cover the plan allowance only.
        let hasExtras = (details?.purchased ?? 0) > 0
            || (details?.planRemaining != nil && details?.planRemaining != account.creditsRemaining)
        // Shrink the whole line together; a balance must never lose digits.
        ViewThatFits(in: .horizontal) {
            ForEach([17, 15, 13, 11, 9, 7] as [CGFloat], id: \.self) { size in
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(stale ? "—" : account.formattedRemaining ?? "—")
                        .font(.system(size: size, weight: .semibold))
                        .foregroundStyle(stale || account.creditsRemaining == nil ? Color.secondary : accent)
                        .widgetAccentable()
                    if !stale, !hasExtras, let total = account.formattedTotal { Text("/ \(total)").fontWeight(.medium) }
                    Text(stale ? "Refresh needed" : unit)
                }
                .font(.system(size: min(9, size)))
                .fixedSize()
            }
        }
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .frame(height: 19)
        .accessibilityElement(children: .combine)

        if !stale, let fraction = account.remainingFraction {
            CodexUsageViewerQuotaTrack(remaining: Int((fraction * 100).rounded()), accent: accent, height: 3)
                .widgetAccentable()
            HStack(spacing: 4) {
                if hasExtras, let included = details?.planRemaining, let total = account.formattedTotal {
                    Text("Plan \(MediaServiceAccount.formatNumber(included)) / \(total)")
                } else if let used = account.usedCredits {
                    Text("\(MediaServiceAccount.formatNumber(used)) used")
                }
                Spacer(minLength: 0)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))) + " left").fixedSize()
            }
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        } else {
            Text(stale ? lastReported(unit: unit) ?? "Sync in the app" : account.issue ?? "Allowance unavailable")
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    /// The previous balance is history, never the current value.
    private func lastReported(unit: String) -> String? {
        guard let remaining = account.formattedRemaining, let updated = account.updatedAt, updated <= now else { return nil }
        return "Last reported \(remaining) \(unit)"
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Text(account.accountLabel ?? "")
                .truncationMode(.middle)
                .help(account.accountLabel ?? "")
            Spacer(minLength: 0)
            OverviewUpdated(date: account.updatedAt, issue: account.issue, attention: account.issue != nil || stale, now: now)
        }
        .font(.system(size: 8))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).fontWeight(.medium).monospacedDigit().minimumScaleFactor(0.8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}
