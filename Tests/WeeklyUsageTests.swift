import XCTest
@testable import CodexUsageViewerCore

final class WeeklyUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func weekly(seconds: Int = 302_400) -> QuotaWindow {
        QuotaWindow(usedPercent: 42, windowDurationMins: 10_080, resetsAt: 1_900_000_000 + seconds)
    }

    private func account(primary: QuotaWindow?, secondary: QuotaWindow?) -> AccountSnapshot {
        AccountSnapshot(id: "account-1", name: "Account 1", state: .connected,
                        buckets: [UsageBucket(limitId: "codex", primary: primary, secondary: secondary)], updatedAt: now)
    }

    func testFindsWeeklyByDurationInEitherSlotWithoutSessionFallback() {
        let session = QuotaWindow(usedPercent: 8, windowDurationMins: 300)
        XCTAssertEqual(account(primary: session, secondary: weekly()).weeklyWindow, weekly())
        XCTAssertEqual(account(primary: weekly(), secondary: session).weeklyWindow, weekly())
        XCTAssertNil(account(primary: session, secondary: nil).weeklyWindow)
        XCTAssertEqual(account(primary: session, secondary: nil).weeklyUsage(at: now), .notReported)
        var value = account(primary: session, secondary: nil)
        value.buckets.append(UsageBucket(limitId: "other", primary: weekly()))
        XCTAssertNil(value.weeklyWindow, "Another meter must not stand in for Codex weekly usage")
    }

    func testResetProgressMeasuresTimeNotUsageAndUsesNumericCountdown() throws {
        let progress = try XCTUnwrap(WeeklyResetProgress(window: weekly(), at: now))
        XCTAssertEqual(progress.fractionRemaining, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(progress.countdown, "3d 12h")
        XCTAssertEqual(WeeklyResetProgress(window: weekly(seconds: 66_600), at: now)?.countdown, "18h 30m")
        XCTAssertEqual(WeeklyResetProgress(window: weekly(seconds: 119), at: now)?.countdown, "1m")
        XCTAssertEqual(WeeklyResetProgress(window: weekly(seconds: 59), at: now)?.countdown, "<1m")
        XCTAssertEqual(WeeklyResetProgress(window: weekly(seconds: 700_000), at: now)?.fractionRemaining, 1)
        XCTAssertNil(WeeklyResetProgress(window: weekly(seconds: 0), at: now))
        XCTAssertNil(WeeklyResetProgress(window: QuotaWindow(usedPercent: 20, windowDurationMins: 300, resetsAt: 1_900_000_100), at: now))
    }

    func testStaleSignedOutMissingAndElapsedRemainUnknown() {
        var value = account(primary: nil, secondary: weekly())
        value.updatedAt = now.addingTimeInterval(-601)
        XCTAssertEqual(value.weeklyUsage(at: now), .stale)
        XCTAssertNil(value.weeklyUsage(at: now).window)
        value.state = .needsSignIn
        XCTAssertEqual(value.weeklyUsage(at: now), .needsSignIn)
        value.state = .connected
        value.updatedAt = now
        value.buckets[0].secondary = weekly(seconds: 0)
        XCTAssertEqual(value.weeklyUsage(at: now), .resetElapsed)
        XCTAssertNil(value.weeklyUsage(at: now).window)
        XCTAssertEqual(value.buckets[0].secondary?.usedPercent, 42)
        value.buckets[0].secondary = weekly()
        value.issue = "Fixture unavailable"
        XCTAssertEqual(value.weeklyUsage(at: now), .unavailable)
    }

    func testSessionResetUsesItsOwnDurationAndRejectsUnknownOrExpiredTime() throws {
        var window = QuotaWindow(usedPercent: 95, windowDurationMins: 300, resetsAt: 1_900_009_000)
        let progress = try XCTUnwrap(QuotaResetProgress(window: window, at: now))
        XCTAssertEqual(progress.fractionRemaining, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(progress.countdown, "2h 30m")
        XCTAssertNil(WeeklyResetProgress(window: window, at: now))
        window.windowDurationMins = nil
        XCTAssertNil(QuotaResetProgress(window: window, at: now))
        window.windowDurationMins = 0
        XCTAssertNil(QuotaResetProgress(window: window, at: now))
        window.windowDurationMins = 300
        window.resetsAt = 1_900_000_000
        XCTAssertNil(QuotaResetProgress(window: window, at: now))
        window.resetsAt = nil
        XCTAssertNil(QuotaResetProgress(window: window, at: now))
    }

    func testMissingResetDoesNotInventCountdownOrDiscardValidWeeklyUsage() {
        var window = weekly()
        window.resetsAt = nil
        let value = account(primary: window, secondary: nil)
        XCTAssertEqual(value.weeklyUsage(at: now).window?.remainingPercent, 58)
        XCTAssertNil(WeeklyResetProgress(window: window, at: now))
    }

    func testBothLimitsUseTheirDurationsAcrossProvidersAndSlots() {
        let session = QuotaWindow(usedPercent: 85, windowDurationMins: 300, resetsAt: 1_900_009_000)
        for provider in AccountProvider.allCases {
            for reversed in [false, true] {
                var value = account(primary: reversed ? weekly() : session, secondary: reversed ? session : weekly())
                value.provider = provider
                value.buckets[0].limitId = provider.rawValue
                XCTAssertEqual(value.usageWindows, [session, weekly()])
                XCTAssertEqual(value.fiveHourWindow, session)
                XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now).window?.remainingPercent, 15)
                XCTAssertEqual(value.weeklyUsage(at: now).window?.remainingPercent, 58)
            }
        }
        XCTAssertNil(account(primary: weekly(), secondary: nil).fiveHourWindow)
        var otherMeter = account(primary: weekly(), secondary: nil)
        otherMeter.buckets.append(UsageBucket(limitId: "other", primary: session))
        XCTAssertNil(otherMeter.fiveHourWindow, "Do not substitute a different meter's five-hour limit")
    }

    func testEachLimitExpiresIndependentlyWithoutAssumingRecovery() {
        let session = QuotaWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: 1_900_000_050)
        var value = account(primary: session, secondary: weekly())
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now).window?.remainingPercent, 0)
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now.addingTimeInterval(50)), .resetElapsed)
        XCTAssertEqual(value.weeklyUsage(at: now.addingTimeInterval(50)).window, weekly())
        XCTAssertEqual(value.fiveHourWindow?.usedPercent, 100)

        value.buckets[0].primary?.resetsAt = nil
        value.buckets[0].secondary = weekly(seconds: 0)
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now).window?.remainingPercent, 0)
        XCTAssertEqual(value.weeklyUsage(at: now), .resetElapsed)
        XCTAssertNil(value.fiveHourWindow.flatMap { QuotaResetProgress(window: $0, at: now) })

        value.updatedAt = now.addingTimeInterval(-601)
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now), .stale)
        value.updatedAt = nil
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now), .waiting)
        value.updatedAt = now
        value.issue = "Fixture error"
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now), .unavailable)
        value.issue = nil
        value.buckets[0].primary?.usedPercent = .nan
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now), .unavailable)
    }

    func testTimelineIncludesCountdownTicksStalenessAndBothExpiries() {
        let session = QuotaWindow(usedPercent: 8, windowDurationMins: 300, resetsAt: 1_900_000_050)
        let value = account(primary: session, secondary: weekly(seconds: 400))
        let snapshot = UsageSnapshot(accounts: [value], savedAt: now)
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: now.addingTimeInterval(900))
        XCTAssertEqual(dates.map { Int($0.timeIntervalSince(now)) }, [0, 50, 300, 400, 600, 601, 900])
        XCTAssertEqual(value.usage(for: value.fiveHourWindow, at: now.addingTimeInterval(50)), .resetElapsed)
        XCTAssertEqual(value.weeklyUsage(at: now.addingTimeInterval(400)), .resetElapsed)
    }

    func testTimelineInvalidatesAvailableResetCountAtItsKnownExpiry() {
        var value = account(primary: nil, secondary: weekly())
        value.resetCredits = RateLimitResetCredits(availableCount: 4, earliestExpiresAt: 1_900_000_120)
        let snapshot = UsageSnapshot(accounts: [value], savedAt: now)
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: now.addingTimeInterval(180))
        XCTAssertEqual(dates.map { Int($0.timeIntervalSince(now)) }, [0, 120, 180])
        XCTAssertEqual(value.resetsValue(at: now.addingTimeInterval(119)), .amount("4"))
        XCTAssertEqual(value.resetsValue(at: now.addingTimeInterval(120)), .unknown)
        XCTAssertEqual(value.weeklyUsage(at: now.addingTimeInterval(120)).window, weekly())
    }

    func testTimelineExpiresLocalClaudeIdentityIndependently() {
        var value = account(primary: nil, secondary: weekly())
        value.provider = .claude
        value.email = "claude@fixture.test"
        var snapshot = UsageSnapshot(accounts: [value], savedAt: now)
        snapshot.localClaudeEmail = value.email
        snapshot.localClaudeCheckedAt = now.addingTimeInterval(-599)
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: now.addingTimeInterval(60))
        XCTAssertEqual(dates.map { Int($0.timeIntervalSince(now)) }, [0, 2, 60])
        XCTAssertTrue(snapshot.isLocalAccount(value, at: now.addingTimeInterval(1)))
        XCTAssertFalse(snapshot.isLocalAccount(value, at: now.addingTimeInterval(2)))
    }

    func testClaudeWidgetsKeepFableAndResetsWithoutPurchasedCredits() {
        var value = account(primary: nil, secondary: weekly())
        value.provider = .claude
        value.buckets[0].limitId = "claude"
        value.buckets.append(UsageBucket(limitId: "claude_fable", secondary: weekly()))
        value.resetCredits = RateLimitResetCredits(availableCount: 12)
        value.fableResetCredits = RateLimitResetCredits(availableCount: 3)

        let balances: [CreditBalance?] = [
            CreditBalance(hasCredits: true, unlimited: false, balance: "42.75", currency: "EUR"),
            CreditBalance(hasCredits: false, unlimited: false, balance: "0", currency: "USD"),
            nil
        ]
        for balance in balances {
            value.buckets[0].credits = balance
            for short in [false, true] {
                let resources = value.widgetResources(at: now, short: short)
                XCTAssertEqual(resources.map(\.symbol), ["sparkles", "arrow.counterclockwise", "sparkle"])
                XCTAssertEqual(resources.map(\.text), ["58%", "12", "3"])
            }
        }

        value.updatedAt = now.addingTimeInterval(-601)
        XCTAssertEqual(value.widgetResources(at: now, short: true).map(\.text), ["—", "—", "—"])
    }

    func testWidgetCreditsRemainAvailableForCodexOnly() {
        var value = account(primary: nil, secondary: weekly())
        value.buckets[0].credits = CreditBalance(hasCredits: true, unlimited: false, balance: "42.75")
        let codexResources = value.widgetResources(at: now, short: false)
        XCTAssertEqual(codexResources.map(\.symbol), ["c.circle", "arrow.counterclockwise"])
        XCTAssertEqual(codexResources.map(\.text), ["42.75", "—"])

        value.provider = .claude
        value.buckets[0].limitId = "claude"
        value.buckets[0].credits?.currency = "EUR"
        XCTAssertEqual(value.creditsValue(at: now), .currency(amount: "42.75", code: "EUR"), "The app retains the balance")
        XCTAssertTrue(value.widgetResources(at: now, short: true).isEmpty)
        value.buckets[0].credits = CreditBalance(hasCredits: false, unlimited: false, balance: "0", currency: "USD")
        XCTAssertTrue(value.widgetResources(at: now, short: true).isEmpty)
        value.buckets[0].credits = nil
        XCTAssertTrue(value.widgetResources(at: now, short: true).isEmpty)
    }

    func testTimelineIncludesLocalGeminiCheckedAtStaleBoundary() {
        var snapshot = UsageSnapshot.preview
        snapshot.localGeminiCheckedAt = now
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: now.addingTimeInterval(900))
        XCTAssertTrue(dates.contains(now.addingTimeInterval(CodexUsageViewerConstants.staleInterval + 1)))
    }
}
