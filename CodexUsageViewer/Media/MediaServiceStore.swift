import Combine
import Foundation
import WebKit
import WidgetKit

/// App-owned store for consumer creative services. The Overview widget receives a
/// sanitized copy; browser sessions never leave the app.
@MainActor
final class MediaServiceStore: ObservableObject {
    @Published private(set) var accounts: [MediaServiceAccount]
    @Published private var queue = MediaRefreshQueue()
    @Published var activeSignIn: MediaSignInRequest?

    private let fileURL: URL
    private var savedSignIns = Set<MediaServiceProvider>()
    private var workers: [MediaServiceProvider: Task<Void, Never>] = [:]

    var refreshingProviders: Set<MediaServiceProvider> { queue.providers }
    var isRefreshing: Bool { !refreshingProviders.isEmpty }
    var connectedCount: Int { accounts.filter(\.isConnected).count }

    init(fileURL: URL = MediaServiceStorage.defaultFileURL) {
        self.fileURL = fileURL
        self.accounts = MediaServiceStorage.load(from: fileURL)
        publishToWidget()
    }

    func displayedAccounts(isDemo: Bool) -> [MediaServiceAccount] {
        isDemo ? MediaServiceAccount.preview : accounts
    }

    func refreshAll(onlyIfNeeded: Bool = false) async {
        await schedule(accounts, onlyIfNeeded: onlyIfNeeded)
    }

    func refresh(_ provider: MediaServiceProvider) async {
        await schedule(accounts.filter { $0.provider == provider })
    }

    private func schedule(_ targets: [MediaServiceAccount], onlyIfNeeded: Bool = false) async {
        guard !Task.isCancelled else { return }
        queue.enqueue(targets.filter { activeSignIn?.providers.contains($0.provider) != true },
                      onlyIfNeeded: onlyIfNeeded)
        startReadyPages()
        while let worker = workers.values.first { await worker.value }
    }

    private func startReadyPages() {
        while let account = queue.next() {
            // Store-owned tasks let a single batch finish when the scene loses focus.
            // The scene still owns the timer, so no additional batches run while inactive.
            workers[account.provider] = Task {
                await fetch(account)
                queue.finish(account.provider)
                workers[account.provider] = nil
                startReadyPages()
            }
        }
    }

    private func fetch(_ account: MediaServiceAccount) async {
        let provider = account.provider
        guard activeSignIn?.providers.contains(provider) != true,
              let index = accounts.firstIndex(of: account) else { return }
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
        let targets = accounts.filter { saved.contains($0.provider) }
        // An older page uses the previous sign-in. Let it drain before requesting
        // these accounts so deduplication cannot swallow the wallet check.
        while !saved.isDisjoint(with: refreshingProviders), let worker = workers.values.first {
            await worker.value
        }
        await schedule(targets)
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
        publishToWidget()
    }

    private func publishToWidget() {
        guard (try? SharedSnapshotStore.saveCreative(accounts)) == true else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: CodexUsageViewerConstants.overviewWidgetKind)
    }
}
