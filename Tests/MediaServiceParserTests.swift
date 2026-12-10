import Foundation
import XCTest
@testable import CodexUsageViewerCore

final class MediaServiceParserTests: XCTestCase {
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
        XCTAssertNotNil(obs.renewsAt)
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
        XCTAssertNotNil(obs.renewsAt)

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
        XCTAssertNotNil(obs.renewsAt)
    }

    func testMurekaCreditsAndEpochRenewal() throws {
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
        XCTAssertEqual(obs.renewsAt, Date(timeIntervalSince1970: 1_800_000_000))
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
}
