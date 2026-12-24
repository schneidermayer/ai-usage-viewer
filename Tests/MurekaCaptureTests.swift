import Foundation
import XCTest
@testable import CodexUsageViewerCore

final class MurekaCaptureTests: XCTestCase {
    private let base = "https://www.mureka.ai/api/"

    private func parse(_ path: String, _ payload: String) -> MediaServiceObservation? {
        MediaServiceParser.parse(provider: .mureka, urlString: base + path, statusCode: 200, data: Data(payload.utf8))
    }

    func testFailedEnvelopesCannotSupplyUsage() {
        for code in ["401", "500", "false", "null", #""failed""#] {
            XCTAssertNil(parse("user/account", #"{"code":\#(code),"data":{"gold":70}}"#))
        }
        for code in ["0", "200", #""200""#] {
            let wallet = parse("user/account", #"{"code":\#(code),"data":{"gold":0}}"#)
            XCTAssertEqual(wallet?.creditsRemaining, 0)
        }
    }

    func testPaymentProfileReportsPeriodWithoutClaimingRenewal() throws {
        let payload = #"{"code":200,"data":{"credits":50,"user":{"vip_level_name":"pro","vipEnd":1900000000000}}}"#
        let profile = try XCTUnwrap(parse("user/profile", payload))
        XCTAssertEqual(profile.plan, "Premier")
        XCTAssertNil(profile.creditsRemaining)
        XCTAssertEqual(profile.billing.periodEnd, Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertNil(profile.billing.renewsAt)
        XCTAssertNil(parse("public/user/profile", payload))
    }

    func testProductAndSubscriptionAliasesRespectCancellationInEitherOrder() {
        let events = [
            ("payment/products", """
            {"code":0,"data":{"list":[{"inEffect":1,"levelName":"basic","periodName":"year","subRenewTime":1900000000}]}}
            """),
            ("payment/subscription/status", """
            {"code":200,"data":{"items":[{"subEnd":1900000000,"product_info":{"in_effect":1,"subState":4}}]}}
            """)
        ]
        let product = parse(events[0].0, events[0].1)
        XCTAssertEqual(product?.billing.renewsAt, Date(timeIntervalSince1970: 1_900_000_000))
        for order in [events, Array(events.reversed())] {
            var visit = MediaServiceCapture(provider: .mureka)
            for (endpoint, payload) in order {
                XCTAssertTrue(visit.record(url: base + endpoint, status: 200, data: Data(payload.utf8)))
            }
            let observation = visit.observation
            XCTAssertEqual(observation.plan, "Pro")
            XCTAssertEqual(observation.billing.cycle, "Annual")
            XCTAssertEqual(observation.billing.status, .cancelled)
            XCTAssertEqual(observation.billing.endsAt, Date(timeIntervalSince1970: 1_900_000_000))
            XCTAssertNil(observation.billing.renewsAt)
        }
    }

    func testCatalogRequiresOneActiveProductAndUnambiguousRenewal() {
        let valid = #"{"levelName":"pro","paypalInfo":{"inEffect":1,"subRenewTime":1900000000}}"#
        let inactive = #"{"level_name":"basic","in_effect":0,"stripe_info":{"in_effect":1,"sub_renew_time":1800000000}}"#
        func products(_ list: String) -> MediaServiceObservation? {
            parse("payment/products", #"{"data":{"list":[\#(list)]}}"#)
        }
        XCTAssertNil(products(inactive))
        XCTAssertNil(products("\(valid),\(valid)"))
        let current = products("\(inactive),\(valid)")
        XCTAssertEqual(current?.plan, "Premier")
        XCTAssertEqual(current?.billing.renewsAt, Date(timeIntervalSince1970: 1_900_000_000))
        let ambiguous = products("""
        {"inEffect":1,"levelName":"basic","stripeInfo":{"inEffect":1,"subRenewTime":1800000000},
         "paypal_info":{"in_effect":1,"sub_renew_time":1900000000}}
        """)
        XCTAssertEqual(ambiguous?.plan, "Pro")
        XCTAssertNil(ambiguous?.billing.renewsAt)
    }
}
