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
        let progress = try XCTUnwrap(QuotaResetProgress(window: weekly(), at: now))
        XCTAssertEqual(progress.fractionRemaining, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(progress.countdown, "3d 12h")
        XCTAssertEqual(QuotaResetProgress(window: weekly(seconds: 66_600), at: now)?.countdown, "18h 30m")
        XCTAssertEqual(QuotaResetProgress(window: weekly(seconds: 119), at: now)?.countdown, "1m")
        XCTAssertEqual(QuotaResetProgress(window: weekly(seconds: 59), at: now)?.countdown, "<1m")
        XCTAssertEqual(QuotaResetProgress(window: weekly(seconds: 700_000), at: now)?.fractionRemaining, 1)
        XCTAssertNil(QuotaResetProgress(window: weekly(seconds: 0), at: now))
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

    func testFailedOrStaleReadingIsOnlyAvailableAsHistoryUntilReset() {
        let window = weekly(seconds: 900)
        var value = account(primary: window, secondary: nil)
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))

        value.issue = "Timed out"
        XCTAssertEqual(value.lastReportedRemainingPercent(for: window, at: now), 58)
        XCTAssertNil(value.weeklyUsage(at: now).window)
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now.addingTimeInterval(900)))

        value.issue = nil
        let staleDate = now.addingTimeInterval(601)
        XCTAssertEqual(value.lastReportedRemainingPercent(for: window, at: staleDate), 58)
        XCTAssertEqual(value.weeklyUsage(at: staleDate), .stale)
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now.addingTimeInterval(900)))
    }

    func testHistoryRequiresConnectedAccountValidReadingAndKnownDates() {
        var window = weekly()
        var value = account(primary: window, secondary: nil)
        value.issue = "Timed out"
        value.state = .needsSignIn
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))
        value.state = .connected
        value.updatedAt = nil
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))
        value.updatedAt = now.addingTimeInterval(120)
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))
        value.updatedAt = now
        window.usedPercent = .nan
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))
        window.usedPercent = 42
        window.resetsAt = nil
        XCTAssertNil(value.lastReportedRemainingPercent(for: window, at: now))
    }

    func testSessionResetUsesItsOwnDurationAndRejectsUnknownOrExpiredTime() throws {
        var window = QuotaWindow(usedPercent: 95, windowDurationMins: 300, resetsAt: 1_900_009_000)
        let progress = try XCTUnwrap(QuotaResetProgress(window: window, at: now))
        XCTAssertEqual(progress.fractionRemaining, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(progress.countdown, "2h 30m")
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
        XCTAssertNil(QuotaResetProgress(window: window, at: now))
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
        let session = QuotaWindow(usedPercent: 10, windowDurationMins: 300, resetsAt: 1_900_009_000)
        var value = account(primary: session, secondary: weekly())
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

    func testClaudeWithoutFiveHourPairsFableWithWeeklyInWidgets() {
        let session = QuotaWindow(usedPercent: 25, windowDurationMins: 300, resetsAt: 1_900_009_000)
        let regular = weekly(seconds: 400)
        let fable = QuotaWindow(usedPercent: 64, windowDurationMins: 10_080, resetsAt: 1_900_000_050)
        var value = account(primary: nil, secondary: regular)
        value.provider = .claude
        value.buckets[0].limitId = "claude"
        value.buckets.append(UsageBucket(limitId: "claude_fable", limitName: "Fable", secondary: fable))
        value.resetCredits = RateLimitResetCredits(availableCount: 2)
        value.fableResetCredits = RateLimitResetCredits(availableCount: 3)

        // No 5h + Weekly + Fable pairs Fable above Weekly and omits duplicate Fable % from resources.
        XCTAssertEqual(value.widgetQuotaPanels.map(\.kind), [.fable, .weekly])
        XCTAssertEqual(value.widgetQuotaPanels.map(\.title), ["Fable", "Weekly"])
        XCTAssertEqual(value.widgetQuotaPanels[0].shortSymbol, "sparkles")
        XCTAssertNil(value.widgetQuotaPanels[0].shortLabel)
        XCTAssertEqual(value.widgetQuotaPanels[1].shortLabel, "7d")
        XCTAssertNil(value.widgetQuotaPanels[1].shortSymbol)
        XCTAssertEqual(value.widgetQuotaPanels.map(\.resetSegments), [7, 7])
        XCTAssertTrue(value.showsFablePanel)
        XCTAssertEqual(value.widgetResources(at: now, short: false).map(\.symbol), ["arrow.counterclockwise", "sparkle"])
        XCTAssertEqual(value.widgetResources(at: now, short: false).map(\.text), ["2", "3"])

        // Independent expiry and timeline ticks for both Fable and Weekly.
        let snapshot = UsageSnapshot(accounts: [value], savedAt: now)
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: now.addingTimeInterval(900))
        XCTAssertTrue(dates.contains(now.addingTimeInterval(50)))
        XCTAssertTrue(dates.contains(now.addingTimeInterval(400)))
        XCTAssertEqual(value.usage(for: value.widgetQuotaPanels[0].window, at: now.addingTimeInterval(50)), .resetElapsed)
        XCTAssertEqual(value.usage(for: value.widgetQuotaPanels[1].window, at: now.addingTimeInterval(50)), .available(regular))

        // Without earned resets, resources are empty when Fable is promoted to a panel.
        value.resetCredits = nil
        value.fableResetCredits = nil
        XCTAssertTrue(value.widgetResources(at: now, short: false).isEmpty)

        // No 5h + Fable only still promotes Fable and omits duplicate resource.
        value.buckets[0].secondary = nil
        XCTAssertEqual(value.widgetQuotaPanels.map(\.kind), [.fable])
        XCTAssertTrue(value.showsFablePanel)
        XCTAssertTrue(value.widgetResources(at: now, short: false).isEmpty)

        // With 5h + Weekly + Fable, 5h stays paired with Weekly and Fable stays in resources.
        value.buckets[0].primary = session
        value.buckets[0].secondary = regular
        XCTAssertEqual(value.widgetQuotaPanels.map(\.kind), [.fiveHour, .weekly])
        XCTAssertFalse(value.showsFablePanel)
        XCTAssertEqual(value.widgetResources(at: now, short: false).map(\.symbol), ["sparkles"])
        XCTAssertEqual(value.widgetResources(at: now, short: false).map(\.text), ["36%"])

        // No 5h + Weekly only shows Weekly alone.
        value.buckets[0].primary = nil
        value.buckets.removeAll { $0.id == "claude_fable" }
        XCTAssertEqual(value.widgetQuotaPanels.map(\.kind), [.weekly])
        XCTAssertFalse(value.showsFablePanel)

        // Non-Claude providers never promote a claude_fable bucket into widget panels.
        value.buckets.append(UsageBucket(limitId: "claude_fable", limitName: "Fable", secondary: fable))
        for provider in [AccountProvider.codex, .gemini] {
            value.provider = provider
            value.buckets[0].limitId = provider.rawValue
            XCTAssertEqual(value.widgetQuotaPanels.map(\.kind), [.weekly])
            XCTAssertFalse(value.showsFablePanel)
        }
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

    func testOverviewTimelineUpdatesWhenCreativeBalancesBecomeUnknown() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let reload = now.addingTimeInterval(900)
        let reset = now.addingTimeInterval(130)
        var service = MediaServiceAccount(provider: .suno, state: .connected, creditsRemaining: 10,
                                          creditDetails: MediaCreditDetails(resetsAt: reset), updatedAt: now.addingTimeInterval(-60))
        let snapshot = UsageSnapshot(accounts: [], savedAt: now)
        let staleAt = now.addingTimeInterval(-60 + CodexUsageViewerConstants.staleInterval + 1)
        let dates = WeeklyWidgetTimeline.dates(snapshot: snapshot, creative: [service], now: now, reloadAt: reload)
        XCTAssertTrue(dates.contains(reset))
        XCTAssertTrue(dates.contains(staleAt))
        XCTAssertFalse(service.isStale(at: now))
        XCTAssertTrue(service.isStale(at: reset))
        service.creditDetails?.resetsAt = nil
        XCTAssertTrue(service.isStale(at: staleAt))

        let plain = WeeklyWidgetTimeline.dates(snapshot: snapshot, now: now, reloadAt: reload)
        service.state = .disconnected
        XCTAssertEqual(WeeklyWidgetTimeline.dates(snapshot: snapshot, creative: [service], now: now, reloadAt: reload), plain)
    }
}
