import Combine
import Foundation
import WebKit

/// App-only store for consumer web creative services (Higgsfield, Runway, Suno, Mureka).
/// Never shared with widgets or the background LaunchAgent helper.
@MainActor
final class MediaServiceStore: ObservableObject {
    @Published private(set) var accounts: [MediaServiceAccount]
    @Published private(set) var refreshingProviders: Set<MediaServiceProvider> = []
    @Published var activeSignIn: MediaServiceProvider?

    private let fileURL: URL

    var isRefreshing: Bool { !refreshingProviders.isEmpty }
    var connectedCount: Int { accounts.filter(\.isConnected).count }

    init(fileURL: URL = MediaServiceStorage.defaultFileURL) {
        self.fileURL = fileURL
        self.accounts = MediaServiceStorage.load(from: fileURL)
    }

    func displayedAccounts(isDemo: Bool) -> [MediaServiceAccount] {
        isDemo ? MediaServiceAccount.preview : accounts
    }

    func refreshAll() async {
        let targets = accounts.filter { $0.state != .disconnected }.map(\.provider)
        guard !targets.isEmpty else { return }
        for provider in targets {
            await refresh(provider)
        }
    }

    func refresh(_ provider: MediaServiceProvider) async {
        guard !refreshingProviders.contains(provider),
              let index = accounts.firstIndex(where: { $0.provider == provider }) else { return }
        refreshingProviders.insert(provider)
        defer { refreshingProviders.remove(provider) }

        let refresher = MediaServiceBackgroundRefresher(provider: provider)
        let obs = await refresher.fetch()
        apply(obs, at: index, fromInteractiveSignIn: false)
    }

    func completeSignIn(for provider: MediaServiceProvider, observation: MediaServiceObservation) {
        guard let index = accounts.firstIndex(where: { $0.provider == provider }) else { return }
        apply(observation, at: index, fromInteractiveSignIn: true)
    }

    func disconnect(_ provider: MediaServiceProvider) async {
        guard let index = accounts.firstIndex(where: { $0.provider == provider }) else { return }
        try? await WKWebsiteDataStore.remove(forIdentifier: provider.dataStoreID)
        accounts[index] = MediaServiceAccount(provider: provider)
        persist()
    }

    private func apply(_ obs: MediaServiceObservation, at index: Int, fromInteractiveSignIn: Bool) {
        if obs.hasUsageData {
            accounts[index].state = .connected
            if let label = obs.accountLabel { accounts[index].accountLabel = label }
            if let plan = obs.plan { accounts[index].plan = plan }
            if let remaining = obs.creditsRemaining { accounts[index].creditsRemaining = remaining }
            if let total = obs.creditsTotal { accounts[index].creditsTotal = total }
            if let unit = obs.creditsUnit { accounts[index].creditsUnit = unit }
            if let renewsAt = obs.renewsAt { accounts[index].renewsAt = renewsAt }
            accounts[index].updatedAt = .now
            accounts[index].issue = nil
        } else if obs.signedOut {
            accounts[index].state = .needsSignIn
            accounts[index].issue = "Sign in again to refresh credits."
        } else if fromInteractiveSignIn {
            // User finished sign-in in the sheet, even if the page didn't emit a credits payload yet.
            accounts[index].state = .connected
            if let label = obs.accountLabel { accounts[index].accountLabel = label }
            accounts[index].updatedAt = .now
            accounts[index].issue = "Signed in — refresh or open to sync credits."
        } else {
            accounts[index].issue = "Could not detect credits. Open to sign in or refresh."
        }
        persist()
    }

    private func persist() {
        try? MediaServiceStorage.save(accounts, to: fileURL)
    }
}
