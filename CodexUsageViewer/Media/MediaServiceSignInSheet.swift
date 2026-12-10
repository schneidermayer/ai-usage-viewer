import AppKit
import SwiftUI
import WebKit

struct MediaServiceSignInSheet: View {
    let provider: MediaServiceProvider
    @ObservedObject var store: MediaServiceStore
    @StateObject private var controller: MediaServiceWebController
    @Environment(\.dismiss) private var dismiss

    init(provider: MediaServiceProvider, store: MediaServiceStore) {
        self.provider = provider
        self.store = store
        _controller = StateObject(wrappedValue: MediaServiceWebController(provider: provider))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            WebViewRepresentable(webView: controller.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 940, height: 660)
        .onDisappear { controller.tearDown() }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Image(systemName: provider.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("Sign in to \(provider.displayName)")
                    .font(.system(size: 13, weight: .semibold))
                statusLabel
            }

            Spacer(minLength: 8)

            Button { controller.reload() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.glass)
            .help("Reload page")

            Button {
                NSWorkspace.shared.open(controller.currentURL ?? provider.signInURL)
            } label: {
                Image(systemName: "safari")
            }
            .buttonStyle(.glass)
            .help("Open in default browser")

            Button("Cancel") { dismiss() }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)

            Button("Done") {
                store.completeSignIn(for: provider, observation: controller.observation)
                dismiss()
            }
            .buttonStyle(.glassProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var statusLabel: some View {
        let obs = controller.observation
        if obs.hasUsageData {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(CodexUsageViewerPalette.mint)
                Text(detectedSummary(obs))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11, weight: .medium))
        } else {
            HStack(spacing: 5) {
                if controller.isLoading {
                    ProgressView().controlSize(.mini)
                }
                Text("Sign in below — credits are detected automatically.")
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11))
        }
    }

    private func detectedSummary(_ obs: MediaServiceObservation) -> String {
        var parts: [String] = []
        if let plan = obs.plan { parts.append(plan) }
        if let remaining = obs.creditsRemaining {
            let formatted = Int(remaining.rounded(.down)).formatted()
            parts.append("\(formatted) credits")
        }
        if let label = obs.accountLabel { parts.append(label) }
        return "Detected: " + parts.joined(separator: " · ")
    }
}

private struct WebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
