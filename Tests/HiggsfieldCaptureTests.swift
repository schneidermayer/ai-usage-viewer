import Foundation
import XCTest
@testable import CodexUsageViewerCore

final class HiggsfieldCaptureTests: XCTestCase {
    private let wallet = "https://fnf-api-gw.higgsfield.ai/fnf/workspaces/wallet"
    private let subscription = "https://fnf-api-gw.higgsfield.ai/fnf/workspaces/subscription"
    private let account = "https://fnf.higgsfield.ai/api/v1/account"
    private let walletA = Data(#"{"workspace_id":"A","subscription_balance":50000,"credits_balance":2500,"bonus_credits":500,"total_credits":100000}"#.utf8)
    private let planB = Data(#"{"workspace_id":"B","plan_name":"basic","status":"active"}"#.utf8)

    func testSwitchingWorkspacesNeverPairsAnOldWalletWithAnotherPlan() {
        for walletFirst in [true, false] {
            var visit = MediaServiceCapture(provider: .higgsfield)
            visit.recordAccountResponse(.init(accountLabel: "member@example.com"))
            visit.record(url: wallet, status: 200, data: walletA)
            visit.record(url: subscription, status: 200,
                         data: Data(#"{"workspace_id":"A","plan_name":"ultra","status":"cancelled"}"#.utf8))
            let walletB = Data(#"{"data":{"workspace_id":"B","subscription_balance":3600}}"#.utf8)
            if walletFirst {
                visit.record(url: wallet, status: 200, data: walletB)
                XCTAssertNil(visit.observation.plan)
                XCTAssertNil(visit.observation.billing.status)
                visit.record(url: subscription, status: 200, data: planB)
            } else {
                visit.record(url: subscription, status: 200, data: planB)
                XCTAssertNil(visit.observation.creditsRemaining)
                visit.record(url: wallet, status: 200, data: walletB)
            }
            let result = visit.observation
            XCTAssertEqual(result.accountLabel, "member@example.com")
            XCTAssertEqual(result.plan, "Basic")
            XCTAssertEqual(result.billing.status, .active)
            XCTAssertEqual(result.creditsRemaining, 36)
            XCTAssertNil(result.creditsTotal)
            XCTAssertNil(result.details.purchased)
            XCTAssertNil(result.details.bonus)
            XCTAssertNil(result.higgsfieldWorkspaceID)
        }
    }

    func testLatestWalletReplacesMissingFieldsAndUnscopedAccountDoesNotOverrideIt() {
        var visit = MediaServiceCapture(provider: .higgsfield)
        let fallback = Data(#"{"email":"member@example.com","available_credits":999,"plan":"ultra"}"#.utf8)
        visit.record(url: account, status: 200, data: fallback)
        XCTAssertEqual(visit.observation.creditsRemaining, 999)
        visit.record(url: wallet, status: 200, data: walletA)
        XCTAssertEqual(visit.observation.creditsRemaining, 525)
        XCTAssertNil(visit.observation.plan)
        visit.record(url: wallet, status: 200, data: Data(#"{"workspace_id":"A","subscription_balance":0}"#.utf8))
        visit.record(url: account, status: 200, data: fallback)
        XCTAssertEqual(visit.observation.creditsRemaining, 0)
        XCTAssertNil(visit.observation.details.purchased)
        XCTAssertNil(visit.observation.creditsTotal)
        XCTAssertNil(visit.observation.plan)
        visit.record(url: subscription, status: 200, data: Data(#"{"plan":"ultra"}"#.utf8))
        XCTAssertNil(visit.observation.creditsRemaining)
    }

    func testForbiddenWalletDropsCreditsAndRetainsIdentityAndPlan() {
        var visit = MediaServiceCapture(provider: .higgsfield)
        visit.record(url: subscription, status: 200, data: planB)
        visit.record(url: wallet, status: 200, data: Data(#"{"workspace_id":"B","subscription_balance":2500}"#.utf8))
        visit.recordAccountResponse(.init(accountLabel: "member@example.com"))
        for invalid in ["https://example.com/workspaces/wallet", wallet + "/details", "http://higgsfield.ai/workspaces/wallet"] {
            XCTAssertFalse(visit.record(url: invalid, status: 403, data: Data()))
            XCTAssertEqual(visit.observation.creditsRemaining, 25)
        }
        XCTAssertTrue(visit.record(url: "https://higgsfield.ai/workspaces/wallet/", status: 403, data: Data()))
        visit.record(url: account, status: 200, data: Data(#"{"available_credits":999}"#.utf8))
        XCTAssertFalse(visit.observation.signedOut)
        XCTAssertNil(visit.observation.creditsRemaining)
        XCTAssertEqual(visit.observation.plan, "Basic")
        XCTAssertEqual(visit.observation.accountLabel, "member@example.com")
        visit.record(url: wallet, status: 401, data: Data())
        XCTAssertTrue(visit.observation.signedOut)
        XCTAssertFalse(visit.observation.hasUsageData)
    }

    func testMissingWalletDataCannotReviveAnOlderBalance() {
        var visit = MediaServiceCapture(provider: .higgsfield)
        visit.record(url: wallet, status: 200, data: walletA)
        visit.record(url: wallet, status: 200, data: Data("{}".utf8))
        XCTAssertFalse(visit.observation.hasUsageData)
        visit.record(url: wallet, status: 200, data: Data(#"{"workspace_id":1,"subscription_balance":50}"#.utf8))
        XCTAssertEqual(visit.observation.creditsRemaining, 0.5)
        visit.record(url: subscription, status: 200, data: Data(#"{"subscription":{"workspace_id":2,"plan":"pro"}}"#.utf8))
        XCTAssertNil(visit.observation.creditsRemaining)
        XCTAssertEqual(visit.observation.plan, "Pro")
    }
}
