import SwiftUI

struct MediaServicesSection: View {
    @ObservedObject var store: MediaServiceStore
    let isDemo: Bool
    @State private var disconnecting: MediaServiceProvider?
    @State private var forgettingSignIn = false
    @Environment(\.scenePhase) private var scenePhase

    private var accounts: [MediaServiceAccount] { store.displayedAccounts(isDemo: isDemo) }
    private var connectedCount: Int { accounts.filter(\.isConnected).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Creative Services")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Circle()
                        .fill(connectedCount > 0 ? CodexUsageViewerPalette.mint : Color.secondary.opacity(0.5))
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                    Text(isDemo ? "Sample" : "\(connectedCount)/\(accounts.count) connected")
                }
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                Text("·  App only")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                if !isDemo && accounts.count - connectedCount > 1 {
                    Button("Connect all…", systemImage: "plus") {
                        store.activeSignIn = MediaSignInRequest(providers: accounts.filter { !$0.isConnected }.map(\.provider))
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .medium))
                    .help("Connect the remaining services in one shared browser session")
                }
                if !isDemo {
                    Menu {
                        Button("Forget shared sign-in…", systemImage: "person.crop.circle.badge.minus") {
                            forgettingSignIn = true
                        }
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Shared browser session")
                    .help("Creative services share a private sign-in session in this app")
                }
                if !isDemo && connectedCount > 0 {
                    Button {
                        Task { await store.refreshAll() }
                    } label: {
                        HStack(spacing: 4) {
                            if store.isRefreshing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Sync")
                        }
                        .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(store.isRefreshing)
                    .help("Refresh connected creative services")
                }
            }

            MediaServiceGrid {
                ForEach(accounts) { account in
                    MediaServiceCard(
                        account: account,
                        isDemo: isDemo,
                        isRefreshing: !isDemo && store.refreshingProviders.contains(account.provider),
                        openSignIn: { store.activeSignIn = MediaSignInRequest(providers: [account.provider]) },
                        refresh: { Task { await store.refresh(account.provider) } },
                        disconnect: { disconnecting = account.provider }
                    )
                }
            }
        }
        .task(id: !isDemo && scenePhase == .active) {
            guard !isDemo, scenePhase == .active else { return }
            while !Task.isCancelled {
                await store.refreshAll(onlyIfNeeded: true)
                do { try await Task.sleep(for: .seconds(MediaRefreshQueue.interval)) } catch { return }
            }
        }
        .confirmationDialog("Forget shared sign-in?", isPresented: $forgettingSignIn, titleVisibility: .visible) {
            Button("Forget sign-in", role: .destructive) {
                Task { await store.forgetSharedSignIn() }
            }
        } message: {
            Text("Clears Google and other sign-in sites in the shared browser. Creative service sessions and your regular browser are kept.")
        }
        .confirmationDialog(
            "Disconnect \(disconnecting?.displayName ?? "service")?",
            isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) {
                guard let provider = disconnecting else { return }
                Task { await store.disconnect(provider) }
                disconnecting = nil
            }
        } message: {
            Text("This clears the service’s website data in the app. Your other services and the shared Google sign-in stay connected.")
        }
    }
}

/// Keep all four services in one row or two balanced rows. Measure the tallest
/// card so mixed connection states share a baseline without a fixed card height.
private struct MediaServiceGrid: Layout {
    private let spacing: CGFloat = 12
    private let minimumWidth: CGFloat = 192

    private func grid(width: CGFloat, count: Int) -> (columns: Int, rows: Int, cardWidth: CGFloat) {
        let capacity = width >= 4 * minimumWidth + 3 * spacing ? 4 : (width >= 2 * minimumWidth + spacing ? 2 : 1)
        let columns = min(capacity, max(1, count))
        let rows = max(1, (count + columns - 1) / columns)
        return (columns, rows, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 4 * minimumWidth + 3 * spacing
        let layout = grid(width: width, count: subviews.count)
        let cardSize = ProposedViewSize(width: layout.cardWidth, height: nil)
        let height = subviews.map { $0.sizeThatFits(cardSize).height }.max() ?? 0
        return CGSize(width: width, height: CGFloat(layout.rows) * (height + spacing) - spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = grid(width: bounds.width, count: subviews.count)
        let rowHeight = (bounds.height + spacing) / CGFloat(layout.rows) - spacing
        let cardSize = ProposedViewSize(width: layout.cardWidth, height: rowHeight)
        for (index, card) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % layout.columns) * (layout.cardWidth + spacing)
            let y = bounds.minY + CGFloat(index / layout.columns) * (rowHeight + spacing)
            card.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: cardSize)
        }
    }
}

private struct MediaServiceCard: View {
    let account: MediaServiceAccount
    let isDemo: Bool
    let isRefreshing: Bool
    let openSignIn: () -> Void
    let refresh: () -> Void
    let disconnect: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showingDetails = false

    private var accent: Color {
        switch account.provider {
        case .higgsfield: return CodexUsageViewerPalette.mint
        case .runway:     return CodexUsageViewerPalette.lilac
        case .suno:       return CodexUsageViewerPalette.apricot
        case .mureka:     return Color(red: 0.30, green: 0.56, blue: 0.88)
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            VStack(alignment: .leading, spacing: 8) {
                header
                if account.isConnected {
                    connectedBody(now: timeline.date)
                } else {
                    disconnectedBody
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 116, maxHeight: .infinity, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.62 : 0.84))
                    .overlay(alignment: .topLeading) {
                        LinearGradient(colors: [accent.opacity(colorScheme == .dark ? 0.08 : 0.045), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.075 : 0.055), lineWidth: 1)
                    }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image(systemName: account.provider.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 26, height: 26)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            Text(account.provider.displayName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)

            if account.isConnected, let plan = account.plan {
                Text(plan)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.10), in: Capsule())
                    .minimumScaleFactor(0.8)
                    .help(plan)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if isRefreshing {
                ProgressView().controlSize(.mini)
            } else if !isDemo {
                Menu {
                    if account.isConnected {
                        Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    }
                    Button(account.isConnected ? "Open billing page" : "Sign in", systemImage: "globe", action: openSignIn)
                    if account.state != .disconnected {
                        Divider()
                        Button("Disconnect…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive, action: disconnect)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(account.provider.displayName)")
            }
        }
    }

    private func connectedBody(now: Date) -> some View {
        let stale = account.isStale(at: now)
        let billing = account.billing
        let cycle = [billing?.cycle, billing?.status?.rawValue].compactMap { $0 }.joined(separator: " · ")
        let summary = account.creditDetails
        let hasExtras = (summary?.purchased ?? 0) > 0 || (summary?.planRemaining != nil && summary?.planRemaining != account.creditsRemaining)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(stale ? "—" : account.formattedRemaining ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(stale || account.creditsRemaining == nil ? Color.secondary : accent)
                    .minimumScaleFactor(0.75)
                if let total = account.formattedTotal, !stale, !hasExtras {
                    Text("/ \(total)").fontWeight(.medium).monospacedDigit()
                }
                Text(stale ? (isRefreshing ? "Syncing…" : "Refresh needed") : account.creditsUnit ?? "credits")
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .allowsTightening(true)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)

            if let fraction = account.remainingFraction, !stale {
                CodexUsageViewerQuotaTrack(remaining: Int((fraction * 100).rounded()), accent: accent, height: 4)
                HStack {
                    if hasExtras, let included = summary?.planRemaining, let total = account.formattedTotal {
                        Text("Plan  \(MediaServiceAccount.formatNumber(included)) / \(total)")
                    } else if let used = account.usedCredits {
                        Text("\(MediaServiceAccount.formatNumber(used)) used")
                    }
                    Spacer(minLength: 0)
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))) + " left")
                        .fixedSize()
                }
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            } else {
                Text(stale && isRefreshing ? CodexUsageViewerFormatting.updated(account.updatedAt, now: now)
                     : account.issue ?? (stale ? "Sync to check the balance" : "Allowance unavailable"))
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    .frame(minHeight: 22)
            }

            Spacer(minLength: 0)
            VStack(spacing: 4) {
                line("Billing", value: cycle.isEmpty ? "Not reported" : cycle)
                dateLine(account.billingEvent.label, date: account.billingEvent.date, now: now)
                dateLine(account.resetLabel, date: summary?.resetsAt, now: now, fallback: account.resetFallback)
            }
            .font(.system(size: 10.5))
            Divider()
            HStack(spacing: 5) {
                if account.issue != nil || stale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(account.issue ?? "Refresh needed")
                } else {
                    Circle().fill(accent.opacity(0.8)).frame(width: 4, height: 4)
                }
                Text(account.accountLabel ?? CodexUsageViewerFormatting.updated(account.updatedAt, now: now))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Details") { showingDetails = true }
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .accessibilityLabel("\(account.provider.displayName) usage details")
                    .popover(isPresented: $showingDetails) {
                        MediaUsageDetails(account: account, now: now)
                    }
            }
            .font(.system(size: 10.5))
            .help([account.accountLabel, account.issue, CodexUsageViewerFormatting.updated(account.updatedAt, now: now)]
                .compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func line(_ label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).fontWeight(.medium).monospacedDigit()
        }
        .lineLimit(1)
        .minimumScaleFactor(0.88)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func dateLine(_ label: String, date: Date?, now: Date, fallback: String = "Not reported") -> some View {
        if let date {
            let calendar = Calendar.current
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
            let short = date.formatted(.dateTime.month(.abbreviated).day())
            let value = days >= 90 || date < now ? date.formatted(date: .abbreviated, time: .omitted)
                : short + " · " + (days > 0 ? "\(days)d" : date.formatted(date: .omitted, time: .shortened))
            line(label, value: value)
                .help(date.formatted())
                .accessibilityLabel("\(label) \(date.formatted())")
        } else {
            line(label, value: fallback)
        }
    }

    private var disconnectedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(account.state == .needsSignIn ? (account.issue ?? "Sign in again") : "Not connected")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button(action: openSignIn) {
                Label(account.state == .needsSignIn ? "Sign in again" : "Connect", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .disabled(isDemo)
        }
    }
}

private extension MediaServiceAccount {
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

private struct MediaUsageDetails: View {
    let account: MediaServiceAccount
    let now: Date

    var body: some View {
        let billing = account.billing
        let credits = account.creditDetails
        VStack(alignment: .leading, spacing: 8) {
            Text(account.provider.displayName).font(.headline)
            if let label = account.accountLabel { Text(label).textSelection(.enabled) }
            Divider()
            row("Plan", account.plan ?? "Not reported")
            if let cycle = billing?.cycle { row("Billing", cycle) }
            if let status = billing?.status { row("Subscription", status.rawValue) }
            if let price = billing?.price, let currency = billing?.currency, currency.count == 3 {
                row("Plan price", price.formatted(.currency(code: currency.uppercased())))
            }
            amount("Seats", billing?.seats)
            if let price = billing?.pricePerSeatUSD { row("Price per seat", price.formatted(.currency(code: "USD"))) }
            date("Subscribed", billing?.startedAt)
            date("Period start", billing?.periodStart)
            date("Period end", billing?.periodEnd)
            date("Renews", billing?.renewsAt)
            if billing?.endsAt != billing?.periodEnd { date("Ends", billing?.endsAt) }
            Divider()
            let stale = account.isStale(at: now)
            if !stale {
                row("Available", account.formattedRemaining.map { "\($0) \(account.creditsUnit ?? "credits")" } ?? "Not reported")
                amount("Plan allowance", account.creditsTotal)
                amount("Plan balance", credits?.planRemaining)
                amount("Plan used", account.usedCredits)
                amount("Extra credits", credits?.purchased)
                amount("Total Gold", credits?.totalGold)
                amount("Gold used", credits?.usedGold)
                if let bonus = credits?.bonus, bonus > 0 {
                    amount("Including bonus", bonus)
                    date("Bonus expires", credits?.bonusExpiresAt)
                }
                if let limits = credits?.additionalLimits {
                    ForEach(limits, id: \.name) { limit in
                        if let reset = limit.resetsAt, reset <= now {
                            row(limit.name, "Refresh needed")
                        } else {
                            row(limit.name, MediaServiceAccount.formatNumber(limit.remaining)
                                + (limit.total.map { " / " + MediaServiceAccount.formatNumber($0) } ?? ""))
                        }
                        if limit.resetsAt != credits?.resetsAt { date("\(limit.name) reset", limit.resetsAt) }
                    }
                }
            } else {
                if let remaining = account.formattedRemaining, let updated = account.updatedAt, updated <= now {
                    row("Last reported", "\(remaining) \(account.creditsUnit ?? "credits")")
                }
                date("Reported at", account.updatedAt)
                Text("Refresh to check current balances.").foregroundStyle(.secondary)
            }
            row(account.resetLabel, credits?.resetsAt?.formatted() ?? account.resetFallback)
            Divider()
            if let issue = account.issue { Text(issue).foregroundStyle(.secondary) }
            if !stale { date("Updated", account.updatedAt) }
        }
        .font(.callout)
        .padding(18)
        .frame(width: 330)
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).foregroundStyle(.primary).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func date(_ label: String, _ value: Date?) -> some View {
        if let value { row(label, value.formatted()) }
    }

    @ViewBuilder private func amount(_ label: String, _ value: Double?) -> some View {
        if let value { row(label, MediaServiceAccount.formatNumber(value)) }
    }
}
