import AppKit
import SwiftUI

struct DashboardView: View {
    @ObservedObject var store: CodexUsageViewerStore
    @EnvironmentObject private var updateChecker: GitHubUpdateChecker
    @Environment(\.colorScheme) private var colorScheme
    @State private var disconnecting: AccountSnapshot?
    @State private var removing: AccountSnapshot?
    @State private var inspectingLimits: AccountSnapshot?
    @State private var showsSettings = false

    private var connectedCount: Int { store.accounts.filter(\.isConnected).count }

    var body: some View {
        ZStack {
            backdrop
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    if store.isDemo { previewBanner }
                    if let error = store.errorMessage {
                        notice(error, symbol: "exclamationmark.circle", color: .orange)
                    }
                    accountSection
                    footer
                }
                .padding(.horizontal, 32)
                .padding(.top, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: 1_180)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(minWidth: 820, minHeight: 610)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(item: Binding(
            get: { store.login },
            set: { value in if value == nil { Task { await store.cancelLogin() } } }
        ), onDismiss: { Task { await store.cancelLogin() } }) { _ in
            ConnectionSheet(store: store)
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

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            HStack(spacing: 12) {
                CodexUsageViewerMark(size: 39)
                VStack(alignment: .leading, spacing: 6) {
                    Text("AI Usage Viewer")
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                        .tracking(-0.6)
                        .accessibilityIdentifier("codexusageviewer.title")
                    HStack(spacing: 8) {
                        Text("Version \(CodexUsageViewerVersion.display)")
                            .accessibilityIdentifier("codexusageviewer.version")
                        if case .available(let release) = updateChecker.state {
                            Link(destination: release.url) {
                                Label("Update \(release.version)", systemImage: "arrow.down.circle")
                            }
                            .help("View version \(release.version) on GitHub")
                            .accessibilityIdentifier("codexusageviewer.updateAvailable")
                        }
                        Circle().fill(.tertiary).frame(width: 2, height: 2)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(connectedCount > 0 ? CodexUsageViewerPalette.mint : Color.secondary.opacity(0.5))
                                .frame(width: 4, height: 4)
                            Text(store.isDemo ? "Sample accounts" : "\(connectedCount) of \(store.accounts.count) connected")
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 9) {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        HStack(spacing: 7) {
                            if store.isRefreshing {
                                ProgressView().controlSize(.small).scaleEffect(0.8)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(store.isRefreshing ? "Refreshing…" : "Refresh")
                        }
                        .frame(minWidth: 82)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("codexusageviewer.refresh")
                    .disabled(store.isRefreshing || store.isDemo || connectedCount == 0)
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
                        Image(systemName: "slider.horizontal.3").frame(width: 17)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("AI Usage Viewer settings")
                    .accessibilityIdentifier("codexusageviewer.settings")
                    .help("Settings")
                }
                .controlSize(.large)
            }
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(store.accounts.count) of 3 accounts")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("Add Claude account") { Task { await store.addAccount(provider: .claude) } }
                    Button("Add Codex account") { Task { await store.addAccount(provider: .codex) } }
                    Button("Add Gemini account") { Task { await store.addAccount(provider: .gemini) } }
                } label: {
                    Label("Add account", systemImage: "plus")
                }
                .buttonStyle(.glass)
                .disabled(!store.canAddAccount)
                .accessibilityIdentifier("codexusageviewer.addAccount")
            }
            HStack(alignment: .top, spacing: 16) {
                ForEach(store.accounts) { account in
                    AccountCard(
                        account: account,
                        isDemo: store.isDemo,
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
            // Equal card heights; Claude cards with a Fable limit are taller.
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var previewBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye")
                .foregroundStyle(CodexUsageViewerPalette.lilac)
            Text("Preview mode")
                .fontWeight(.semibold)
            Text("These are sample accounts and usage figures.")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(CodexUsageViewerPalette.lilac.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview mode. These are sample accounts and usage figures.")
        .accessibilityIdentifier("codexusageviewer.preview.banner")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 18) {
                Label(connectedCount == 0
                      ? "Connect each account using its matching Chrome profile."
                      : "Add a widget: control-click your desktop → Edit Widgets → AI Usage Viewer.",
                      systemImage: connectedCount == 0 ? "person.crop.rectangle.stack" : "rectangle.on.rectangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Label("Stored on this Mac", systemImage: "lock.shield")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                    .help("Each account connection stays on this Mac. Widgets receive usage snapshots, never credentials.")
            }
            ForEach(AccountProvider.allCases, id: \.self) { provider in
                if !store.isDemo, store.accounts.contains(where: { $0.provider == provider }),
                   !store.accounts.contains(where: { $0.provider == provider && store.isLocalAccount($0) }) {
                    Label(store.localStatus(for: provider) ?? "Checking the account signed in to local \(provider.displayName)…", systemImage: "desktopcomputer")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(localStatusIdentifier(for: provider))
                }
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
        .font(.system(size: 12))
        .padding(12)
        .background(color.opacity(0.075), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct AccountCard: View {
    var account: AccountSnapshot
    var isDemo: Bool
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
                accountBadges
                    .padding(.top, 12)
                if account.isConnected {
                    connectedContent(now: timeline.date)
                } else {
                    disconnectedContent
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 495, maxHeight: .infinity, alignment: .top)
            .background {
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.62 : 0.84))
                    .overlay(alignment: .top) {
                        LinearGradient(colors: [accent.opacity(colorScheme == .dark ? 0.08 : 0.045), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 22)
                            .strokeBorder(.primary.opacity(colorScheme == .dark ? 0.075 : 0.055), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.12 : 0.025), radius: 15, x: 0, y: 5)
            }
        }
    }

    private var cardHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            CodexUsageViewerProviderMark(provider: account.provider)
                .fill(accent)
                .frame(width: 19, height: 19)
                .frame(width: 38, height: 38)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                }
                .help(account.provider.displayName)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(account.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(account.displayName)
                    .accessibilityIdentifier("codexusageviewer.name.\(account.id)")
                if let email = account.email, email != account.displayName {
                    Text(email)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(email)
                } else if !account.isConnected {
                    Text(account.state == .needsSignIn ? "Sign in again" : "Not connected")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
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
                        .frame(width: 17, height: 23)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(account.displayName)")
                .accessibilityIdentifier("codexusageviewer.options.\(account.id)")
            }
        }
        .frame(height: 60, alignment: .top)
    }

    private var accountBadges: some View {
        HStack(spacing: 7) {
            Text(account.provider.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityIdentifier("codexusageviewer.provider.\(account.id)")
            if account.isConnected, let plan = account.subscriptionDisplayName {
                Text(plan)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.09), in: Capsule())
                    .accessibilityLabel("Subscription plan: \(plan)")
                    .accessibilityIdentifier("codexusageviewer.plan.\(account.id)")
            }
            if isLocalAccount() {
                LocalAccountBadge(provider: account.provider)
                    .accessibilityIdentifier("codexusageviewer.loggedIn.\(account.id)")
            }
            Spacer(minLength: 0)
        }
        .frame(height: 23, alignment: .leading)
    }

    private func connectedContent(now: Date) -> some View {
        VStack(spacing: 0) {
            if !account.usageWindows.isEmpty {
                VStack(spacing: 10) {
                    ForEach(Array(account.usageWindows.enumerated()), id: \.offset) { index, window in
                        usageSummary(window, title: window.label, key: window.windowDurationMins.map(String.init) ?? "window-\(index)", now: now)
                    }
                    if let fable = account.fableWindow {
                        usageSummary(fable, title: "Fable", key: "fable", now: now)
                    }
                }
                .padding(.top, 18)
            } else {
                VStack(spacing: 9) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 29, weight: .ultraLight))
                        .foregroundStyle(accent)
                    Text("Usage not reported")
                        .font(.system(size: 13, weight: .medium))
                    Text("This account hasn’t reported its usage limits yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 233)
            }
            AccountResourcesView(account: account, now: now)
                .padding(.top, 16)
            Spacer(minLength: 12)
            HStack(spacing: 4) {
                if account.issue != nil || account.isStale(at: now) || hasElapsedWindow(now: now) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                } else {
                    Circle().fill(accent.opacity(0.8)).frame(width: 4, height: 4)
                }
                Text(isDemo ? "Sample data" : status(now: now))
                    .lineLimit(1)
                Spacer(minLength: 0)

            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
            .help(account.issue ?? "Usage is the last value reported by this account. Reset times don’t confirm recovered usage until the next successful refresh.")
        }
    }

    private func usageSummary(_ window: QuotaWindow, title: String, key: String, now: Date) -> some View {
        let state = account.usage(for: window, at: now)
        let progress = state.window.flatMap { QuotaResetProgress(window: $0, at: now) }
        // Weekly limits also show their own reset date.
        let resetDate = window.windowDurationMins == 10_080 ? state.window?.resetDate : nil
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(state.window == nil ? "Usage unknown" : "remaining")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(state.window.map { "\($0.remainingPercent)%" } ?? "—")
                    .font(.system(size: 30, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(state.window == nil ? Color.secondary : accent)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.window.map { "\(title), \($0.remainingPercent) percent remaining" }
                                 ?? "\(title) usage unknown. \(state.status ?? "")")
            .accessibilityIdentifier("codexusageviewer.usage.\(key).\(account.id)")

            VStack(spacing: 5) {
                HStack {
                    Text("Resets in")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(progress?.countdown ?? (state.status ?? "Unavailable"))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .font(.system(size: 10))
                CodexUsageViewerResetTrack(fractionRemaining: progress?.fractionRemaining, accent: accent,
                                          segments: window.windowDurationMins == 10_080 ? 7 : 5,
                                          height: 5, spacing: 3)
                if let resetDate {
                    Text(resetDate, format: .dateTime.weekday(.wide).day().month(.wide).hour().minute())
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title) time until reset")
            .accessibilityValue([progress?.countdown ?? (state.status ?? "Unavailable"),
                                 resetDate?.formatted(date: .complete, time: .shortened)].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("codexusageviewer.reset.\(key).\(account.id)")
        }
        .padding(12)
        .background {
            usageBarBackground(remaining: state.window?.remainingPercent)
        }
    }

    private func usageBarBackground(remaining: Int?) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                accent.opacity(colorScheme == .dark ? 0.055 : 0.04)
                if let remaining, remaining > 0 {
                    accent.opacity(colorScheme == .dark ? 0.14 : 0.10)
                        .frame(width: geometry.size.width * CGFloat(remaining) / 100)
                        .overlay(alignment: .trailing) {
                            if remaining < 100 {
                                accent.opacity(colorScheme == .dark ? 0.24 : 0.18)
                                    .frame(width: 0.5)
                            }
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var disconnectedContent: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .strokeBorder(accent.opacity(0.13), style: StrokeStyle(lineWidth: 1, dash: [3, 6]))
                    .frame(width: 116, height: 116)
                Circle()
                    .fill(accent.opacity(0.055))
                    .frame(width: 87, height: 87)
                Image(systemName: account.state == .needsSignIn ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle.badge.plus")
                    .font(.system(size: 34, weight: .ultraLight))
                    .foregroundStyle(accent)
            }
            .padding(.top, 26)
            Text(account.state == .needsSignIn ? "Reconnect this account" : "Connect a \(account.provider.displayName) account")
                .font(.system(size: 12, weight: .medium))
                .padding(.top, 16)
            Text(account.state == .needsSignIn
                 ? account.issue ?? "Sign in to see current usage again."
                 : "Choose the matching Chrome profile.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 5)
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
                .padding(.top, 16)
                .disabled(!canManage)
                .accessibilityLabel("Provider for \(account.displayName)")
                .accessibilityIdentifier("codexusageviewer.providerPicker.\(account.id)")
            }
            Spacer()
            Button(action: connect) {
                Label(account.state == .needsSignIn ? "Sign in again" : "Connect account", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(!canManage)
            .accessibilityLabel("Connect \(account.displayName)")
            .accessibilityIdentifier("codexusageviewer.connect.\(account.id)")
            Text("Private \(account.provider.displayName) connection")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
    }

    private func status(now: Date) -> String {
        if account.issue != nil { return "Update unavailable · refresh to check" }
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
        Label("Logged In", systemImage: "desktopcomputer")
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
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
        HStack(alignment: .top, spacing: 16) {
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
        .padding(.top, 12)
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
        return VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(value.text)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let expiryText {
                Text(expiryText)
                    .font(.system(size: 10))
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
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 11) {
                    CodexUsageViewerProviderMark(provider: account.provider)
                        .fill(accent)
                        .frame(width: 22, height: 22)
                        .frame(width: 43, height: 43)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                        }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("All usage limits")
                            .font(.system(size: 24, weight: .semibold))
                            .tracking(-0.65)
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
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.075), in: RoundedRectangle(cornerRadius: 11))
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if account.buckets.isEmpty {
                            Text("This account hasn’t reported any usage limits yet.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 16)
                        }
                        ForEach(account.buckets) { bucket in
                            VStack(alignment: .leading, spacing: 15) {
                                Text(bucket.title)
                                    .font(.system(size: 14, weight: .semibold))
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
                            .padding(17)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 15))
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
            .padding(28)
        }
        .frame(width: 500, height: 560)
        .onExitCommand { dismiss() }
    }

    private func limitWindow(_ window: QuotaWindow, id: String, now: Date) -> some View {
        let historical = account.isStale(at: now) || account.issue != nil || window.hasElapsed(at: now)
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(window.label)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(window.remainingPercent)% \(historical ? "last reported" : "remaining")")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
            CodexUsageViewerQuotaTrack(remaining: window.remainingPercent, accent: accent)
            Text(CodexUsageViewerFormatting.reset(window, now: now))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(window.label), \(window.remainingPercent)% \(historical ? "last reported" : "remaining"). \(CodexUsageViewerFormatting.reset(window, now: now))")
        .accessibilityIdentifier("codexusageviewer.limit.\(id)")
    }

    private func historicalWarning(now: Date) -> String? {
        if account.issue != nil || account.isStale(at: now) {
            return "This is the last reported usage. Refresh the account for a current view."
        }
        let elapsed = account.buckets.flatMap { [$0.primary, $0.secondary].compactMap { $0 } }
            .contains { $0.hasElapsed(at: now) }
        return elapsed ? "A reset time has passed. Its usage stays historical until the next successful refresh." : nil
    }
}
