import Foundation
import XCTest
@testable import CodexUsageViewerCore

@MainActor
private final class Deferred<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func succeed(_ value: Value) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: value)
    }
}

private enum StoreFixtureError: Error { case offline }

@MainActor
private final class StoreConnectionFixture: CodexAccountConnection {
    var identity: CodexIdentity? = CodexIdentity(email: "current@fixture.test", planType: "pro", type: "chatgpt")
    var accountHandler: (() async throws -> CodexIdentity?)?
    var limitsHandler: (() async throws -> RateLimitsResponse)?
    var beginHandler: (() async throws -> CodexLogin)?
    var waitHandler: (() async throws -> Void)?
    var submitHandler: (() async throws -> Void)?
    var submittedCodes: [(String, String)] = []
    var accountCalls = 0
    var limitsCalls = 0
    var beginCalls = 0
    var disconnectCalls = 0
    var canceledLogins: [String] = []
    var events: [String] = []

    static var limits: RateLimitsResponse {
        RateLimitsResponse(rateLimits: UsageBucket(limitId: "codex", primary: QuotaWindow(usedPercent: 33, windowDurationMins: 300, resetsAt: 1_900_000_000)))
    }

    func account() async throws -> CodexIdentity? {
        accountCalls += 1
        if let accountHandler { return try await accountHandler() }
        return identity
    }
    func readLimits() async throws -> RateLimitsResponse {
        limitsCalls += 1
        let result = try await limitsHandler?() ?? Self.limits
        events.append("limits returned")
        return result
    }
    func beginLogin() async throws -> CodexLogin {
        beginCalls += 1
        return try await beginHandler?() ?? CodexLogin(loginId: "fixture-login", authURL: URL(string: "https://auth.openai.com/fixture")!)
    }
    func waitForLogin(loginID: String) async throws { try await waitHandler?() }
    func submitLoginCode(code: String, loginID: String) async throws {
        try await submitHandler?()
        submittedCodes.append((code, loginID))
    }
    func cancelLogin(loginID: String) async { canceledLogins.append(loginID) }
    func disconnect() async throws { disconnectCalls += 1; events.append("disconnected") }
    func stop() {}
}

@MainActor
final class CodexStoreTests: XCTestCase {
    @MainActor private final class Harness {
        let worker = StoreConnectionFixture()
        let claudeWorker = StoreConnectionFixture()
        let preferences: UserDefaults
        let suite = "CodexUsageViewerStoreTests.\(UUID().uuidString)"
        var now = Date(timeIntervalSince1970: 1_850_000_000)
        var localIdentity: CodexIdentity?
        var localReadHandler: (() async throws -> CodexIdentity?)?
        var localReadCalls = 0
        var localClaudeIdentity: CodexIdentity?
        var localClaudeReadHandler: (() async throws -> CodexIdentity?)?
        var localClaudeReadCalls = 0
        var workers: [String: StoreConnectionFixture] = [:]
        var saved: [UsageSnapshot] = []
        var widgetReloads = 0
        var cached: UsageSnapshot
        var removedCredentials: [(String, AccountProvider)] = []
        var removeHandler: (() async throws -> Void)?
        var delays: [TimeInterval] = []
        var nextPoll: Deferred<Void>?
        var store: CodexUsageViewerStore!

        init(connected: Bool = true, arguments: [String] = [], profiles: [ChromeProfile] = [],
             savedProfile: String? = nil, startsPolling: Bool = false) {
            preferences = UserDefaults(suiteName: suite)!
            if let savedProfile { preferences.set(["account-1": savedProfile], forKey: "chromeProfiles") }
            var accounts = AccountSnapshot.emptyAccounts
            if connected {
                accounts[0] = AccountSnapshot(id: "account-1", name: "My personal account", email: "old@fixture.test", plan: "plus",
                                              state: .connected, buckets: [StoreConnectionFixture.limits.rateLimits],
                                              updatedAt: now.addingTimeInterval(-1_000), resetCredits: RateLimitResetCredits(availableCount: 3))
            }
            cached = UsageSnapshot(accounts: accounts, savedAt: now.addingTimeInterval(-1_000))
            let dependencies = CodexUsageViewerStoreDependencies(
                loadSnapshot: { [unowned self] in cached },
                saveSnapshot: { [unowned self] in saved.append($0) },
                reloadWidgets: { [unowned self] in widgetReloads += 1 },
                locateExecutable: { _ in URL(fileURLWithPath: "/fixture/codex") },
                makeConnection: { [unowned self] id, _ in workers[id] ?? worker },
                credentialExists: { _ in false }, discoverChromeProfiles: { profiles }, now: { [unowned self] in now },
                readLocalIdentity: { [unowned self] _ in
                    localReadCalls += 1
                    if let localReadHandler { return try await localReadHandler() }
                    return localIdentity
                }, locateClaudeExecutable: { _ in URL(fileURLWithPath: "/fixture/claude") },
                makeClaudeConnection: { [unowned self] _, _ in claudeWorker }, claudeCredentialExists: { _ in false },
                readLocalClaudeIdentity: { [unowned self] _ in
                    localClaudeReadCalls += 1
                    if let localClaudeReadHandler { return try await localClaudeReadHandler() }
                    return localClaudeIdentity
                },
                removeCredentials: { [unowned self] id, provider in
                    try await removeHandler?()
                    removedCredentials.append((id, provider))
                },
                waitForPoll: { [weak self] delay in
                    self?.delays.append(delay)
                    if let gate = self?.nextPoll {
                        self?.nextPoll = nil
                        try await gate.wait()
                    } else {
                        try await Task.sleep(for: .seconds(delay))
                    }
                })
            store = CodexUsageViewerStore(dependencies: dependencies, preferences: preferences,
                                          startsPolling: startsPolling, arguments: arguments)
        }

        func finish() {
            store.shutdown()
            preferences.removePersistentDomain(forName: suite)
        }
    }

    private func eventually(_ condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Expected lifecycle event did not occur", file: file, line: line)
    }

    func testChangedIdentityNeverKeepsPreviousAccountsQuotaOnFetchFailure() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.worker.limitsHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        let account = harness.store.accounts[0]
        XCTAssertEqual(account.email, "current@fixture.test")
        XCTAssertEqual(account.plan, "pro")
        XCTAssertTrue(account.buckets.isEmpty)
        XCTAssertNil(account.resetCredits)
        XCTAssertNil(account.updatedAt)
        XCTAssertNotNil(account.issue)
        XCTAssertEqual(harness.saved.last?.accounts[0], account)
    }

    func testSlowSlotDoesNotBlockOtherAccountsAndRepeatedRequestsShareOneRefresh() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<RateLimitsResponse>()
        harness.worker.limitsHandler = { try await gate.wait() }
        let second = StoreConnectionFixture()
        harness.workers["account-2"] = second
        harness.store.accounts[1].state = .connected
        harness.store.accounts[2] = AccountSnapshot(id: "account-3", name: "Claude", state: .connected, provider: .claude)
        harness.claudeWorker.identity = CodexIdentity(email: "third@fixture.test", planType: "pro", type: "claude")
        harness.store.requestRefresh()
        XCTAssertTrue(harness.store.backgroundState.isRefreshing)
        await eventually {
            harness.worker.limitsCalls == 1 && harness.store.accounts[1].updatedAt == harness.now
                && harness.store.accounts[2].updatedAt == harness.now
        }
        XCTAssertEqual(harness.store.busyAccountIDs, ["account-1"])
        harness.store.requestRefresh()
        harness.store.requestRefresh()
        gate.succeed(StoreConnectionFixture.limits)
        await eventually { !harness.store.isRefreshing }
        XCTAssertEqual([harness.worker.limitsCalls, second.limitsCalls, harness.claudeWorker.limitsCalls], [1, 1, 1])
        XCTAssertEqual(harness.widgetReloads, 1)
        XCTAssertEqual(harness.saved.last?.accounts, harness.store.accounts)
    }

    func testChangedExecutableQueuesOnlyOneFollowUpAndDiscardsOldResult() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<RateLimitsResponse>()
        harness.worker.limitsHandler = { try await gate.wait() }
        harness.store.requestRefresh()
        await eventually { harness.worker.limitsCalls == 1 }
        let replacement = StoreConnectionFixture()
        harness.workers["account-1"] = replacement
        harness.store.codexPath = "/new/codex"
        harness.store.requestRefresh(afterCurrent: true)
        harness.store.requestRefresh(afterCurrent: true)
        var obsolete = StoreConnectionFixture.limits
        obsolete.rateLimits.primary?.usedPercent = 99
        gate.succeed(obsolete)
        await eventually { !harness.store.isRefreshing }
        XCTAssertEqual(replacement.limitsCalls, 1)
        XCTAssertFalse(harness.saved.contains { $0.accounts[0].primaryBucket?.primary?.usedPercent == 99 })
    }

    func testOnlyTransientFailuresRetryOnceAndHealthySlotsKeepTheirSchedule() async {
        let harness = Harness(startsPolling: true)
        defer { harness.finish() }
        let gate = Deferred<Void>()
        harness.nextPoll = gate
        harness.worker.limitsHandler = { throw CodexConnectionError.requestFailed(-32603) }
        harness.store.accounts[1] = AccountSnapshot(id: "account-2", name: "Claude", state: .connected, provider: .claude)
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "pro", type: "claude")
        harness.claudeWorker.limitsHandler = { throw ClaudeConnectionError.timedOut }
        let healthy = StoreConnectionFixture()
        harness.workers["account-3"] = healthy
        harness.store.accounts[2].state = .connected
        await eventually { harness.delays == [30] }
        XCTAssertNotNil(harness.saved.last?.accounts[0].issue)
        harness.now.addTimeInterval(30)
        harness.claudeWorker.limitsHandler = nil
        gate.succeed(())
        await eventually { harness.delays.count == 2 }
        XCTAssertEqual(harness.delays, [30, 150])
        XCTAssertEqual([harness.worker.limitsCalls, harness.claudeWorker.limitsCalls, healthy.limitsCalls], [2, 2, 1])
        XCTAssertEqual(harness.localReadCalls, 1)
        XCTAssertEqual(harness.localClaudeReadCalls, 1)
        XCTAssertNotNil(harness.store.accounts[0].issue)
        XCTAssertNil(harness.store.accounts[1].issue)
        XCTAssertEqual(harness.store.accounts[1].updatedAt, harness.now)
    }

    func testFailedClaudeRenewalKeepsTheAccountAndRetries() async {
        let harness = Harness(startsPolling: true)
        defer { harness.finish() }
        let gate = Deferred<Void>()
        harness.nextPoll = gate
        harness.store.accounts[1] = AccountSnapshot(id: "account-2", name: "Claude", state: .connected, provider: .claude)
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "pro", type: "claude")
        await eventually { harness.delays.count == 1 }
        let usage = harness.store.accounts[1].buckets
        XCTAssertFalse(usage.isEmpty)
        harness.claudeWorker.accountHandler = { throw ClaudeConnectionError.renewalFailed }
        harness.now.addTimeInterval(180)
        gate.succeed(())
        await eventually { harness.delays.count == 2 }
        XCTAssertEqual(harness.delays, [180, 30])
        XCTAssertEqual(harness.store.accounts[1].state, .connected)
        XCTAssertEqual(harness.store.accounts[1].buckets, usage)
        XCTAssertNotNil(harness.store.accounts[1].issue)
    }

    func testSignInRequiredOrRateLimitedDoesNotTriggerEarlyRetry() async {
        let harness = Harness(startsPolling: true)
        defer { harness.finish() }
        harness.worker.identity = nil
        harness.store.accounts[1] = AccountSnapshot(id: "account-2", name: "Claude", state: .connected, provider: .claude)
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "pro", type: "claude")
        harness.claudeWorker.limitsHandler = { throw ClaudeConnectionError.http(429) }
        await eventually { !harness.delays.isEmpty }
        XCTAssertEqual(harness.delays, [180])
        XCTAssertEqual(harness.store.accounts[0].state, .needsSignIn)
        XCTAssertNotNil(harness.store.accounts[1].issue)
    }

    func testRetryAfterDisconnectDoesNotReopenWorkerOrReloadUnchangedWidget() async {
        let harness = Harness(startsPolling: true)
        defer { harness.finish() }
        let gate = Deferred<Void>()
        harness.nextPoll = gate
        harness.worker.limitsHandler = { throw CodexConnectionError.timedOut }
        await eventually { harness.delays == [30] }
        await harness.store.disconnect("account-1")
        let reloads = harness.widgetReloads
        harness.now.addTimeInterval(30)
        gate.succeed(())
        await eventually { harness.delays.count == 2 }
        XCTAssertEqual(harness.worker.accountCalls, 1)
        XCTAssertEqual(harness.widgetReloads, reloads)
        XCTAssertEqual(harness.saved.last?.accounts[0].state, .disconnected)
    }

    func testReconnectClearsPreviousIdentityBeforeAccountReadCanFail() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.worker.accountHandler = { throw StoreFixtureError.offline }
        await harness.store.connect("account-1")
        await eventually { harness.store.login?.isWaiting == false }
        let account = harness.store.accounts[0]
        XCTAssertEqual(account.name, "My personal account")
        XCTAssertNil(account.email)
        XCTAssertTrue(account.buckets.isEmpty)
        XCTAssertNil(account.resetCredits)
        XCTAssertNil(account.updatedAt)
        XCTAssertEqual(account.state, .needsSignIn)
        XCTAssertNotNil(harness.store.login?.error)
        XCTAssertEqual(harness.saved.last?.accounts[0], account)
    }

    func testSameIdentityNetworkFailurePreservesLastSuccessfulSnapshot() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.worker.identity = CodexIdentity(email: "old@fixture.test", planType: "plus", type: "chatgpt")
        harness.worker.limitsHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        XCTAssertEqual(harness.store.accounts[0].buckets, harness.cached.accounts[0].buckets)
        XCTAssertEqual(harness.store.accounts[0].resetCredits, harness.cached.accounts[0].resetCredits)
        XCTAssertEqual(harness.store.accounts[0].resetsValue(at: harness.now), .unknown)
        XCTAssertEqual(harness.store.accounts[0].updatedAt, harness.cached.accounts[0].updatedAt)
        XCTAssertNotNil(harness.store.accounts[0].issue)
    }

    func testMissingAuthenticationClearsQuotaWithoutInventingFreshUsage() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.worker.identity = nil
        await harness.store.refresh()
        XCTAssertEqual(harness.store.accounts[0].state, .needsSignIn)
        XCTAssertTrue(harness.store.accounts[0].buckets.isEmpty)
        XCTAssertNil(harness.store.accounts[0].resetCredits)
        XCTAssertNil(harness.store.accounts[0].updatedAt)
        XCTAssertEqual(harness.worker.limitsCalls, 0)
    }

    func testRefreshPublishesResetSummaryAndClearsItWhenLaterResponseOmitsIt() async {
        let harness = Harness()
        defer { harness.finish() }
        var response = StoreConnectionFixture.limits
        response.rateLimitResetCredits = RateLimitResetCredits(availableCount: 2, earliestExpiresAt: 1_900_000_000)
        response.rateLimits.credits = CreditBalance(hasCredits: true, unlimited: false, balance: "45.25")
        harness.worker.limitsHandler = { response }
        await harness.store.refresh()
        XCTAssertEqual(harness.store.accounts[0].resetsValue(at: harness.now), .amount("2"))
        XCTAssertEqual(harness.saved.last?.accounts[0].resetCredits, response.rateLimitResetCredits)
        XCTAssertEqual(harness.saved.last?.accounts[0].creditsValue(at: harness.now), .amount("45.25"))
        response.rateLimitResetCredits = nil
        response.rateLimits.credits = nil
        await harness.store.refresh()
        XCTAssertNil(harness.store.accounts[0].resetCredits)
        XCTAssertEqual(harness.store.accounts[0].resetsValue(at: harness.now), .unknown)
        XCTAssertEqual(harness.store.accounts[0].creditsValue(at: harness.now), .unknown)
    }

    func testDisconnectWaitsForRefreshAndCannotBeOverwrittenByItsResult() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<RateLimitsResponse>()
        harness.worker.limitsHandler = { try await gate.wait() }
        let refresh = Task { await harness.store.refresh() }
        await eventually { harness.worker.limitsCalls == 1 }
        let disconnect = Task { await harness.store.disconnect("account-1") }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(harness.worker.disconnectCalls, 0)
        gate.succeed(StoreConnectionFixture.limits)
        await refresh.value
        await disconnect.value
        XCTAssertEqual(harness.worker.events, ["limits returned", "disconnected"])
        XCTAssertEqual(harness.store.accounts[0].state, .disconnected)
        XCTAssertTrue(harness.store.accounts[0].buckets.isEmpty)
        XCTAssertNil(harness.store.accounts[0].email)
        XCTAssertEqual(harness.saved.last?.accounts[0].state, .disconnected)
    }

    func testCancelingQueuedDisconnectDoesNotClearRefreshBusyState() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<RateLimitsResponse>()
        harness.worker.limitsHandler = { try await gate.wait() }
        let refresh = Task { await harness.store.refresh() }
        await eventually { harness.worker.limitsCalls == 1 }
        let disconnect = Task { await harness.store.disconnect("account-1") }
        try? await Task.sleep(nanoseconds: 20_000_000)
        disconnect.cancel()
        await disconnect.value
        XCTAssertTrue(harness.store.busyAccountIDs.contains("account-1"))
        XCTAssertEqual(harness.worker.disconnectCalls, 0)
        gate.succeed(StoreConnectionFixture.limits)
        await refresh.value
        XCTAssertTrue(harness.store.busyAccountIDs.isEmpty)
        XCTAssertEqual(harness.store.accounts[0].state, .connected)
    }

    func testCancelDuringLoginStartCancelsReturnedIDAndReconcilesEmptyAccount() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        let gate = Deferred<CodexLogin>()
        harness.worker.beginHandler = { try await gate.wait() }
        harness.worker.identity = nil
        await harness.store.connect("account-1")
        await eventually { harness.worker.beginCalls == 1 }
        let cancel = Task { await harness.store.cancelLogin() }
        await eventually { harness.store.login == nil }
        harness.store.setDemo(true)
        XCTAssertFalse(harness.store.isDemo, "Cleanup must finish before entering demo")
        await harness.store.connect("account-2")
        XCTAssertNil(harness.store.login, "A second browser flow must wait for canceled start to finish")
        gate.succeed(CodexLogin(loginId: "late-login", authURL: URL(string: "https://auth.openai.com/fixture")!))
        await cancel.value
        XCTAssertEqual(harness.worker.canceledLogins, ["late-login"])
        XCTAssertEqual(harness.store.accounts[0].state, .disconnected)
        XCTAssertTrue(harness.store.accounts[0].buckets.isEmpty)
        XCTAssertNil(harness.store.accounts[0].issue)
    }

    func testCancelReconcilesSuccessfulBrowserCallback() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.worker.waitHandler = { try await Task.sleep(nanoseconds: 10_000_000_000) }
        await harness.store.connect("account-1")
        await eventually { harness.store.login?.authURL != nil }
        await harness.store.cancelLogin()
        XCTAssertEqual(harness.store.accounts[0].state, .connected)
        XCTAssertEqual(harness.store.accounts[0].email, "current@fixture.test")
        XCTAssertEqual(harness.store.accounts[0].updatedAt, harness.now)
        XCTAssertEqual(harness.worker.canceledLogins, ["fixture-login"])
        XCTAssertNil(harness.store.login)
    }

    func testDuplicateSheetDismissalDoesNotRunSecondCancellation() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        let gate = Deferred<CodexLogin>()
        harness.worker.beginHandler = { try await gate.wait() }
        harness.worker.identity = nil
        await harness.store.connect("account-1")
        await eventually { harness.worker.beginCalls == 1 }
        let firstCancel = Task { await harness.store.cancelLogin() }
        await eventually { harness.store.login == nil }
        var duplicateReturned = false
        let duplicate = Task { await harness.store.cancelLogin(); duplicateReturned = true }
        await eventually { duplicateReturned }
        gate.succeed(CodexLogin(loginId: "late-login", authURL: URL(string: "https://auth.openai.com/fixture")!))
        await firstCancel.value
        await duplicate.value
        XCTAssertEqual(harness.worker.canceledLogins, ["late-login"])
        XCTAssertEqual(harness.worker.accountCalls, 1)
    }

    func testDemoNeverPersistsFixturesAndRestoresCachedLiveAccounts() async {
        let harness = Harness(arguments: ["--demo"])
        defer { harness.finish() }
        XCTAssertTrue(harness.store.isDemo)
        await harness.store.refresh()
        await harness.store.connect("account-1")
        await harness.store.disconnect("account-1")
        XCTAssertTrue(harness.saved.isEmpty)
        XCTAssertEqual(harness.worker.accountCalls, 0)
        XCTAssertEqual(harness.widgetReloads, 0)
        harness.store.setDemo(false)
        XCTAssertEqual(harness.store.accounts, harness.cached.accounts)
        harness.worker.identity = CodexIdentity(email: "old@fixture.test", planType: "plus", type: "chatgpt")
        harness.worker.limitsHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        XCTAssertEqual(harness.saved.count, 1)
        XCTAssertEqual(harness.saved[0].accounts[0].email, "old@fixture.test")
        XCTAssertEqual(harness.saved[0].accounts[0].updatedAt, harness.cached.accounts[0].updatedAt)
        XCTAssertFalse(harness.saved[0].accounts.contains { $0.email?.hasSuffix("@example.com") == true })
    }

    func testDeletedChromeProfileSelectionIsClearedAndCannotLaunch() async {
        let profile = ChromeProfile(id: "Profile 1", name: "Existing profile")
        let harness = Harness(connected: false, profiles: [profile], savedProfile: "Profile 9")
        defer { harness.finish() }
        harness.worker.waitHandler = { try await Task.sleep(nanoseconds: 10_000_000_000) }
        await harness.store.connect("account-1")
        await eventually { harness.store.login?.authURL != nil }
        XCTAssertEqual(harness.store.selectedChromeProfileID, "")
        XCTAssertNil((harness.preferences.dictionary(forKey: "chromeProfiles") as? [String: String])?["account-1"])
        harness.store.openSignInInChrome() // No valid profile, so no browser launch.
        harness.store.selectedChromeProfileID = "Profile 1"
        XCTAssertEqual(harness.store.selectedChromeProfileID, "Profile 1")
        harness.store.selectedChromeProfileID = "Profile 9"
        XCTAssertEqual(harness.store.selectedChromeProfileID, "")
        await harness.store.cancelLogin()
    }

    func testNilLocalIdentityNeverBadgesAnAccount() async {
        let harness = Harness()
        defer { harness.finish() }
        await harness.store.refresh()
        XCTAssertNil(harness.store.localCodexEmail)
        XCTAssertFalse(harness.store.accounts.contains(where: harness.store.isLocalAccount))
        XCTAssertEqual(harness.store.localCodexStatus, "Local Codex isn’t signed in.")
    }

    func testLocalIdentityMatchesCaseInsensitivelyAndExpires() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.localIdentity = CodexIdentity(email: "CURRENT@FIXTURE.TEST", planType: "pro", type: "chatgpt")
        await harness.store.refresh()
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertEqual(harness.saved.last?.localCodexEmail, "CURRENT@FIXTURE.TEST")
        XCTAssertEqual(harness.saved.last?.localCodexCheckedAt, harness.now)
        harness.now = harness.now.addingTimeInterval(CodexUsageViewerConstants.staleInterval + 1)
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[0]))
    }

    func testSwitchingLocalAccountMovesBadgeToMatchingSlot() async {
        let harness = Harness()
        defer { harness.finish() }
        let second = StoreConnectionFixture()
        second.identity = CodexIdentity(email: "second@fixture.test", planType: "pro", type: "chatgpt")
        harness.workers["account-2"] = second
        harness.store.accounts[1] = AccountSnapshot(id: "account-2", name: "Second", email: "second@fixture.test", plan: "pro", state: .connected)
        harness.localIdentity = harness.worker.identity
        await harness.store.refresh()
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[1]))
        harness.localIdentity = second.identity
        await harness.store.refresh()
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[1]))
    }

    func testUnmatchedLocalAccountIsExplicitAndNoSlotIsBadged() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.localIdentity = CodexIdentity(email: "unmatched@fixture.test", planType: "pro", type: "chatgpt")
        await harness.store.refresh()
        XCTAssertFalse(harness.store.accounts.contains(where: harness.store.isLocalAccount))
        XCTAssertEqual(harness.store.localCodexStatus, "Local Codex uses an account that isn’t connected here.")
    }

    func testLocalDetectionRunsWithoutConnectedViewerAccounts() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.localIdentity = harness.worker.identity
        await harness.store.refresh()
        XCTAssertEqual(harness.localReadCalls, 1)
        XCTAssertEqual(harness.worker.accountCalls, 0)
        XCTAssertEqual(harness.store.localCodexEmail, "current@fixture.test")
        XCTAssertFalse(harness.store.accounts.contains(where: harness.store.isLocalAccount))
    }

    func testLocalReadFailureClearsPreviouslyConfirmedBadge() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.localIdentity = harness.worker.identity
        await harness.store.refresh()
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        harness.localReadHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        XCTAssertNil(harness.store.localCodexEmail)
        XCTAssertNil(harness.store.localCodexCheckedAt)
        XCTAssertFalse(harness.store.accounts.contains(where: harness.store.isLocalAccount))
        XCTAssertNotNil(harness.store.localCodexStatus)
    }

    func testConnectingRefreshesLocalIdentityWithoutWaitingForPoll() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.localIdentity = harness.worker.identity
        await harness.store.connect("account-1")
        await eventually { harness.localReadCalls == 1 && harness.store.login == nil }
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
    }

    func testChangingCLIPathDiscardsInFlightLocalIdentity() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        let gate = Deferred<CodexIdentity?>()
        harness.localReadHandler = { try await gate.wait() }
        let refresh = Task { await harness.store.refresh() }
        await eventually { harness.localReadCalls == 1 }
        harness.store.codexPath = "/different/codex"
        gate.succeed(harness.worker.identity)
        await refresh.value
        XCTAssertNil(harness.store.localCodexEmail)
        XCTAssertNil(harness.store.localCodexCheckedAt)
    }

    func testVerifiedIdentityFullNameIsPublishedAndClearedWhenItChanges() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.worker.identity = CodexIdentity(email: "current@fixture.test", planType: "pro", type: "chatgpt", fullName: "Alex Morgan")
        await harness.store.refresh()
        XCTAssertEqual(harness.store.accounts[0].fullName, "Alex Morgan")
        XCTAssertEqual(harness.store.accounts[0].displayName, "Alex Morgan")
        XCTAssertEqual(harness.saved.last?.accounts[0].fullName, "Alex Morgan")
        harness.worker.identity = CodexIdentity(email: "different@fixture.test", planType: "plus", type: "chatgpt")
        harness.worker.limitsHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        XCTAssertNil(harness.store.accounts[0].fullName)
        XCTAssertEqual(harness.store.accounts[0].displayName, "different@fixture.test")
    }

    func testLocalClaudeBadgePublishesSeparatelyFromCodexAndClearsOnFailure() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.store.accounts[1] = AccountSnapshot(id: "account-2", name: "Claude", email: "claude@fixture.test", state: .connected, provider: .claude)
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "pro", type: "claude")
        harness.localIdentity = harness.worker.identity
        harness.localClaudeIdentity = CodexIdentity(email: "CLAUDE@FIXTURE.TEST", planType: "pro", type: "claude")
        await harness.store.refresh()
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[1]))
        XCTAssertEqual(harness.saved.last?.localClaudeEmail, "CLAUDE@FIXTURE.TEST")
        XCTAssertEqual(harness.saved.last?.localClaudeCheckedAt, harness.now)
        XCTAssertEqual(harness.store.backgroundState.snapshot.localClaudeEmail, "CLAUDE@FIXTURE.TEST")
        XCTAssertEqual(harness.store.backgroundState.localClaudeStatus, "Local Claude is using claude@fixture.test.")
        harness.localClaudeIdentity = CodexIdentity(email: "different@fixture.test", planType: nil, type: "claude")
        await harness.store.refresh()
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[1]))
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertEqual(harness.store.localClaudeStatus, "Local Claude uses an account that isn’t connected here.")
        harness.localClaudeIdentity = nil
        await harness.store.refresh()
        XCTAssertNil(harness.store.localClaudeEmail)
        XCTAssertEqual(harness.store.localClaudeStatus, "Local Claude isn’t signed in.")
        harness.localClaudeIdentity = harness.claudeWorker.identity
        await harness.store.refresh()
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[1]))
        harness.localClaudeReadHandler = { throw StoreFixtureError.offline }
        await harness.store.refresh()
        XCTAssertNil(harness.store.localClaudeEmail)
        XCTAssertNil(harness.store.localClaudeCheckedAt)
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[1]))
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
    }

    func testChangingClaudeCLIPathDiscardsInFlightLocalIdentity() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.store.accounts[1].provider = .claude
        let gate = Deferred<CodexIdentity?>()
        harness.localClaudeReadHandler = { try await gate.wait() }
        let refresh = Task { await harness.store.refresh() }
        await eventually { harness.localClaudeReadCalls == 1 }
        harness.store.claudePath = "/different/claude"
        gate.succeed(CodexIdentity(email: "claude@fixture.test", planType: nil, type: "claude"))
        await refresh.value
        XCTAssertNil(harness.store.localClaudeEmail)
        XCTAssertNil(harness.store.localClaudeCheckedAt)
    }

    func testClaudeConnectRefreshesItsLocalBadgeAndExpiryHidesIt() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        await harness.store.setProvider(.claude, for: "account-1")
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "pro", type: "claude")
        harness.localClaudeIdentity = harness.claudeWorker.identity
        await harness.store.connect("account-1")
        await eventually { harness.localClaudeReadCalls == 1 && harness.store.login == nil }
        XCTAssertTrue(harness.store.isLocalAccount(harness.store.accounts[0]))
        XCTAssertEqual(harness.localReadCalls, 0)
        harness.now = harness.now.addingTimeInterval(CodexUsageViewerConstants.staleInterval + 1)
        XCTAssertFalse(harness.store.isLocalAccount(harness.store.accounts[0]))
    }

    func testAccountCreationRemovalAndProviderChoicePersistWithinBounds() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        await harness.store.removeAccount("account-3")
        await harness.store.removeAccount("account-2")
        await harness.store.removeAccount("account-1")
        XCTAssertEqual(harness.store.accounts.map(\.id), ["account-1"])
        await harness.store.setProvider(.claude, for: "account-1")
        await harness.store.addAccount(provider: .codex)
        await harness.store.addAccount(provider: .claude)
        await harness.store.addAccount(provider: .codex)
        XCTAssertEqual(harness.store.accounts.map(\.provider), [.claude, .codex, .claude])
        XCTAssertFalse(harness.store.canAddAccount)
        XCTAssertEqual(harness.saved.last?.accounts, harness.store.accounts)
        XCTAssertEqual(harness.worker.disconnectCalls, 0, "Removing empty slots needs no CLI")
        await harness.store.removeAccount("account-2")
        await harness.store.addAccount(provider: .claude)
        XCTAssertEqual(harness.store.accounts.map(\.id), ["account-1", "account-3", "account-2"])
    }

    func testClaudeLoginRefreshAndDisconnectUseOnlyClaudeWorker() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "Pro", type: "claude")
        harness.claudeWorker.limitsHandler = {
            RateLimitsResponse(rateLimits: UsageBucket(limitId: "claude", secondary: QuotaWindow(usedPercent: 25, windowDurationMins: 10_080, resetsAt: 1_900_000_000)))
        }
        await harness.store.setProvider(.claude, for: "account-1")
        await harness.store.connect("account-1")
        await eventually { harness.store.login == nil && harness.claudeWorker.limitsCalls == 1 }
        XCTAssertEqual(harness.store.accounts[0].provider, .claude)
        XCTAssertEqual(harness.store.accounts[0].subscriptionDisplayName, "Pro")
        XCTAssertEqual(harness.store.accounts[0].weeklyWindow?.remainingPercent, 75)
        XCTAssertEqual(harness.worker.beginCalls, 0)
        XCTAssertEqual(harness.worker.accountCalls, 0)
        await harness.store.setProvider(.codex, for: "account-1")
        XCTAssertEqual(harness.store.accounts[0].provider, .claude, "Connected accounts cannot change provider")
        await harness.store.disconnect("account-1")
        XCTAssertEqual(harness.claudeWorker.disconnectCalls, 1)
        XCTAssertEqual(harness.store.accounts[0].provider, .claude)
        XCTAssertEqual(harness.store.accounts[0].state, .disconnected)
    }

    func testAccountConfigurationCannotChangeDuringRefreshOrDemo() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<RateLimitsResponse>()
        harness.worker.limitsHandler = { try await gate.wait() }
        let refresh = Task { await harness.store.refresh() }
        await eventually { harness.worker.limitsCalls == 1 }
        await harness.store.removeAccount("account-2")
        await harness.store.setProvider(.claude, for: "account-2")
        XCTAssertEqual(harness.store.accounts.count, 3)
        XCTAssertEqual(harness.store.accounts[1].provider, .codex)
        gate.succeed(StoreConnectionFixture.limits)
        await refresh.value
        harness.store.setDemo(true)
        let preview = harness.store.accounts
        await harness.store.removeAccount("account-2")
        XCTAssertEqual(harness.store.accounts, preview)
    }

    func testExpiredClaudeAuthenticationRequiresSignInAndClearsOldQuota() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.store.accounts[0].provider = .claude
        harness.claudeWorker.identity = CodexIdentity(email: "old@fixture.test", planType: "plus", type: "claude")
        harness.claudeWorker.limitsHandler = { throw ClaudeConnectionError.signInRequired }
        await harness.store.refresh()
        XCTAssertEqual(harness.store.accounts[0].state, .needsSignIn)
        XCTAssertTrue(harness.store.accounts[0].buckets.isEmpty)
        XCTAssertNil(harness.store.accounts[0].updatedAt)
        XCTAssertNil(harness.store.accounts[0].resetCredits)
        XCTAssertNotNil(harness.store.accounts[0].issue)
    }

    func testRemovingConnectedAccountForgetsOnlyItsPrivateCredentialsBeforeDroppingSlot() async {
        let harness = Harness()
        defer { harness.finish() }
        await harness.store.removeAccount("account-1")
        XCTAssertEqual(harness.worker.disconnectCalls, 0, "Removal must work without a functioning CLI")
        XCTAssertEqual(harness.removedCredentials.map(\.0), ["account-1"])
        XCTAssertEqual(harness.removedCredentials.map(\.1), [.codex])
        XCTAssertEqual(harness.store.accounts.map(\.id), ["account-2", "account-3"])
        XCTAssertEqual(harness.saved.last?.accounts.map(\.id), ["account-2", "account-3"])
    }

    func testRemovingAccountBlocksNewWorkUntilCredentialCleanupCompletes() async {
        let harness = Harness()
        defer { harness.finish() }
        let gate = Deferred<Void>()
        harness.removeHandler = { try await gate.wait() }
        let removal = Task { await harness.store.removeAccount("account-2") }
        await eventually { !harness.store.canManageAccounts }
        await harness.store.refresh()
        await harness.store.connect("account-3")
        await harness.store.removeAccount("account-1")
        XCTAssertEqual(harness.worker.accountCalls, 0)
        XCTAssertEqual(harness.worker.beginCalls, 0)
        XCTAssertEqual(harness.store.accounts.count, 3)
        gate.succeed(())
        await removal.value
        XCTAssertEqual(harness.store.accounts.map(\.id), ["account-1", "account-3"])
        XCTAssertTrue(harness.store.canManageAccounts)
    }

    func testCredentialCleanupFailureKeepsSlotAndReportsError() async {
        let harness = Harness()
        defer { harness.finish() }
        harness.removeHandler = { throw StoreFixtureError.offline }
        await harness.store.removeAccount("account-1")
        XCTAssertEqual(harness.store.accounts.count, 3)
        XCTAssertNotNil(harness.store.errorMessage)
        XCTAssertTrue(harness.store.canManageAccounts)
        XCTAssertTrue(harness.saved.isEmpty)
    }

    func testManualClaudeCodeUsesOnlyCurrentAttemptAndNeverEntersSnapshots() async throws {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        let finished = Deferred<Void>()
        harness.claudeWorker.identity = CodexIdentity(email: "claude@fixture.test", planType: "Pro", type: "claude")
        harness.claudeWorker.waitHandler = { try await finished.wait() }
        await harness.store.setProvider(.claude, for: "account-1")
        await harness.store.connect("account-1")
        await eventually { harness.store.login?.attemptID == "fixture-login" }
        await harness.store.submitLoginCode("synthetic-code#fixture-state", accountID: "account-2", loginID: "fixture-login")
        await harness.store.submitLoginCode("synthetic-code#fixture-state", accountID: "account-1", loginID: "old-attempt")
        XCTAssertTrue(harness.claudeWorker.submittedCodes.isEmpty)
        await harness.store.submitLoginCode("synthetic-code#fixture-state")
        XCTAssertEqual(harness.claudeWorker.submittedCodes.map(\.1), ["fixture-login"])
        XCTAssertEqual(harness.store.login?.isSubmittingCode, true)
        await harness.store.submitLoginCode("duplicate-code#fixture-state")
        XCTAssertEqual(harness.claudeWorker.submittedCodes.count, 1)
        let state = String(decoding: try JSONEncoder().encode(harness.store.backgroundState), as: UTF8.self)
        XCTAssertFalse(state.contains("synthetic-code"))
        finished.succeed(())
        await eventually { harness.store.login == nil }
        let saved = String(decoding: try JSONEncoder().encode(harness.saved), as: UTF8.self)
        XCTAssertFalse(saved.contains("synthetic-code"))
        XCTAssertEqual(harness.store.accounts[0].state, .connected)
        XCTAssertEqual(harness.worker.submittedCodes.count, 0)
    }

    func testManualCodeFailureAllowsRetryWithoutExposingPrivateDiagnostic() async {
        let harness = Harness(connected: false)
        defer { harness.finish() }
        harness.claudeWorker.waitHandler = { try await Task.sleep(for: .seconds(60)) }
        harness.claudeWorker.submitHandler = {
            throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "private-code-value"])
        }
        await harness.store.setProvider(.claude, for: "account-1")
        await harness.store.connect("account-1")
        await eventually { harness.store.login?.attemptID != nil }
        await harness.store.submitLoginCode("synthetic-code#fixture-state")
        XCTAssertEqual(harness.store.login?.isSubmittingCode, false)
        XCTAssertEqual(harness.store.login?.isWaiting, true)
        XCTAssertFalse(harness.store.login?.error?.contains("private-code-value") ?? true)
        harness.claudeWorker.identity = nil
        await harness.store.cancelLogin()
    }

}
