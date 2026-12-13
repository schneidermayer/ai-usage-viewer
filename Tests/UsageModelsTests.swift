import XCTest
@testable import CodexUsageViewerCore

final class UsageModelsTests: XCTestCase {
    private let resourceNow = Date(timeIntervalSince1970: 1_900_000_000)

    private func resourceAccount(credits: CreditBalance? = CreditBalance(hasCredits: true, unlimited: false, balance: "125.5"), resets: RateLimitResetCredits? = RateLimitResetCredits(availableCount: 2)) -> AccountSnapshot {
        AccountSnapshot(id: "account-1", name: "Account", state: .connected,
                        buckets: [UsageBucket(limitId: "codex", credits: credits)], updatedAt: resourceNow, resetCredits: resets)
    }

    func testResetCreditDecoderUsesAuthoritativeCountAndEarliestAvailableExpiry() throws {
        let json = #"{"rateLimits":{},"rateLimitResetCredits":{"availableCount":7,"credits":[{"id":"private-redemption-id","status":"available","expiresAt":1900000040,"title":"Private title"},{"status":"available","expiresAt":1900000080},{"status":"redeemed","expiresAt":1899999000},{"status":"redeeming","expiresAt":1899999999},{"status":"available","expiresAt":null}]}}"#
        let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data(json.utf8))
        let summary = try XCTUnwrap(response.rateLimitResetCredits)
        XCTAssertEqual(summary.availableCount, 7, "The backend can cap details; their count is not the allowance")
        XCTAssertEqual(summary.earliestExpiresAt, 1_900_000_040)
        var account = resourceAccount(resets: summary)
        XCTAssertEqual(account.resetsValue(at: resourceNow), .amount("7"))
        XCTAssertEqual(account.resetsValue(at: resourceNow.addingTimeInterval(40)), .unknown)
        XCTAssertEqual(account.resetCredits?.availableCount, 7, "Passing an expiry must not spend a reset locally")
        account.resetCredits?.availableCount = -1
        XCTAssertEqual(account.resetsValue(at: resourceNow), .unknown)
    }

    func testResetCreditsDistinguishMissingZeroAndCountWithoutDetails() throws {
        for suffix in ["", #", "rateLimitResetCredits":null"#, #", "rateLimitResetCredits":{}"#] {
            let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data("{\"rateLimits\":{}\(suffix)}".utf8))
            XCTAssertEqual(resourceAccount(resets: response.rateLimitResetCredits).resetsValue(at: resourceNow), .unknown)
        }
        for details in ["null", "[]"] {
            let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data("{\"rateLimits\":{},\"rateLimitResetCredits\":{\"availableCount\":3,\"credits\":\(details)}}".utf8))
            XCTAssertEqual(resourceAccount(resets: response.rateLimitResetCredits).resetsValue(at: resourceNow), .amount("3"))
        }
        XCTAssertEqual(resourceAccount(resets: RateLimitResetCredits(availableCount: 0)).resetsValue(at: resourceNow), .amount("0"))
    }

    func testClaudeFableLimitAndResetsStaySeparate() {
        var account = resourceAccount(credits: nil, resets: RateLimitResetCredits(availableCount: 2, earliestExpiresAt: 1_900_000_900))
        account.provider = .claude
        account.buckets = [UsageBucket(limitId: "claude", primary: QuotaWindow(usedPercent: 10, windowDurationMins: 300)),
                           UsageBucket(limitId: "claude_fable", limitName: "Fable", secondary: QuotaWindow(usedPercent: 70, windowDurationMins: 10_080))]
        account.fableResetCredits = RateLimitResetCredits(availableCount: 1, earliestExpiresAt: 1_900_000_300)
        XCTAssertEqual(account.fableWindow?.remainingPercent, 30)
        XCTAssertEqual(account.resetsValue(at: resourceNow), .amount("2"))
        XCTAssertEqual(account.resetsValue(fable: true, at: resourceNow), .amount("1"))
        XCTAssertEqual(account.resetExpiry(at: resourceNow), Date(timeIntervalSince1970: 1_900_000_900))
        XCTAssertEqual(account.resetExpiry(fable: true, at: resourceNow), Date(timeIntervalSince1970: 1_900_000_300))
        XCTAssertNil(account.resetExpiry(fable: true, at: resourceNow.addingTimeInterval(300)), "An expired Fable reset is unknown")
        XCTAssertEqual(account.resetExpiry(at: resourceNow.addingTimeInterval(300)), Date(timeIntervalSince1970: 1_900_000_900))
        XCTAssertEqual(account.widgetResources(at: resourceNow, short: false).map(\.text), ["30%", "2", "1"])

        // Without a five-hour limit, Fable moves into widgetQuotaPanels and is omitted from widgetResources.
        account.buckets[0].primary = nil
        XCTAssertEqual(account.widgetQuotaPanels.map(\.kind), [.fable])
        XCTAssertEqual(account.widgetResources(at: resourceNow, short: false).map(\.text), ["2", "1"])

        account.buckets[0].primary = QuotaWindow(usedPercent: 10, windowDurationMins: 300)
        account.resetCredits = nil
        account.fableResetCredits = nil
        XCTAssertFalse(account.hasEarnedResets)
        XCTAssertEqual(account.widgetResources(at: resourceNow, short: false).map(\.text), ["30%"])
        account.buckets.removeLast()
        XCTAssertTrue(account.widgetResources(at: resourceNow, short: false).isEmpty)
    }

    func testClaudePurchasedCreditsPreserveCurrencyAndRequireFreshData() throws {
        var account = resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: "25.5", currency: "USD"))
        account.provider = .claude
        account.buckets[0].limitId = "claude"
        let value = account.creditsValue(at: resourceNow)
        XCTAssertEqual(value, .currency(amount: "25.5", code: "USD"))
        XCTAssertEqual(value.text, "$25.50")
        XCTAssertEqual(value.compactText, "$25.5")
        XCTAssertEqual(value.accessibilityText, "25.5 USD")
        let decoded = try JSONDecoder().decode(AccountSnapshot.self, from: JSONEncoder().encode(account))
        XCTAssertEqual(decoded.creditsValue(at: resourceNow), value, "Currency survives the sanitized widget snapshot")

        account.buckets[0].credits = CreditBalance(hasCredits: false, unlimited: false, balance: "0", currency: "EUR")
        XCTAssertEqual(account.creditsValue(at: resourceNow).text, "€0.00")
        XCTAssertEqual(AccountResourceValue.currency(amount: "1200", code: "JPY").text, "¥1,200")
        XCTAssertEqual(AccountResourceValue.currency(amount: "71999.99", code: "USD").shortText, "$71k")
        XCTAssertEqual(AccountResourceValue.currency(amount: "0.001", code: "USD").text, "$<0.01")
        account.updatedAt = resourceNow.addingTimeInterval(-601)
        XCTAssertEqual(account.creditsValue(at: resourceNow), .unknown)
        account.updatedAt = resourceNow
        account.issue = "Offline"
        XCTAssertEqual(account.creditsValue(at: resourceNow), .unknown)
        account.issue = nil
        account.state = .disconnected
        XCTAssertEqual(account.creditsValue(at: resourceNow), .unknown)
        account.state = .connected
        account.buckets[0].credits?.currency = nil
        XCTAssertEqual(account.creditsValue(at: resourceNow), .unknown, "A Claude monetary balance needs a reported currency")
    }

    func testLegacyCodexCreditSnapshotDoesNotRequireCurrency() throws {
        let credits = try JSONDecoder().decode(CreditBalance.self, from: Data(#"{"hasCredits":true,"unlimited":false,"balance":"12"}"#.utf8))
        XCTAssertNil(credits.currency)
        XCTAssertEqual(resourceAccount(credits: credits).creditsValue(at: resourceNow), .amount("12"))
    }

    func testCreditsDistinguishReportedZeroAvailabilityUnlimitedAndUnknown() {
        XCTAssertEqual(resourceAccount(credits: nil).creditsValue(at: resourceNow), .unknown)
        XCTAssertEqual(resourceAccount(credits: CreditBalance(hasCredits: false, unlimited: false, balance: nil)).creditsValue(at: resourceNow), .amount("0"))
        XCTAssertEqual(resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: nil)).creditsValue(at: resourceNow), .available)
        XCTAssertEqual(resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: true, balance: nil)).creditsValue(at: resourceNow), .unlimited)
        XCTAssertEqual(resourceAccount().creditsValue(at: resourceNow), .amount("125.5"))
        for malformed in ["", "nan", "Infinity", "-1", "12 credits", "12x", "1e999999", "1,500"] {
            XCTAssertEqual(resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: malformed)).creditsValue(at: resourceNow), .unknown, malformed)
        }
    }

    func testResourcesRequireFreshSuccessfulConnectedSnapshot() {
        var values: [AccountSnapshot] = []
        var account = resourceAccount()
        account.state = .disconnected; values.append(account)
        account = resourceAccount(); account.state = .needsSignIn; values.append(account)
        account = resourceAccount(); account.issue = "Offline"; values.append(account)
        account = resourceAccount(); account.updatedAt = nil; values.append(account)
        account = resourceAccount(); account.updatedAt = resourceNow.addingTimeInterval(-601); values.append(account)
        account = resourceAccount(); account.updatedAt = resourceNow.addingTimeInterval(61); values.append(account)
        for value in values {
            XCTAssertEqual(value.creditsValue(at: resourceNow), .unknown)
            XCTAssertEqual(value.resetsValue(at: resourceNow), .unknown)
        }
        account = resourceAccount()
        account.buckets[0].primary = QuotaWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: 1_899_999_999)
        XCTAssertEqual(account.creditsValue(at: resourceNow), .amount("125.5"), "Scheduled quota resets do not determine purchased credits")
        XCTAssertEqual(account.resetsValue(at: resourceNow), .amount("2"))
    }

    func testCreditFallbackIsMatchedByBucketAndDoesNotOverrideExplicitBalance() throws {
        let fallback = #""rateLimits":{"credits":{"hasCredits":true,"unlimited":false,"balance":"75"}}"#
        for map in [#"{"codex":{},"other":{}}"#, #"{"other":{}}"#] {
            let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data("{\(fallback),\"rateLimitsByLimitId\":\(map)}".utf8))
            XCTAssertEqual(response.buckets.first?.id, "codex")
            XCTAssertEqual(response.buckets.first?.credits?.balance, "75")
            XCTAssertNil(response.buckets.first(where: { $0.id == "other" })?.credits)
        }
        let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data("{\(fallback),\"rateLimitsByLimitId\":{\"codex\":{\"credits\":{\"hasCredits\":false,\"unlimited\":false}}}}".utf8))
        XCTAssertEqual(response.buckets.first?.credits?.hasCredits, false)
        XCTAssertNil(response.buckets.first?.credits?.balance)
    }

    func testResourceFormattingHandlesLargeAndFractionalValuesWithoutChangingExactAccessibilityValue() {
        let large = resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: "1000000000000000000000000000000")).creditsValue(at: resourceNow)
        XCTAssertNotEqual(large, .unknown)
        XCTAssertLessThan(large.compactText.count, 10)
        XCTAssertEqual(large.accessibilityText, "1000000000000000000000000000000")
        XCTAssertEqual(AccountResourceValue.amount("12345.67").compactText, "12.3K")
        XCTAssertEqual(AccountResourceValue.amount("0.00001").compactText, "<0.01")
        XCTAssertEqual(AccountResourceValue.unknown.text, "Unknown")
        XCTAssertEqual(AccountResourceValue.unknown.compactText, "—")
        XCTAssertEqual(AccountResourceValue.available.compactText, "Yes")
        XCTAssertEqual(AccountResourceValue.unlimited.compactText, "∞")
    }

    func testCreditDisplaysLimitPrecisionWithoutChangingStoredBalance() {
        let balance = "61.354207891"
        let account = resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: balance))
        let value = account.creditsValue(at: resourceNow)
        XCTAssertEqual(account.buckets[0].credits?.balance, balance)
        XCTAssertEqual(value, .amount(balance))
        XCTAssertEqual(value.text, "61.35")
        XCTAssertEqual(value.compactText, "61.35")
        XCTAssertEqual(value.accessibilityText, "61.35")
        for (balance, expected) in [("125.50000", "125.5"), ("2.99999", "2.99"),
                                    ("0.00001", "<0.01"), ("0", "0"), ("2", "2")] {
            XCTAssertEqual(AccountResourceValue.amount(balance).text, expected)
            XCTAssertEqual(AccountResourceValue.amount(balance).compactText, expected)
        }
        XCTAssertEqual(AccountResourceValue.amount("1234567.891234").text, "1234567.89")
        XCTAssertEqual(AccountResourceValue.amount("1234567.891234").compactText, "1.2M")
    }

    func testSmallWidgetBalancesStayShortWithoutRoundingUpOrChangingFullValues() {
        for (balance, expected) in [("7100", "7.1k"), ("71000", "71k"), ("71999", "71k"),
                                    ("9999.99", "9.9k"), ("999999", "999k"), ("1000000", "1M"),
                                    ("125.5", "125"), ("61.354207891", "61.3"), ("999.99", "999"),
                                    ("0.125", "0.12"), ("0.00001", "<0.01"), ("0", "0")] {
            let value = AccountResourceValue.amount(balance)
            XCTAssertEqual(value.shortText, expected, balance)
            XCTAssertEqual(value, .amount(balance))
        }
        XCTAssertEqual(AccountResourceValue.amount("71999").accessibilityText, "71999")
        XCTAssertEqual(AccountResourceValue.amount("61.354207891").text, "61.35")
        XCTAssertEqual(AccountResourceValue.unknown.shortText, "—")
        XCTAssertEqual(AccountResourceValue.unlimited.shortText, "∞")
        XCTAssertEqual(AccountResourceValue.available.shortText, "Yes")
    }

    func testSubscriptionDisplayLabelsPreserveReportedPlansAndUnknownNames() {
        for (reported, displayed) in [("prolite", "100"), ("PRO", "200"), (" ProMax\n", "500"),
                                      ("Enterprise Research", "Enterprise Research"), ("plus", "plus"),
                                      ("pro_future", "pro_future")] {
            let account = AccountSnapshot(id: "account-1", name: "Account", plan: reported)
            XCTAssertEqual(account.subscriptionDisplayName, displayed)
            XCTAssertEqual(account.plan, reported)
        }
    }

    func testMissingSubscriptionDoesNotInventATier() {
        for reported: String? in [nil, "", " \n\t"] {
            let account = AccountSnapshot(id: "account-1", name: "Account", plan: reported)
            XCTAssertNil(account.subscriptionDisplayName)
        }
    }

    func testDynamicWindowsAndRemainingUsage() throws {
        let window = try JSONDecoder().decode(QuotaWindow.self, from: Data(#"{"usedPercent":26,"windowDurationMins":300,"resetsAt":1900000000}"#.utf8))
        XCTAssertEqual(window.remainingPercent, 74)
        XCTAssertEqual(window.label, "5-hour")
        XCTAssertEqual(QuotaWindow(usedPercent: 100, windowDurationMins: 10_080).label, "Weekly")
        XCTAssertEqual(QuotaWindow(usedPercent: 120).remainingPercent, 0)
    }

    func testMissingWindowIsNotZeroAndNegativeUsageIsRejected() throws {
        let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data(#"{"rateLimits":{"primary":null,"secondary":null}}"#.utf8))
        XCTAssertNil(response.buckets.first?.primary)
        XCTAssertThrowsError(try JSONDecoder().decode(QuotaWindow.self, from: Data(#"{"usedPercent":-1}"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(QuotaWindow.self, from: Data(#"{"windowDurationMins":300}"#.utf8)))
    }

    func testAllMeteredBucketsArePreservedAndCodexFirst() throws {
        let response = try JSONDecoder().decode(RateLimitsResponse.self, from: Data(#"{"rateLimits":{},"rateLimitsByLimitId":{"other":{"primary":{"usedPercent":20}},"codex":{"primary":{"usedPercent":70}}}}"#.utf8))
        XCTAssertEqual(response.buckets.map(\.id), ["codex", "other"])
        XCTAssertEqual(response.buckets.first?.primary?.remainingPercent, 30)
    }

    func testStaleAndElapsedDataDoNotResetAllowance() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let window = QuotaWindow(usedPercent: 91, windowDurationMins: 300, resetsAt: 1_899_999_999)
        XCTAssertTrue(window.hasElapsed(at: now))
        XCTAssertEqual(window.remainingPercent, 9)
        var account = AccountSnapshot(id: "account-1", name: "Personal")
        XCTAssertTrue(account.isStale(at: now))
        account.updatedAt = now.addingTimeInterval(-601)
        XCTAssertTrue(account.isStale(at: now))
        account.updatedAt = now.addingTimeInterval(120)
        XCTAssertTrue(account.isStale(at: now))
        account.updatedAt = now
        XCTAssertFalse(account.isStale(at: now))
    }

    func testOneInitialAccountAndThreeAvailableSlotsWithoutFabricatedData() {
        let snapshot = UsageSnapshot.empty
        XCTAssertEqual(snapshot.accounts.map(\.id), ["account-1"])
        XCTAssertEqual(snapshot.accounts.count, 1)
        XCTAssertEqual(CodexUsageViewerConstants.accountIDs.count, 3)
        XCTAssertTrue(snapshot.accounts.allSatisfy { $0.state == .disconnected && $0.buckets.isEmpty && $0.updatedAt == nil })
    }

    func testLocalBadgeRequiresMatchingConnectedAndFreshIdentity() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var snapshot = UsageSnapshot.preview
        snapshot.localCodexEmail = "PERSONAL@example.com"
        snapshot.localCodexCheckedAt = now
        XCTAssertTrue(snapshot.isLocalAccount(snapshot.accounts[0], at: now))
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[1], at: now))
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[0], at: now.addingTimeInterval(601)))
        snapshot.accounts[0].state = .disconnected
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[0], at: now))
        let legacy = try JSONDecoder().decode(UsageSnapshot.self, from: Data(#"{"version":1,"accounts":[],"savedAt":0}"#.utf8))
        XCTAssertNil(legacy.localCodexEmail)
        XCTAssertNil(legacy.localCodexCheckedAt)
        XCTAssertNil(legacy.localClaudeEmail)
        XCTAssertNil(legacy.localClaudeCheckedAt)
    }

    func testClaudeAndCodexLocalMatchesStayIndependentAndRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var snapshot = UsageSnapshot.preview
        snapshot.accounts[0].email = "shared@fixture.test"
        snapshot.accounts[1].email = "shared@fixture.test"
        snapshot.localCodexEmail = "shared@fixture.test"
        snapshot.localCodexCheckedAt = now
        XCTAssertTrue(snapshot.isLocalAccount(snapshot.accounts[0], at: now))
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[1], at: now))
        snapshot.localClaudeEmail = " SHARED@FIXTURE.TEST "
        snapshot.localClaudeCheckedAt = now.addingTimeInterval(-590)
        XCTAssertTrue(snapshot.isLocalAccount(snapshot.accounts[1], at: now))
        let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertTrue(decoded.isLocalAccount(decoded.accounts[0], at: now.addingTimeInterval(11)))
        XCTAssertFalse(decoded.isLocalAccount(decoded.accounts[1], at: now.addingTimeInterval(11)))
        snapshot.localClaudeCheckedAt = now.addingTimeInterval(61)
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[1], at: now))
        snapshot.localClaudeCheckedAt = now
        snapshot.accounts[1].state = .needsSignIn
        XCTAssertFalse(snapshot.isLocalAccount(snapshot.accounts[1], at: now))
        var gemini = resourceAccount(credits: CreditBalance(hasCredits: true, unlimited: false, balance: "42"))
        gemini.provider = .gemini
        gemini.plan = "Google AI Ultra"
        gemini.buckets[0].limitId = "gemini"
        XCTAssertEqual(gemini.subscriptionDisplayName, "Ultra")
        gemini.plan = "Google AI Pro"
        XCTAssertEqual(gemini.subscriptionDisplayName, "Pro")
        gemini.plan = "Gemini Enterprise"
        XCTAssertEqual(gemini.subscriptionDisplayName, "Enterprise")
        gemini.plan = "Custom Tier"
        XCTAssertEqual(gemini.subscriptionDisplayName, "Custom Tier")
        XCTAssertFalse(gemini.hasEarnedResets)
        XCTAssertEqual(gemini.creditsValue(at: resourceNow), .amount("42"))
        XCTAssertEqual(gemini.widgetResources(at: resourceNow, short: false).map(\.text), ["42"])
        let previewProviders = UsageSnapshot.preview.accounts.map(\.provider)
        XCTAssertEqual(previewProviders, [.codex, .claude, .gemini])
    }
}
