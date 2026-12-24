import Foundation
import XCTest
@testable import CodexUsageViewerCore

final class RunwayCaptureTests: XCTestCase {
    private let base = "https://api.runwayml.com/v1/"
    private let first = #"{"features":{"permitted":{"numPlanCredits":125},"used":{}}}"#
    private let second = #"{"features":{"permitted":{"numPlanCredits":2250},"used":{"numPlanCredits":1000}}}"#
    private let subscription = #"{"subscription":{"plan":"creators-monthly","status":"active"}}"#

    func testScopedNullSubscriptionSelectsTheFreeWorkspaceInEitherOrder() {
        let responses = [
            ("profile/features?asTeamId=1", first),
            ("profile/features?asTeamId=2", second),
            ("billing/subscription/?asTeamId=1", #"{"subscription":null}"#)
        ]
        for order in [responses, Array(responses.reversed())] {
            var capture = MediaServiceCapture(provider: .runway)
            for (endpoint, body) in order {
                XCTAssertTrue(capture.record(url: base + endpoint, status: 200, data: Data(body.utf8)))
            }
            XCTAssertEqual(capture.observation.creditsRemaining, 125)
            XCTAssertNil(capture.observation.plan)
        }
    }

    func testOnlyExplicitScopedNullCanSelectAWorkspaceWithoutBillingData() {
        var capture = MediaServiceCapture(provider: .runway)
        let endpoint = base + "billing/subscription?asTeamId=2"
        XCTAssertFalse(capture.record(url: endpoint, status: 200, data: Data("{}".utf8)))
        XCTAssertFalse(capture.record(url: endpoint, status: 500, data: Data(#"{"subscription":null}"#.utf8)))
        XCTAssertTrue(capture.record(url: endpoint, status: 200, data: Data(subscription.utf8)))
        XCTAssertTrue(capture.record(url: endpoint, status: 200, data: Data(#"{"subscription":null}"#.utf8)))
        XCTAssertFalse(capture.observation.hasUsageData)
        capture.record(url: base + "profile/features?asTeamId=1", status: 200, data: Data(first.utf8))
        XCTAssertNil(capture.observation.creditsRemaining)
    }

    func testScopedPlanAndProfileIdentityStayWithTheSelectedTeam() {
        let features = """
        {"permitted":{"numPlanCredits":125},"used":{},"teams":[
          {"id":1,"email":"team@example.com","currentPlan":"free"},
          {"id":2,"email":"other@example.com","currentPlan":"pro-monthly"}]}
        """
        var capture = MediaServiceCapture(provider: .runway)
        capture.record(url: base + "profile/features?asTeamId=1", status: 200, data: Data(features.utf8))
        XCTAssertEqual(capture.observation.plan, "Free")
        XCTAssertEqual(capture.observation.accountLabel, "team@example.com")
        capture.record(url: base + "profile/", status: 200, data: Data(#"{"email":"owner@example.com"}"#.utf8))
        XCTAssertEqual(capture.observation.accountLabel, "owner@example.com")
        capture.record(url: base + "billing/subscription/?asTeamId=1", status: 200, data: Data(subscription.utf8))
        capture.record(url: base + "profile/features?asTeamId=1", status: 200, data: Data(features.utf8))
        XCTAssertEqual(capture.observation.plan, "Creators")
        XCTAssertEqual(capture.observation.creditsRemaining, 125)
    }

    func testScopedFeaturesNeverBorrowTheOnlyPaidTeamPlan() {
        let features = #"{"creditBalance":0,"teams":[{"id":2,"teamName":"Studio","currentPlan":"pro"}]}"#
        var capture = MediaServiceCapture(provider: .runway)
        capture.record(url: base + "features?asTeamId=1", status: 200, data: Data(features.utf8))
        XCTAssertEqual(capture.observation.creditsRemaining, 0)
        XCTAssertNil(capture.observation.plan)
        XCTAssertNil(capture.observation.accountLabel)
    }

    func testAuthorizationFailuresInvalidateOnlyTheirWorkspace() {
        var capture = MediaServiceCapture(provider: .runway)
        capture.record(url: base + "profile/features", status: 200, data: Data(first.utf8))
        capture.record(url: base + "profile/features?asTeamId=3", status: 401, data: Data())
        XCTAssertEqual(capture.observation.creditsRemaining, 125)
        XCTAssertFalse(capture.observation.signedOut)
        let endpoint = base + "profile/features?asTeamId=2"
        capture.record(url: endpoint, status: 200, data: Data(second.utf8))
        capture.record(url: base + "billing/subscription?asTeamId=2", status: 200, data: Data(subscription.utf8))
        capture.record(url: base + "billing/subscription?asTeamId=1", status: 401, data: Data())
        capture.record(url: base + "profile/?asTeamId=1", status: 401, data: Data())
        capture.record(url: base + "billing/subscription?asTeamId=3", status: 403, data: Data())
        XCTAssertEqual(capture.observation.creditsRemaining, 1250)
        XCTAssertFalse(capture.observation.signedOut)
        capture.record(url: endpoint, status: 401, data: Data())
        XCTAssertTrue(capture.observation.signedOut)
        XCTAssertFalse(capture.observation.hasUsageData)
        capture.record(url: endpoint, status: 200, data: Data(first.utf8))
        XCTAssertFalse(capture.observation.signedOut)
        XCTAssertEqual(capture.observation.creditsRemaining, 125)
        XCTAssertNil(capture.observation.plan)
        capture.record(url: base + "profile/", status: 401, data: Data())
        XCTAssertTrue(capture.observation.signedOut)
        XCTAssertFalse(capture.observation.hasUsageData)
    }

    func testAmbiguousTeamsDoNotUseWhicheverResponseArrivedLast() {
        var capture = MediaServiceCapture(provider: .runway)
        capture.record(url: base + "profile/features?asTeamId=1", status: 200, data: Data(first.utf8))
        capture.record(url: base + "profile/features?asTeamId=2", status: 200, data: Data(second.utf8))
        XCTAssertFalse(capture.observation.hasUsageData)
        for id in [1, 2] {
            capture.record(url: base + "billing/subscription?asTeamId=\(id)", status: 200, data: Data(subscription.utf8))
        }
        XCTAssertFalse(capture.observation.hasUsageData)
    }
}
