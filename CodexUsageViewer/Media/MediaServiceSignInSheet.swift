import AppKit
import SwiftUI
import WebKit

struct MediaSignInRequest: Identifiable {
    let id = UUID()
    let providers: [MediaServiceProvider]
}

struct MediaServiceSignInSheet: View {
    let request: MediaSignInRequest
    @ObservedObject var store: MediaServiceStore
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0

    var body: some View {
        let provider = request.providers[step]
        let account = store.accounts.first { $0.provider == provider } ?? MediaServiceAccount(provider: provider)
        MediaServiceSignInPage(account: account, step: step, count: request.providers.count) { observation in
            if let observation { store.completeSignIn(for: provider, observation: observation) }
            if step + 1 < request.providers.count { step += 1 } else { dismiss() }
        }
        // Each page gets a fresh capture, while WebKit keeps the same sign-in profile.
        .id(provider)
        .frame(width: 940, height: 660)
    }
}

private struct MediaServiceSignInPage: View {
    let account: MediaServiceAccount
    let step: Int
    let count: Int
    let advance: (MediaServiceObservation?) -> Void
    @StateObject private var controller: MediaServiceWebController
    @Environment(\.dismiss) private var dismiss

    init(account: MediaServiceAccount, step: Int, count: Int, advance: @escaping (MediaServiceObservation?) -> Void) {
        self.account = account
        self.step = step
        self.count = count
        self.advance = advance
        _controller = StateObject(wrappedValue: MediaServiceWebController(account: account))
    }

    var body: some View {
        let observation = controller.observation
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: account.provider.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(account.isConnected ? account.provider.displayName : "Sign in to \(account.provider.displayName)")
                            .font(.headline)
                        if count > 1 { Text("\(step + 1) of \(count)").foregroundStyle(.secondary) }
                    }
                    HStack(spacing: 5) {
                        if observation.hasUsageData {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(CodexUsageViewerPalette.mint)
                            Text(summary(observation)).lineLimit(1)
                        } else if observation.signedOut {
                            Label("Sign in again here, then open Billing.", systemImage: "person.crop.circle.badge.exclamationmark")
                        } else if let issue = controller.loadIssue {
                            Label(issue, systemImage: "exclamationmark.triangle")
                        } else {
                            if controller.isLoading { ProgressView().controlSize(.mini) }
                            Text("After signing in, open Billing if credits don’t appear.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Reload", systemImage: "arrow.clockwise") { controller.reload() }
                    .labelStyle(.iconOnly)
                    .help("Reload page")
                Button("Billing") { controller.openBilling() }
                    .help("Load the account and billing page in this session")
                Button("Open in browser", systemImage: "safari") {
                    NSWorkspace.shared.open(account.provider.dashboardURL)
                }
                .labelStyle(.iconOnly)
                .help("Open billing in your default browser. Its sign-in stays separate.")
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if step + 1 < count {
                    Button("Skip") { advance(nil) }
                }
                Button(step + 1 < count ? "Save & Next" : "Done") { advance(observation) }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!observation.hasUsageData)
            }
            .buttonStyle(.glass)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if !account.isConnected {
                Label("Creative services share this app’s browser session. Each service may still ask you to approve access.",
                      systemImage: "person.crop.circle.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
            Divider()
            WebViewRepresentable(webView: controller.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDisappear { controller.tearDown() }
    }

    private func summary(_ observation: MediaServiceObservation) -> String {
        let balance = observation.creditsRemaining.map {
            "\(MediaServiceAccount.formatNumber($0)) \(observation.creditsUnit ?? "credits")"
        }
        return [observation.plan, balance ?? "Balance unavailable", observation.accountLabel].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct WebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
