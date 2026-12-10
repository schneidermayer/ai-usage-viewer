import AppKit
import SwiftUI
import ServiceManagement

struct CodexUsageViewerSettingsView: View {
    @ObservedObject var store: CodexUsageViewerStore
    @EnvironmentObject private var updateChecker: GitHubUpdateChecker
    @Environment(\.dismiss) private var dismiss
    @State private var paths: [AccountProvider: String] = [:]

    private let providers: [AccountProvider] = [.claude, .codex, .gemini]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 11) {
                CodexUsageViewerMark(size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Settings")
                        .font(.system(size: 20, weight: .semibold))
                        .tracking(-0.5)
                    Text("AI Usage Viewer · Version \(CodexUsageViewerVersion.display)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                Text("Command-line apps used for private widget account connections.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    if index > 0 { Divider() }
                    connection(provider: provider)
                }
            }
            .padding(16)
            .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 12) {
                detail(symbol: "arrow.clockwise", title: "Background updates", text: "A helper checks connected widget accounts every three minutes, even after you quit the app.")
                VStack(alignment: .leading, spacing: 6) {
                    Text(store.backgroundStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("codexusageviewer.settings.backgroundStatus")
                    HStack {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                            .accessibilityIdentifier("codexusageviewer.settings.loginItems")
                        if !store.backgroundNeedsApproval && !store.backgroundConnected {
                            Button("Retry") { Task { await store.retryBackgroundService() } }
                                .accessibilityIdentifier("codexusageviewer.settings.retryBackground")
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
                .padding(.leading, 32)
                detail(symbol: "lock.shield", title: "Private connections", text: "Credentials and web sessions stay on this Mac. Widgets receive only usage snapshots.")
            }

            AppUpdateStatusView(checker: updateChecker)

            HStack {
                Text("Version \(CodexUsageViewerVersion.display)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Done") {
                    for provider in providers {
                        let draft = paths[provider] ?? ""
                        if draft != store.executablePath(for: provider) {
                            store.setExecutablePath(draft, for: provider)
                        }
                    }
                    dismiss()
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("codexusageviewer.settings.done")
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear {
            for provider in providers {
                paths[provider] = store.executablePath(for: provider)
            }
        }
        .onExitCommand { dismiss() }
    }

    private func detail(symbol: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func connection(provider: AccountProvider) -> some View {
        let binding = Binding(
            get: { paths[provider] ?? "" },
            set: { paths[provider] = $0 }
        )
        let available = store.isAvailable(provider)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 7) {
                    CodexUsageViewerProviderMark(provider: provider)
                        .fill(.primary)
                        .frame(width: 13, height: 13)
                        .accessibilityHidden(true)
                    Text("\(provider.displayName) connection").font(.system(size: 13, weight: .semibold))
                }
                Spacer()
                Label(available ? "Ready" : "Setup needed", systemImage: available ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(available ? CodexUsageViewerPalette.mint : .orange)
            }
            HStack {
                TextField(provider == .gemini ? "Automatic detection (agy)" : "Automatic detection", text: binding)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(provider.displayName) executable path")
                    .accessibilityIdentifier(executableIdentifier(for: provider))
                    .onSubmit { store.setExecutablePath(binding.wrappedValue, for: provider) }
                Button("Choose…") { chooseExecutable(provider: provider) }
            }
            HStack {
                Button("Use automatic detection") {
                    paths[provider] = ""
                    store.setExecutablePath("", for: provider)
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
                Spacer()
                if binding.wrappedValue != store.executablePath(for: provider) {
                    Button("Apply") { store.setExecutablePath(binding.wrappedValue, for: provider) }
                        .buttonStyle(.glass)
                }
            }
        }
    }

    private func executableIdentifier(for provider: AccountProvider) -> String {
        switch provider {
        case .codex: return "codexusageviewer.settings.executable"
        case .claude: return "codexusageviewer.settings.claudeExecutable"
        case .gemini: return "codexusageviewer.settings.geminiExecutable"
        }
    }

    private func chooseExecutable(provider: AccountProvider) {
        let panel = NSOpenPanel()
        panel.title = "Choose the \(provider.displayName) executable"
        panel.message = "Select the \(provider.displayName) command-line executable installed on this Mac."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            paths[provider] = url.path
            store.setExecutablePath(url.path, for: provider)
        }
    }
}
