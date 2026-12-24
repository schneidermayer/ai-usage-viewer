import Foundation
import XCTest
@testable import CodexUsageViewerCore

final class MediaServiceParserTests: XCTestCase {
    func testBackgroundRefreshWaitsForBalanceAndAllowsOptionalBillingToArrive() {
        var observation = MediaServiceObservation(plan: "Premier", creditsTotal: 10_000)
        XCTAssertNil(observation.backgroundSettleDelay)
        observation.creditsRemaining = 0
        XCTAssertEqual(observation.backgroundSettleDelay, 8)
        observation.billing.status = .active
        XCTAssertEqual(observation.backgroundSettleDelay, 2)
        observation.merge(.init(signedOut: true))
        XCTAssertNil(observation.backgroundSettleDelay)
    }

    func testMediaSyncLimitsPageLoadsAndCoalescesRepeatedActivations() throws {
        var queue = MediaRefreshQueue()
        let accounts = MediaServiceAccount.preview
        let later = Date.now.addingTimeInterval(601)
        queue.enqueue(accounts, onlyIfNeeded: true, at: later)
        XCTAssertEqual(queue.next(), accounts[0])
        XCTAssertEqual(queue.next(), accounts[1])
        XCTAssertNil(queue.next())
        queue.enqueue(accounts, onlyIfNeeded: false, at: later)
        queue.finish(.runway, at: later)
        XCTAssertEqual(queue.next(), accounts[2])
        queue.finish(.suno, at: later)
        queue.enqueue(accounts, onlyIfNeeded: true, at: later.addingTimeInterval(1))
        XCTAssertEqual(queue.next(), accounts[3])
        queue.finish(.mureka, at: later)
        queue.finish(.higgsfield, at: later)
        XCTAssertTrue(queue.providers.isEmpty)
        XCTAssertNil(queue.next())
    }

    func testMediaSyncSkipsFreshAndDisconnectedAccountsAndAllowsManualRetry() {
        var queue = MediaRefreshQueue()
        let now = Date.now
        let account = MediaServiceAccount(provider: .suno, state: .connected,
                                          creditDetails: MediaCreditDetails(), updatedAt: now)
        queue.enqueue(MediaServiceAccount.defaults + [account], onlyIfNeeded: true, at: now)
        XCTAssertNil(queue.next())
        let due = now.addingTimeInterval(MediaRefreshQueue.interval)
        queue.enqueue([account], onlyIfNeeded: true, at: due)
        XCTAssertEqual(queue.next(), account)
        queue.finish(.suno, at: due)
        queue.enqueue([account], onlyIfNeeded: true, at: due.addingTimeInterval(5))
        XCTAssertNil(queue.next())
        queue.enqueue([account], onlyIfNeeded: false, at: due.addingTimeInterval(5))
        XCTAssertEqual(queue.next(), account)
    }

    func testSunoBillingInfoAndClerkUser() throws {
        let json = """
        {
          "plan": { "id": "premier_year_v2", "subscription_type": "premier" },
          "total_credits_left": 9462,
          "monthly_limit": 10000,
          "monthly_usage": 538,
          "period_start": "2026-03-16T00:00:00Z",
          "period_end": "2026-04-16T00:00:00Z"
        }
        """
        var obs = try XCTUnwrap(MediaServiceParser.parse(
            provider: .suno,
            urlString: "https://studio-api.prod.suno.com/api/billing/info/",
            statusCode: 200,
            data: Data(json.utf8)
        ))
        XCTAssertEqual(obs.creditsRemaining, 9462)
        XCTAssertEqual(obs.creditsTotal, 10000)
        XCTAssertEqual(obs.plan, "Premier")
        XCTAssertNotNil(obs.details.resetsAt)
        XCTAssertNil(obs.billing.renewsAt)
        XCTAssertFalse(obs.signedOut)

        let user = try XCTUnwrap(MediaServiceParser.parseClerkUser(email: "music@example.com", name: "Alex"))
        obs.merge(user)
        XCTAssertEqual(obs.accountLabel, "music@example.com")
    }

    func testRunwayFeaturesAndDirectCreditBalance() throws {
        let features = """
        {
          "permitted": { "storageGB": 500, "numPlanCredits": 2250 },
          "used": { "numPlanCredits": 1315 },
          "teams": [
            { "id": 1, "teamName": "Personal", "email": "owner@example.com", "currentPlan": null },
            { "id": 2, "teamName": "Studio", "email": "studio@example.com", "currentPlan": "unlimited-monthly", "planExpiration": "2026-12-31T00:00:00.000Z" }
          ]
        }
        """
        let obs = try XCTUnwrap(MediaServiceParser.parse(
            provider: .runway,
            urlString: "https://api.runwayml.com/v1/features",
            statusCode: 200,
            data: Data(features.utf8)
        ))
        XCTAssertEqual(obs.creditsRemaining, 935)
        XCTAssertEqual(obs.creditsTotal, 2250)
        XCTAssertEqual(obs.plan, "Unlimited")
        XCTAssertEqual(obs.accountLabel, "studio@example.com")
        XCTAssertNotNil(obs.billing.periodEnd)
        XCTAssertNil(obs.billing.renewsAt)

        let direct = #"{"creditBalance": 2450, "tier": "tier_pro"}"#
        let directObs = try XCTUnwrap(MediaServiceParser.parse(
            provider: .runway,
            urlString: "https://api.runwayml.com/v1/organization",
            statusCode: 200,
            data: Data(direct.utf8)
        ))
        XCTAssertEqual(directObs.creditsRemaining, 2450)
        XCTAssertEqual(directObs.plan, "Pro")
    }

    func testHiggsfieldNestedPayload() throws {
        let json = """
        {
          "data": {
            "email": "creator@example.com",
            "available_credits": 1840.5,
            "monthly_credits": 3000,
            "subscription": {
              "plan": "pro_monthly",
              "renews_at": "2026-12-25T12:00:00Z"
            }
          }
        }
        """
        let obs = try XCTUnwrap(MediaServiceParser.parse(
            provider: .higgsfield,
            urlString: "https://fnf.higgsfield.ai/api/v1/account",
            statusCode: 200,
            data: Data(json.utf8)
        ))
        XCTAssertEqual(obs.creditsRemaining, 1840.5)
        XCTAssertEqual(obs.creditsTotal, 3000)
        XCTAssertEqual(obs.plan, "Pro")
        XCTAssertEqual(obs.accountLabel, "creator@example.com")
        XCTAssertNotNil(obs.billing.renewsAt)
    }

    func testMurekaCreditsAndEpochExpiry() throws {
        let json = """
        {
          "data": {
            "user": { "email": "beats@example.com" },
            "credit_info": {
              "remain_credits": 620,
              "total_credits": 1200,
              "vip_type": "pro_yearly",
              "expire_time": 1800000000000
            }
          }
        }
        """
        let obs = try XCTUnwrap(MediaServiceParser.parse(
            provider: .mureka,
            urlString: "https://www.mureka.ai/api/pgc/user/profile",
            statusCode: 200,
            data: Data(json.utf8)
        ))
        XCTAssertEqual(obs.creditsRemaining, 620)
        XCTAssertEqual(obs.creditsTotal, 1200)
        XCTAssertEqual(obs.plan, "Pro")
        XCTAssertEqual(obs.accountLabel, "beats@example.com")
        XCTAssertEqual(obs.billing.endsAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testUnauthorizedSignOutAndHostFiltering() {
        let signedOut = MediaServiceParser.parse(
            provider: .suno,
            urlString: "https://studio-api.prod.suno.com/api/billing/info/",
            statusCode: 401,
            data: Data(#"{"detail":"Unauthorized"}"#.utf8)
        )
        XCTAssertEqual(signedOut?.signedOut, true)

        let foreignHost = MediaServiceParser.parse(
            provider: .suno,
            urlString: "https://evil.example.com/api/billing/info/",
            statusCode: 200,
            data: Data(#"{"total_credits_left": 999}"#.utf8)
        )
        XCTAssertNil(foreignHost)

        let negative = MediaServiceParser.parse(
            provider: .higgsfield,
            urlString: "https://higgsfield.ai/api/account",
            statusCode: 200,
            data: Data(#"{"credits": -5}"#.utf8)
        )
        XCTAssertNil(negative)
    }

    func testMediaServiceStorageRoundTripAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aiuv-media-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("media-services.json")

        var accounts = MediaServiceAccount.defaults
        accounts[0].state = .connected
        accounts[0].plan = "Pro"
        accounts[0].creditsRemaining = 500
        try MediaServiceStorage.save(accounts, to: file)

        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let loaded = MediaServiceStorage.load(from: file)
        XCTAssertEqual(loaded.count, 4)
        XCTAssertEqual(loaded.map(\.provider), [.higgsfield, .runway, .suno, .mureka])
        XCTAssertEqual(loaded[0].creditsRemaining, 500)
        XCTAssertEqual(loaded[0].plan, "Pro")
        XCTAssertEqual(loaded[1].state, .disconnected)
    }

    func testWalletUsesHundredthsAndIgnoresHiggsfieldPlanCatalogues() throws {
        var visit = MediaServiceCapture(provider: .higgsfield)
        let base = "https://fnf-api-gw.higgsfield.ai/fnf/"
        let wallet = """
        {"subscription_balance":123456,"total_credits":300000,"credits_balance":2500,
         "bonus_credits":500,"on_demand_credits":1000,"next_credit_allocation_date":"2027-01-03T10:00:00Z"}
        """
        let plan = """
        {"plan_name":"ultra","status":"active","billing_cycle":"annual","credits_per_seat":3000,
         "current_period_start":"2026-03-03T10:00:00Z","current_period_end":"2027-03-03T10:00:00Z"}
        """
        XCTAssertTrue(visit.record(url: base + "workspaces/wallet", status: 200, data: Data(wallet.utf8)))
        XCTAssertTrue(visit.record(url: base + "workspaces/subscription", status: 200, data: Data(plan.utf8)))
        for suffix in ["workspaces/notice", "subscriptions/v2/plans", "workspaces/subscription-features"] {
            XCTAssertFalse(visit.record(url: base + suffix, status: 200, data: Data(#"{"credits":3000,"plan_type":"basic"}"#.utf8)))
        }
        let obs = visit.observation
        XCTAssertEqual(obs.creditsTotal, 3000)
        XCTAssertEqual(obs.creditsRemaining, 1269.56)
        XCTAssertEqual(obs.details.planRemaining, 1234.56)
        XCTAssertEqual(obs.details.purchased, 35)
        XCTAssertEqual(obs.details.bonus, 5)
        XCTAssertEqual(obs.plan, "Ultra")
        XCTAssertEqual(obs.billing.cycle, "Annual")
        XCTAssertNotNil(obs.billing.periodStart)
        XCTAssertNotEqual(obs.billing.periodEnd, obs.details.resetsAt)
        XCTAssertNil(obs.billing.renewsAt)
        var account = MediaServiceAccount(provider: .higgsfield)
        account.apply(obs)
        XCTAssertEqual(account.formattedRemaining, "1,269.56")
        XCTAssertEqual(try XCTUnwrap(account.remainingFraction), 1234.56 / 3000, accuracy: 0.00001)
    }

    func testRunwayBillingWorkspaceWinsInAnyOrder() throws {
        let responses = [
            ("profile/features?asTeamId=1", #"{"features":{"permitted":{"numPlanCredits":125},"used":{}}}"#),
            ("profile/features?asTeamId=2", """
            {"planCreditsResetAt":"2027-02-14T20:00:00Z","features":{
               "permitted":{"numPlanCredits":2250},"used":{"numPlanCredits":1000}}}
            """),
            ("profile_for_members?asTeamId=2", #"{"user":{"gpuCredits":50.5}}"#),
            ("profile_for_members", #"{"user":{"gpuCredits":400}}"#),
            ("billing/subscription?asTeamId=2", """
            {"subscription":{"plan":"creators-monthly","status":"cancelled",
                "nextChargeAt":"2027-02-14T20:00:00Z","cancelAt":"2027-02-14T20:00:00Z",
                "usageRefreshAt":"2027-02-14T00:00:00Z"}}
            """)
        ]
        for order in [responses, Array(responses.reversed())] {
            var visit = MediaServiceCapture(provider: .runway)
            for (path, body) in order {
                visit.record(url: "https://api.runwayml.com/v1/" + path, status: 200, data: Data(body.utf8))
            }
            let obs = visit.observation
            XCTAssertEqual(obs.creditsTotal, 2250)
            XCTAssertEqual(obs.creditsRemaining, 1300)
            XCTAssertEqual(obs.details.planRemaining, 1250)
            XCTAssertEqual(obs.details.purchased, 50)
            XCTAssertEqual(obs.plan, "Creators")
            XCTAssertEqual(obs.billing.cycle, "Monthly")
            XCTAssertEqual(obs.billing.status, .cancelled)
            XCTAssertNotNil(obs.billing.endsAt)
            XCTAssertEqual(obs.billing.endsAt, obs.details.resetsAt)
            XCTAssertNil(obs.billing.renewsAt)
        }
    }

    func testMissingOrInvalidRunwayUsageDoesNotInventBalance() throws {
        let url = "https://api.runwayml.com/v1/profile/features"
        for payload in [
            #"{"features":{"permitted":{"numPlanCredits":300}}}"#,
            #"{"features":{"permitted":{"numPlanCredits":300},"used":{"numPlanCredits":false}}}"#
        ] {
            let parsed = try XCTUnwrap(MediaServiceParser.parse(provider: .runway, urlString: url, statusCode: 200, data: Data(payload.utf8)))
            XCTAssertNil(parsed.creditsRemaining)
            XCTAssertEqual(parsed.creditsTotal, 300)
        }
        let reset = #"{"planCreditsResetAt":"2027-01-02T00:00:00Z"}"#
        let parsed = MediaServiceParser.parse(provider: .runway, urlString: url, statusCode: 200, data: Data(reset.utf8))
        XCTAssertNotNil(parsed?.details.resetsAt)
    }

    func testSunoAnnualRenewalIsIndependentOfMonthlyCreditsAndCancellation() throws {
        let json = """
        {"plan":{"name":"Premier Plan","visuals_credits":500},"total_credits_left":9000,"credits":200,
         "period":"year","monthly_usage":1200,"monthly_limit":10000,"visuals_credits_left":250,
         "spin_credits":{"credits_used":20,"credits_limit":500},"is_active":true,
         "download_usage":{"current_period_downloads_used":15,"current_period_downloads_limit":60},
         "period_end":"2027-01-23T00:00:00Z","renews_on":"2027-12-23T00:00:00Z","cancel_on":null}
        """
        func parse(_ body: String) throws -> MediaServiceObservation {
            try XCTUnwrap(MediaServiceParser.parse(provider: .suno, urlString: "https://suno.com/a/api/billing/info/",
                                                  statusCode: 200, data: Data(body.utf8)))
        }
        let active = try parse(json)
        XCTAssertEqual(active.billing.cycle, "Annual")
        XCTAssertNotNil(active.billing.renewsAt)
        XCTAssertNotEqual(active.billing.renewsAt, active.details.resetsAt)
        XCTAssertEqual(active.creditsRemaining, 9000)
        XCTAssertEqual(active.details.planRemaining, 8800)
        XCTAssertEqual(active.details.purchased, 200)
        XCTAssertEqual(active.details.additionalLimits?.map(\.remaining), [250, 480, 45])
        let cancelled = try parse(json.replacingOccurrences(of: "null", with: #""2027-12-23T00:00:00Z""#))
        XCTAssertNil(cancelled.billing.renewsAt)
        XCTAssertEqual(cancelled.billing.status, .cancelled)
        XCTAssertEqual(cancelled.billing.endsAt, active.billing.renewsAt)
    }

    func testMurekaUsesActiveSubscriptionAndMonthlyGoldInsteadOfPastProducts() throws {
        let responses = [
            ("pgc/profile", #"{"data":{"user":{"vip_name":"Premier","vip_period_name":"month","cancel_at_period_end":true,"vip_end":1900000000}}}"#),
            ("user/account", #"{"data":{"gold":6000,"monthly_reset_gold":5100,"monthly_reset_total":8000,"purchased_gold":900}}"#),
            ("payment/subscription/status", """
            {"data":{"items":[{"product":{"in_effect":0,"sub_renew_time":1750000000}},
               {"period_start":1897408000,"sub_end":"1900000000000","product":{"in_effect":1,
               "sub_state":4,"period_name":"month","sub_renew_time":1900000000}}]}}
            """)
        ]
        for order in [responses, Array(responses.reversed())] {
            var visit = MediaServiceCapture(provider: .mureka)
            for (path, body) in order {
                visit.record(url: "https://www.mureka.ai/api/" + path, status: 200, data: Data(body.utf8))
            }
            let obs = visit.observation
            XCTAssertEqual(obs.plan, "Premier")
            XCTAssertEqual(obs.creditsRemaining, 6000)
            XCTAssertEqual(obs.creditsUnit, "Gold")
            XCTAssertEqual(obs.creditsTotal, 8000)
            XCTAssertEqual(obs.details.planRemaining, 5100)
            XCTAssertEqual(obs.billing.status, .cancelled)
            XCTAssertEqual(obs.billing.periodStart, Date(timeIntervalSince1970: 1_897_408_000))
            XCTAssertEqual(obs.billing.endsAt, Date(timeIntervalSince1970: 1_900_000_000))
            XCTAssertNil(obs.billing.renewsAt)
            XCTAssertNil(obs.details.resetsAt)
        }
    }

    func testNewConnectionsShareAProfileAndLegacyConnectionsSurvive() throws {
        let shared = MediaServiceProvider.sharedDataStoreID
        for provider in MediaServiceProvider.allCases {
            let legacy = Data(#"{"state":"connected","provider":"\#(provider.rawValue)","creditsRemaining":75,"renewsAt":1800000000}"#.utf8)
            var account = try JSONDecoder().decode(MediaServiceAccount.self, from: legacy)
            XCTAssertEqual(account.sessionID, provider.dataStoreID)
            XCTAssertTrue(account.isStale())
            XCTAssertNil(account.billing?.renewsAt)
            account.apply(MediaServiceObservation(creditsRemaining: 10))
            XCTAssertEqual(account.sessionID, provider.dataStoreID)
            account.apply(MediaServiceObservation(signedOut: true))
            XCTAssertEqual(account.sessionID, shared)
            account.apply(MediaServiceObservation(plan: "Pro", creditsRemaining: 12))
            let restored = try JSONDecoder().decode(MediaServiceAccount.self, from: JSONEncoder().encode(account))
            XCTAssertEqual(restored.sessionID, shared)
            XCTAssertEqual(MediaServiceAccount(provider: provider).sessionID, shared)
            XCTAssertFalse(provider.matchesHost("accounts.google.com"))
            XCTAssertFalse(provider.matchesHost(provider.domain + ".example.org"))
        }
    }

    func testPartialRefreshDoesNotReviveAnExpiredOrPreviousBalance() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var account = MediaServiceAccount(provider: .runway)
        var initial = MediaServiceObservation(plan: "Pro", creditsRemaining: 15, creditsTotal: 50)
        initial.details.resetsAt = now.addingTimeInterval(60)
        account.apply(initial, now: now)
        XCTAssertFalse(account.isStale(at: now))
        XCTAssertTrue(account.isStale(at: now.addingTimeInterval(60)))
        account.apply(MediaServiceObservation(plan: "Pro"), now: now.addingTimeInterval(90))
        XCTAssertNil(account.creditsRemaining)
        XCTAssertNil(account.creditsTotal)
        XCTAssertNil(account.remainingFraction)
        XCTAssertNil(account.creditDetails?.resetsAt)
        XCTAssertNotNil(account.issue)
    }

    func testCaptureNeverBorrowsAnotherWorkspaceOrAccountsCredits() {
        var visit = MediaServiceCapture(provider: .runway)
        let base = "https://api.runwayml.com/v1/"
        visit.record(url: base + "profile/features", status: 200,
                     data: Data(#"{"features":{"permitted":{"numPlanCredits":125},"used":{}}}"#.utf8))
        XCTAssertEqual(visit.observation.creditsRemaining, 125)
        visit.record(url: base + "billing/subscription?asTeamId=3", status: 200,
                     data: Data(#"{"subscription":{"plan":"pro-monthly","status":"active"}}"#.utf8))
        XCTAssertNil(visit.observation.creditsRemaining)
        visit.recordAccountResponse(MediaServiceObservation(accountLabel: "first@example.com"))
        visit.recordAccountResponse(MediaServiceObservation(accountLabel: "second@example.com"))
        XCTAssertNil(visit.observation.plan)
        XCTAssertEqual(visit.observation.accountLabel, "second@example.com")
    }

    func testMissingAndExpiredWalletDataIsUnknown() {
        let wallet = "https://fnf-api-gw.higgsfield.ai/fnf/workspaces/wallet"
        XCTAssertNil(MediaServiceParser.parse(provider: .higgsfield, urlString: wallet, statusCode: 200, data: Data("{}".utf8)))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var account = MediaServiceAccount(provider: .suno)
        var obs = MediaServiceObservation(creditsRemaining: 150)
        obs.details.resetsAt = now.addingTimeInterval(-15)
        account.apply(obs, now: now)
        XCTAssertTrue(account.isStale(at: now))
    }

    func testOnlyCurrentMurekaProductCanProvideThePlan() {
        let url = "https://www.mureka.ai/api/payment/products"
        let products = """
        {"data":{"list":[{"level_name":"basic","in_effect":0},
                         {"level_name":"pro","period_name":"year","in_effect":1,"sub_renew_time":1900000000}]}}
        """
        let obs = MediaServiceParser.parse(provider: .mureka, urlString: url, statusCode: 200, data: Data(products.utf8))
        XCTAssertEqual(obs?.plan, "Premier")
        XCTAssertEqual(obs?.billing.cycle, "Annual")
        XCTAssertEqual(obs?.billing.renewsAt, Date(timeIntervalSince1970: 1_900_000_000))
        let inactive = products.replacingOccurrences(of: #""in_effect":1"#, with: #""in_effect":0"#)
        XCTAssertNil(MediaServiceParser.parse(provider: .mureka, urlString: url, statusCode: 200, data: Data(inactive.utf8)))
    }
}
