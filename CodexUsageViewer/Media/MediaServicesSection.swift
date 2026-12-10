import SwiftUI

struct MediaServicesSection: View {
    @ObservedObject var store: MediaServiceStore
    let isDemo: Bool
    @State private var disconnecting: MediaServiceProvider?

    private var accounts: [MediaServiceAccount] { store.displayedAccounts(isDemo: isDemo) }
    private var connectedCount: Int { accounts.filter(\.isConnected).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Creative Services")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("App only")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.05), in: Capsule())
                Text("\(connectedCount)/\(accounts.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                Spacer()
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

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 12)], spacing: 12) {
                ForEach(accounts) { account in
                    MediaServiceCard(
                        account: account,
                        isDemo: isDemo,
                        isRefreshing: store.refreshingProviders.contains(account.provider),
                        openSignIn: { store.activeSignIn = account.provider },
                        refresh: { Task { await store.refresh(account.provider) } },
                        disconnect: { disconnecting = account.provider }
                    )
                }
            }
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
            Text("This clears the app’s private web session for this service. You can sign in again anytime.")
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
            VStack(alignment: .leading, spacing: 10) {
                header
                if account.isConnected {
                    connectedBody(now: timeline.date)
                } else {
                    disconnectedBody
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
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
        HStack(spacing: 8) {
            Image(systemName: account.provider.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            Text(account.provider.displayName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            if account.isConnected, let plan = account.plan {
                Text(plan)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.10), in: Capsule())
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isRefreshing {
                ProgressView().controlSize(.mini)
            } else if !isDemo {
                Menu {
                    if account.isConnected {
                        Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    }
                    Button(account.isConnected ? "Open web session" : "Sign in", systemImage: "globe", action: openSignIn)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(account.formattedRemaining ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(account.formattedRemaining == nil ? Color.secondary : accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let total = account.formattedTotal {
                    Text("/ \(total)")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                } else if account.creditsUnit == nil, account.formattedRemaining != nil {
                    Text("credits")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if let fraction = account.remainingFraction {
                CodexUsageViewerQuotaTrack(remaining: Int((fraction * 100).rounded()), accent: accent, height: 4)
            }

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                if account.issue != nil || account.isStale(at: now) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                } else {
                    Circle().fill(accent.opacity(0.8)).frame(width: 4, height: 4)
                }
                Text(footerText(now: now))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if let renewsAt = account.renewsAt {
                    Text("Renews \(renewsAt.formatted(.dateTime.month(.abbreviated).day()))")
                        .lineLimit(1)
                }
            }
            .font(.system(size: 9))
            .foregroundStyle(.tertiary)
            .help([account.accountLabel, account.issue, CodexUsageViewerFormatting.updated(account.updatedAt, now: now)]
                .compactMap { $0 }.joined(separator: " · "))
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

    private func footerText(now: Date) -> String {
        if isDemo { return account.accountLabel ?? "Sample data" }
        if let issue = account.issue { return issue }
        if let label = account.accountLabel { return label }
        return CodexUsageViewerFormatting.updated(account.updatedAt, now: now)
    }
}
