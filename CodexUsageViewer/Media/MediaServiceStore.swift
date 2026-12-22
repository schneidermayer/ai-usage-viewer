import Combine
import Foundation
import WebKit

/// App-only store for consumer creative services. Never shared with widgets or the LaunchAgent.
@MainActor
final class MediaServiceStore: ObservableObject {
    @Published private(set) var accounts: [MediaServiceAccount]
    @Published private(set) var refreshingProviders: Set<MediaServiceProvider> = []
    @Published var activeSignIn: MediaSignInRequest?

    private let fileURL: URL
    private var savedSignIns = Set<MediaServiceProvider>()

    var isRefreshing: Bool { !refreshingProviders.isEmpty }
    var connectedCount: Int { accounts.filter(\.isConnected).count }

    init(fileURL: URL = MediaServiceStorage.defaultFileURL) {
        self.fileURL = fileURL
        self.accounts = MediaServiceStorage.load(from: fileURL)
    }

    func displayedAccounts(isDemo: Bool) -> [MediaServiceAccount] {
        isDemo ? MediaServiceAccount.preview : accounts
    }

    func refreshAll(onlyIfNeeded: Bool = false) async {
        let targets = accounts.filter { account in
            guard account.isConnected else { return false }
            return !onlyIfNeeded || account.isStale()
                || (account.updatedAt?.timeIntervalSinceNow ?? 0) <= -300
        }
        for account in targets {
            guard !Task.isCancelled else { return }
            await refresh(account.provider)
        }
    }

    func refresh(_ provider: MediaServiceProvider) async {
        guard activeSignIn?.providers.contains(provider) != true, !refreshingProviders.contains(provider),
              let index = accounts.firstIndex(where: { $0.provider == provider && $0.isConnected }) else { return }
        refreshingProviders.insert(provider)
        defer { refreshingProviders.remove(provider) }

        let account = accounts[index]
        let refresher = MediaServiceBackgroundRefresher(account: account)
        let observation = await refresher.fetch()
        guard accounts[index] == account, activeSignIn?.providers.contains(provider) != true else { return }
        accounts[index].apply(observation)
        persist()
    }

    func completeSignIn(for provider: MediaServiceProvider, observation: MediaServiceObservation) {
        guard observation.hasUsageData,
              let index = accounts.firstIndex(where: { $0.provider == provider }) else { return }
        accounts[index].apply(observation, interactive: true)
        savedSignIns.insert(provider)
        persist()
    }

    func refreshAfterSignIn() async {
        // The sign-in page can report a plan before it loads the wallet.
        let saved = savedSignIns
        savedSignIns.removeAll()
        for provider in saved { await refresh(provider) }
    }

    func disconnect(_ provider: MediaServiceProvider) async {
        guard let index = accounts.firstIndex(where: { $0.provider == provider }) else { return }
        accounts[index] = MediaServiceAccount(provider: provider)
        persist()
        await clearSharedRecords { provider.matchesHost($0) }
        if provider.dataStoreID != MediaServiceProvider.sharedDataStoreID {
            try? await WKWebsiteDataStore.remove(forIdentifier: provider.dataStoreID)
        }
    }

    func forgetSharedSignIn() async {
        await clearSharedRecords { domain in
            !MediaServiceProvider.allCases.contains(where: { $0.matchesHost(domain) })
        }
    }

    private func clearSharedRecords(matching shouldRemove: (String) -> Bool) async {
        let store = MediaServiceWebConfig.sharedProfile
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let selected = records.filter { shouldRemove($0.displayName) }
        if !selected.isEmpty { await store.removeData(ofTypes: types, for: selected) }
    }

    private func persist() {
        try? MediaServiceStorage.save(accounts, to: fileURL)
    }
}
