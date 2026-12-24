import AppKit
import SwiftUI

extension CodexUsageViewerStore {
    func canRefreshUsage(with media: MediaServiceStore) -> Bool {
        !isDemo && !isRefreshing && (accounts.contains(where: \.isConnected)
            || (!media.isRefreshing && media.connectedCount > 0))
    }

    /// Keep the toolbar and menu available for account checks during an automatic creative sync.
    func refreshUsage(with media: MediaServiceStore) async {
        guard canRefreshUsage(with: media) else { return }
        async let coding: Void = refresh()
        if !media.isRefreshing { await media.refreshAll() }
        await coding
    }
}

struct DashboardView: View {
    @ObservedObject var store: CodexUsageViewerStore
    @ObservedObject var mediaStore: MediaServiceStore
    @EnvironmentObject private var updateChecker: GitHubUpdateChecker
    @Environment(\.colorScheme) private var colorScheme
    @State private var disconnecting: AccountSnapshot?
    @State private var removing: AccountSnapshot?
    @State private var inspectingLimits: AccountSnapshot?
    @State private var showsSettings = false

    private var connectedCount: Int { store.accounts.filter(\.isConnected).count }
    private var refreshingUsage: Bool { store.isRefreshing || (connectedCount == 0 && mediaStore.isRefreshing) }

    var body: some View {
        ZStack {
            backdrop
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        topBar
                        if store.isDemo { previewBanner }
                        if let error = store.errorMessage {
                            notice(error, symbol: "exclamationmark.circle", color: .orange)
                        }
                        accountSection
                        MediaServicesSection(store: mediaStore, isDemo: store.isDemo)
                        localNotices
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: min(viewport.size.height, 780), alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(item: Binding(
            get: { store.login },
            set: { value in if value == nil { Task { await store.cancelLogin() } } }
        ), onDismiss: { Task { await store.cancelLogin() } }) { _ in
            ConnectionSheet(store: store)
        }
        .sheet(item: $mediaStore.activeSignIn, onDismiss: {
            if !store.isDemo { Task { await mediaStore.refreshAfterSignIn() } }
        }) { request in
            MediaServiceSignInSheet(request: request, store: mediaStore)
        }
        .sheet(item: $inspectingLimits) { account in
            AccountLimitsSheet(account: account, isDemo: store.isDemo)
        }
        .sheet(isPresented: $showsSettings) { CodexUsageViewerSettingsView(store: store) }
        .confirmationDialog(
            "Disconnect \(disconnecting?.displayName ?? "account")?",
            isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Disconnect account", role: .destructive) {
                guard let account = disconnecting else { return }
                Task { await store.disconnect(account.id) }
                disconnecting = nil
            }
        } message: {
            Text("This removes this account’s connection from AI Usage Viewer. You can sign in again at any time.")
        }
        .confirmationDialog(
            "Remove \(removing?.displayName ?? "account")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove account", role: .destructive) {
                guard let account = removing else { return }
                Task { await store.removeAccount(account.id) }
                removing = nil
            }
        } message: {
            Text("This signs out this account and removes its card and widget column. Your other accounts stay connected.")
        }
    }

    private var backdrop: some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: [CodexUsageViewerPalette.mint.opacity(colorScheme == .dark ? 0.065 : 0.055), .clear, CodexUsageViewerPalette.lilac.opacity(0.035)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 12) {
            CodexUsageViewerMark(size: 28)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("AI Usage Viewer")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .tracking(-0.4)
                    .accessibilityIdentifier("codexusageviewer.title")
                Text("v\(CodexUsageViewerVersion.display)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .accessibilityIdentifier("codexusageviewer.version")
                if case .available(let release) = updateChecker.state {
                    Link(destination: release.url) {
                        Label("Update \(release.version)", systemImage: "arrow.down.circle")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .help("View version \(release.version) on GitHub")
                    .accessibilityIdentifier("codexusageviewer.updateAvailable")
                }
            }

            Spacer(minLength: 8)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        Task { await store.refreshUsage(with: mediaStore) }
                    } label: {
                        HStack(spacing: 6) {
                            if refreshingUsage {
                                ProgressView().controlSize(.small).scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(refreshingUsage ? "Refreshing…" : "Refresh")
                        }
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("codexusageviewer.refresh")
                    .disabled(!store.canRefreshUsage(with: mediaStore))
                    .keyboardShortcut("r", modifiers: .command)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { store.setDemo(!store.isDemo) }
                    } label: {
                        Label(store.isDemo ? "Exit preview" : "Preview", systemImage: store.isDemo ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("codexusageviewer.preview")
                    .help("Explore the interface with clearly labeled sample accounts")

                    Button { showsSettings = true } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 16)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("AI Usage Viewer settings")
                    .accessibilityIdentifier("codexusageviewer.settings")
                    .help("Settings")
                }
                .controlSize(.regular)
            }
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Widget Accounts")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Circle()
                        .fill(connectedCount > 0 ? CodexUsageViewerPalette.mint : Color.secondary.opacity(0.5))
                        .frame(width: 5, height: 5)
                    Text(store.isDemo ? "Sample" : "\(connectedCount)/\(store.accounts.count) connected")
                }
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                Spacer()
                if store.canAddAccount {
                    Menu {
                        Button("Add Claude account") { Task { await store.addAccount(provider: .claude) } }
                        Button("Add Codex account") { Task { await store.addAccount(provider: .codex) } }
                        Button("Add Gemini account") { Task { await store.addAccount(provider: .gemini) } }
                    } label: {
                        Label("Add account", systemImage: "plus")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .accessibilityIdentifier("codexusageviewer.addAccount")
                }
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(store.accounts) { account in
                    AccountCard(
                        account: account,
                        isDemo: store.isDemo,
                        isRefreshing: store.isRefreshing && store.busyAccountIDs.contains(account.id),
                        canManage: store.canManageAccounts,
                        canRemove: store.canRemoveAccount,
                        isLocalAccount: { store.isLocalAccount(account) },
                        connect: { Task { await store.connect(account.id) } },
                        showLimits: { inspectingLimits = account },
                        disconnect: { disconnecting = account },
                        remove: { removing = account },
                        setProvider: { provider in Task { await store.setProvider(provider, for: account.id) } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var previewBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "eye")
                .foregroundStyle(CodexUsageViewerPalette.lilac)
            Text("Preview mode")
                .fontWeight(.semibold)
            Text("Sample accounts and usage figures.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(CodexUsageViewerPalette.lilac.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview mode. These are sample accounts and usage figures.")
        .accessibilityIdentifier("codexusageviewer.preview.banner")
    }

    @ViewBuilder
    private var localNotices: some View {
        let unmatched = AccountProvider.allCases.filter { provider in
            !store.isDemo
                && store.accounts.contains(where: { $0.provider == provider })
                && !store.accounts.contains(where: { $0.provider == provider && store.isLocalAccount($0) })
        }
        if !unmatched.isEmpty {
            let notices = ForEach(unmatched, id: \.self) { provider in
                Label(store.localStatus(for: provider) ?? "Checking local \(provider.displayName)…", systemImage: "desktopcomputer")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(localStatusIdentifier(for: provider))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { notices }
                VStack(alignment: .leading, spacing: 4) { notices }
            }
        }
    }

    private func localStatusIdentifier(for provider: AccountProvider) -> String {
        switch provider {
        case .codex: return "codexusageviewer.localStatus"
        case .claude: return "codexusageviewer.localClaudeStatus"
        case .gemini: return "codexusageviewer.localGeminiStatus"
        }
    }

    private func notice(_ text: String, symbol: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .padding(10)
        .background(color.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct AccountCard: View {
    var account: AccountSnapshot
    var isDemo: Bool
    var isRefreshing: Bool
    var canManage: Bool
    var canRemove: Bool
    var isLocalAccount: () -> Bool
    var connect: () -> Void
    var showLimits: () -> Void
    var disconnect: () -> Void
    var remove: () -> Void
    var setProvider: (AccountProvider) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var index: Int { CodexUsageViewerPalette.index(for: account.id) }
    private var accent: Color { CodexUsageViewerPalette.accent(for: index) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            VStack(alignment: .leading, spacing: 0) {
                cardHeader
                if account.isConnected {
                    connectedContent(now: timeline.date)
                } else {
                    disconnectedContent
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.62 : 0.84))
                    .overlay(alignment: .top) {
                        LinearGradient(colors: [accent.opacity(colorScheme == .dark ? 0.08 : 0.045), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.075 : 0.055), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.12 : 0.025), radius: 12, x: 0, y: 4)
            }
        }
    }

    private var cardHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            CodexUsageViewerProviderMark(provider: account.provider)
                .fill(accent)
                .frame(width: 17, height: 17)
                .frame(width: 34, height: 34)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                }
                .help(account.provider.displayName)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(account.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .minimumScaleFactor(0.85)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                        .help(account.displayName)
                        .accessibilityIdentifier("codexusageviewer.name.\(account.id)")
                    if let email = account.email, email != account.displayName {
                        Text(email)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .truncationMode(.middle)
                            .help(email)
                    }
                }
                .lineLimit(1)
                accountBadges
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if account.state != .disconnected || canRemove {
                Menu {
                    if account.isConnected {
                        Button("All usage limits", systemImage: "chart.bar.xaxis", action: showLimits)
                            .accessibilityIdentifier("codexusageviewer.limits.\(account.id)")
                        Divider()
                    }
                    if account.state != .disconnected {
                        Button("Reconnect", systemImage: "arrow.trianglehead.2.clockwise", action: connect)
                            .disabled(!canManage)
                        Button("Disconnect…", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive, action: disconnect)
                            .disabled(!canManage)
                    }
                    if canRemove {
                        Button("Remove account…", systemImage: "minus.circle", role: .destructive, action: remove)
                            .disabled(!canManage)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 17, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(account.displayName)")
                .accessibilityIdentifier("codexusageviewer.options.\(account.id)")
            }
        }
    }

    private var accountBadges: some View {
        HStack(spacing: 4) {
            Text(account.provider.displayName)
                .font(.system(size: 11, weight: .semibold))
                .fixedSize()
                .foregroundStyle(.primary)
                .accessibilityIdentifier("codexusageviewer.provider.\(account.id)")
            if account.isConnected, let plan = account.subscriptionDisplayName {
                Text(plan)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .help(plan)
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.09), in: Capsule())
                    .accessibilityLabel("Subscription plan: \(plan)")
                    .accessibilityIdentifier("codexusageviewer.plan.\(account.id)")
            }
            if isLocalAccount() {
                LocalAccountBadge(provider: account.provider)
                    .accessibilityIdentifier("codexusageviewer.loggedIn.\(account.id)")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
    }

    private func connectedContent(now: Date) -> some View {
        let count = account.usageWindows.count + (account.fableWindow == nil ? 0 : 1)
        return VStack(spacing: 0) {
            if count > 0 {
                ViewThatFits(in: .horizontal) {
                    if count > 1 {
                        HStack(spacing: 8) { quotaPanels(now: now) }
                            .frame(minWidth: CGFloat(count * 210 + (count - 1) * 8))
                    }
                    VStack(spacing: 8) { quotaPanels(now: now) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 10)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 24, weight: .ultraLight))
                        .foregroundStyle(accent)
                    Text("Usage not reported")
                        .font(.system(size: 12, weight: .medium))
                    Text("This account hasn’t reported its usage limits yet.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
            }
            AccountResourcesView(account: account, now: now)
                .frame(minHeight: 55, alignment: .top)
                .padding(.vertical, 10)
            HStack(spacing: 4) {
                if isRefreshing {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(accent)
                } else if account.issue != nil || account.isStale(at: now) || hasElapsedWindow(now: now) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                } else {
                    Circle().fill(accent.opacity(0.8)).frame(width: 4, height: 4)
                }
                Text(isDemo ? "Sample data" : status(now: now))
                    .lineLimit(account.issue == nil ? 1 : 2)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .help(account.issue ?? "Usage is the last value reported by this account. Reset times don’t confirm recovered usage until the next successful refresh.")
        }
    }

    @ViewBuilder
    private func quotaPanels(now: Date) -> some View {
        ForEach(Array(account.usageWindows.enumerated()), id: \.offset) { index, window in
            usageSummary(window, title: window.label, key: window.windowDurationMins.map(String.init) ?? "window-\(index)", now: now)
        }
        if let fable = account.fableWindow {
            usageSummary(fable, title: "Fable", key: "fable", now: now)
        }
    }

    private func usageSummary(_ window: QuotaWindow, title: String, key: String, now: Date) -> some View {
        let state = account.usage(for: window, at: now)
        let single = account.usageWindows.count + (account.fableWindow == nil ? 0 : 1) == 1
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: single ? 15 : 12, weight: .semibold))
                    Text(state.window == nil ? "Usage unknown" : "remaining")
                        .font(.system(size: single ? 12 : 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(state.window.map { "\($0.remainingPercent)%" } ?? "—")
                    .font(.system(size: single ? 44 : 28, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(state.window == nil ? Color.secondary : accent)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.window.map { "\(title), \($0.remainingPercent) percent remaining" }
                                 ?? "\(title) usage unknown. \(state.status ?? "")")
            .accessibilityIdentifier("codexusageviewer.usage.\(key).\(account.id)")
            .frame(maxHeight: .infinity)

            if let current = state.window {
                resetSummary(current, title: title, key: key, now: now)
            } else if let percent = account.lastReportedRemainingPercent(for: window, at: now) {
                let age = CodexUsageViewerFormatting.updated(account.updatedAt, now: now)
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last reported")
                        Text(age).font(.system(size: 9))
                    }
                    Spacer(minLength: 4)
                    Text("\(percent)% remaining")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title) last reported \(percent) percent remaining. \(age).")
            } else {
                Text(window.hasElapsed(at: now) ? "Reset passed · refresh to check" : state.status ?? "Unavailable")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { QuotaFillBackground(remaining: state.window?.remainingPercent, accent: accent) }
    }

    private func resetSummary(_ window: QuotaWindow, title: String, key: String, now: Date) -> some View {
        let progress = QuotaResetProgress(window: window, at: now)
        let resetDate = window.windowDurationMins == 10_080 ? window.resetDate : nil
        let countdown = progress?.countdown ?? "Unavailable"
        return VStack(spacing: 4) {
            HStack {
                Group {
                    if let resetDate {
                        Text("Resets \(resetDate, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .help(resetDate.formatted(date: .complete, time: .shortened))
                    } else {
                        Text("Resets in")
                    }
                }
                .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(countdown)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.system(size: 10))
            CodexUsageViewerResetTrack(fractionRemaining: progress?.fractionRemaining, accent: accent,
                                      segments: window.windowDurationMins == 10_080 ? 7 : 5,
                                      height: 4, spacing: 3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) time until reset")
        .accessibilityValue([countdown, resetDate?.formatted(date: .complete, time: .shortened)]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("codexusageviewer.reset.\(key).\(account.id)")
    }

    private var disconnectedContent: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .strokeBorder(accent.opacity(0.13), style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                    .frame(width: 76, height: 76)
                Circle()
                    .fill(accent.opacity(0.055))
                    .frame(width: 58, height: 58)
                Image(systemName: account.state == .needsSignIn ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle.badge.plus")
                    .font(.system(size: 24, weight: .ultraLight))
                    .foregroundStyle(accent)
            }
            .padding(.top, 16)
            Text(account.state == .needsSignIn ? "Reconnect this account" : "Connect a \(account.provider.displayName) account")
                .font(.system(size: 12, weight: .medium))
                .padding(.top, 12)
            Text(account.state == .needsSignIn
                 ? account.issue ?? "Sign in to see current usage again."
                 : "Choose the matching Chrome profile.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)
            if account.state == .disconnected {
                Picker("Account provider", selection: Binding(
                    get: { account.provider }, set: { setProvider($0) }
                )) {
                    Text("Claude").tag(AccountProvider.claude)
                    Text("Codex").tag(AccountProvider.codex)
                    Text("Gemini").tag(AccountProvider.gemini)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.top, 12)
                .disabled(!canManage)
                .accessibilityLabel("Provider for \(account.displayName)")
                .accessibilityIdentifier("codexusageviewer.providerPicker.\(account.id)")
            }
            Spacer(minLength: 14)
            Button(action: connect) {
                Label(account.state == .needsSignIn ? "Sign in again" : "Connect account", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.regular)
            .disabled(!canManage)
            .accessibilityLabel("Connect \(account.displayName)")
            .accessibilityIdentifier("codexusageviewer.connect.\(account.id)")
        }
        .frame(maxWidth: .infinity)
    }

    private func status(now: Date) -> String {
        if isRefreshing { return account.issue == nil ? "Refreshing…" : "Retrying…" }
        if let issue = account.issue { return issue }
        if account.isStale(at: now) { return "Out of date · \(CodexUsageViewerFormatting.updated(account.updatedAt, now: now).lowercased())" }
        if hasElapsedWindow(now: now) { return "Reset passed · refresh to check" }
        return CodexUsageViewerFormatting.updated(account.updatedAt, now: now)
    }

    private func hasElapsedWindow(now: Date) -> Bool {
        (account.usageWindows + [account.fableWindow].compactMap { $0 }).contains { $0.hasElapsed(at: now) }
    }
}

struct LocalAccountBadge: View {
    let provider: AccountProvider
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "desktopcomputer")
            Text("Logged In")
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.primary)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .glassEffect(.regular, in: .capsule)
        .fixedSize()
        .help("Currently signed in to local \(provider.displayName)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Logged In")
        .accessibilityHint("Currently signed in to local \(provider.displayName)")
    }
}

private struct AccountResourcesView: View {
    let account: AccountSnapshot
    let now: Date

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            switch account.provider {
            case .codex:
                resource("Credits", symbol: "c.circle", value: account.creditsValue(at: now), expiry: nil, key: "credits",
                         description: "Available credit balance reported by this account.")
                resource("Usage resets", symbol: "arrow.counterclockwise", value: account.resetsValue(at: now),
                         expiry: .some(account.resetExpiry(at: now)), key: "availableResets",
                         description: "Earned usage resets available to use. Separate from the automatic reset countdowns.")
            case .claude:
                resource("Credits", symbol: "c.circle", value: account.creditsValue(at: now), expiry: nil, key: "credits",
                         description: "Purchased extra usage credit balance reported by this Claude account. Separate from its monthly spending limit.")
                if account.hasEarnedResets {
                    resource("Usage resets", symbol: "arrow.counterclockwise", value: account.resetsValue(at: now),
                             expiry: .some(account.resetExpiry(at: now)), key: "availableResets",
                             description: "Earned resets that refill the 5-hour or weekly limits.")
                    resource("Fable resets", symbol: "sparkle", value: account.resetsValue(fable: true, at: now),
                             expiry: .some(account.resetExpiry(fable: true, at: now)), key: "fableResets",
                             description: "Earned resets that give back what Fable used this week.")
                }
            case .gemini:
                resource("AI credits", symbol: "c.circle", value: account.creditsValue(at: now), expiry: nil, key: "credits",
                         description: "Available AI credit balance reported by this Gemini account.")
            }
        }
        .padding(.top, 10)
        .overlay(alignment: .top) { Divider().opacity(0.6) }
    }

    /// `expiry` is nil for resources without one; `.some(nil)` is an unknown expiry.
    private func resource(_ title: String, symbol: String, value: AccountResourceValue, expiry: Date??,
                          key: String, description: String) -> some View {
        let expiryText: String? = switch (expiry, value) {
        case (nil, _), (_, .amount("0")): nil
        case (.some(.some(let date)), _): "Expires \(date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
        case (.some(nil), _): "Expiry unknown"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(value.text)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let expiryText {
                Text(expiryText)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help([description, value.accessibilityText, expiryText].compactMap { $0 }.joined(separator: " "))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Available \(title.lowercased()): \(value.accessibilityText)", expiryText].compactMap { $0 }.joined(separator: ". "))
        .accessibilityIdentifier("codexusageviewer.\(key).\(account.id)")
    }
}

private struct AccountLimitsSheet: View {
    let account: AccountSnapshot
    let isDemo: Bool
    @Environment(\.dismiss) private var dismiss

    private var accent: Color {
        CodexUsageViewerPalette.accent(for: CodexUsageViewerPalette.index(for: account.id))
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 11) {
                    CodexUsageViewerProviderMark(provider: account.provider)
                        .fill(accent)
                        .frame(width: 22, height: 22)
                        .frame(width: 42, height: 42)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                        }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("All usage limits")
                            .font(.system(size: 22, weight: .semibold))
                            .tracking(-0.5)
                            .accessibilityIdentifier("codexusageviewer.limits.title")
                        Text("\(account.provider.displayName) · \(account.displayName)")
                            .font(.system(size: 13, weight: .medium))
                        if let email = account.email {
                            Text(email)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                }

                if isDemo {
                    Label("Sample usage · preview mode", systemImage: "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(CodexUsageViewerPalette.lilac)
                }

                AccountResourcesView(account: account, now: context.date)

                if let warning = historicalWarning(now: context.date) {
                    Label(warning, systemImage: "clock.badge.exclamationmark")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if account.buckets.isEmpty {
                            Text("This account hasn’t reported any usage limits yet.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 16)
                        }
                        ForEach(account.buckets) { bucket in
                            VStack(alignment: .leading, spacing: 12) {
                                Text(bucket.title)
                                    .font(.system(size: 13, weight: .semibold))
                                if let primary = bucket.primary {
                                    limitWindow(primary, id: "\(bucket.id).primary", now: context.date)
                                }
                                if let secondary = bucket.secondary {
                                    limitWindow(secondary, id: "\(bucket.id).secondary", now: context.date)
                                }
                                if bucket.primary == nil && bucket.secondary == nil {
                                    Text("No usage windows reported")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
                .frame(maxHeight: 330)

                HStack {
                    Text(isDemo ? "Sample data" : CodexUsageViewerFormatting.updated(account.updatedAt, now: context.date))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("codexusageviewer.limits.done")
                }
            }
            .padding(24)
        }
        .frame(width: 490, height: 540)
        .onExitCommand { dismiss() }
    }

    private func limitWindow(_ window: QuotaWindow, id: String, now: Date) -> some View {
        let historical = account.isStale(at: now) || account.issue != nil || window.hasElapsed(at: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(window.label)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(historical ? "\(window.remainingPercent)% last reported" : "\(window.remainingPercent)% remaining")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(historical ? Color.secondary : accent)
                    .monospacedDigit()
            }
            CodexUsageViewerQuotaTrack(remaining: window.remainingPercent, accent: accent)
            Text(CodexUsageViewerFormatting.reset(window, now: now))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(window.label), \(window.remainingPercent)% \(historical ? "last reported" : "remaining"). \(CodexUsageViewerFormatting.reset(window, now: now))")
        .accessibilityIdentifier("codexusageviewer.limits.\(id)")
    }

    private func historicalWarning(now: Date) -> String? {
        if let issue = account.issue { return "\(issue) Values below are the last reported figures." }
        if account.isStale(at: now) { return "Usage hasn’t refreshed recently. Values below are the last reported figures." }
        if account.buckets.contains(where: { $0.primary?.hasElapsed(at: now) == true || $0.secondary?.hasElapsed(at: now) == true }) {
            return "A reset time has passed since the last update. Refresh to confirm recovered limits."
        }
        return nil
    }
}
