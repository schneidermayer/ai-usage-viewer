import Foundation
import JavaScriptCore
import XCTest
@testable import CodexUsageViewerCore

/// Exercise the production script and Swift receiver without starting WebKit or a network session.
final class MediaServiceCaptureScriptTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func messages(_ provider: MediaServiceProvider, host: String? = nil, script: String) throws -> [[String: Any]] {
        let js = try XCTUnwrap(JSContext())
        js.exceptionHandler = { _, exception in XCTFail(exception?.toString() ?? "JavaScript failed") }
        js.evaluateScript("""
        var window = this, document = {scripts: []}, events = {}, messages = [];
        var location = {protocol: 'https:', hostname: '\(host ?? provider.domain)'};
        var webkit = {messageHandlers: {usageCapture: {postMessage: m => messages.push(m)}}};
        function setInterval() {}
        function addEventListener(name, callback) { events[name] = callback; }
        class URL {
          constructor(raw) {
            const [base, query] = raw.split('?');
            this.protocol = raw.split('/')[0];
            this.hostname = raw.split('/')[2];
            this.origin = this.protocol + '//' + this.hostname;
            this.pathname = base.slice(this.origin.length);
            this.searchParams = {get: key => (query || '').split('&').find(q => q.startsWith(key + '='))?.split('=')[1]};
          }
        }
        class XMLHttpRequest {
          addEventListener(name, callback) { this.callback = callback; }
          send() { this.callback(); }
        }
        function xhr(responseURL, response, status = 200) {
          Object.assign(new XMLHttpRequest(), {responseURL, response, status, responseType:'json'}).send();
        }
        function fetch(url, data) {
          return Promise.resolve({url, ok: true, status: 200, clone: () => ({json: () => Promise.resolve(data)})});
        }
        """)
        js.evaluateScript(MediaServiceCaptureScript.source(for: provider))
        js.evaluateScript(script)
        return try XCTUnwrap(js.objectForKeyedSubscript("messages")?.toArray() as? [[String: Any]])
    }

    private func sunoPage(viewer: String = #"{"userId":"member","sessionStatus":"user"}"#,
                          sessionViewer: String = "props.serverViewerIdentity",
                          timestamp: Int64 = 1_799_999_998_000) -> String {
        #"""
        const props = {serverViewerIdentity:{sessionStatus:'user',userId:'member',impersonating:false},
                       serverSession:'$@8b',serverBillingInfo:'$@8c'};
        const seed = {viewer:\#(viewer),readAt:\#(timestamp),
                      data:{total_credits_left:0,monthly_limit:10000,plan:{name:'Premier',other:'omit'}}};
        const session = {viewer:\#(sessionViewer),private:'omit'};
        const stream = 'a:' + JSON.stringify(['$',props]) + '\n8b:' + JSON.stringify(session) + '\n8c:' + JSON.stringify(seed) + '\n';
        document.scripts = [stream.slice(0,40),stream.slice(40)].map(part => ({
          textContent: 'self.__next_f.push(' + JSON.stringify([1,part]) + ')'
        }));
        events.DOMContentLoaded();
        """#
    }

    func testSunoServerBillingWithoutFetchCanBeSavedAndLiveBillingWins() throws {
        for viewer in [#"{"userId":"member","sessionStatus":"user"}"#, #""$a:1:serverViewerIdentity""#, #""$8b:viewer""#] {
            let payloads = try messages(.suno, script: sunoPage(viewer: viewer) + """
            \nfetch('https://suno.com/a/api/billing/info/?fresh=true', {total_credits_left:7});
            """)
            XCTAssertEqual(payloads.count, 2)
            let initial = try XCTUnwrap(payloads.first)
            XCTAssertFalse(String(describing: initial).contains("omit"))
            XCTAssertFalse(String(describing: initial).contains("member"))
            var capture = MediaServiceCapture(provider: .suno)
            XCTAssertTrue(capture.receivePayload(initial, now: now))
            XCTAssertTrue(capture.observation.hasUsageData)
            var account = MediaServiceAccount(provider: .suno)
            account.apply(capture.observation, interactive: true, now: now)
            XCTAssertTrue(account.isConnected)
            XCTAssertEqual(account.creditsRemaining, 0)
            XCTAssertEqual(account.plan, "Premier")
            XCTAssertEqual(account.updatedAt, now.addingTimeInterval(-2))
            XCTAssertTrue(capture.receivePayload(try XCTUnwrap(payloads.last), now: now))
            XCTAssertEqual(capture.observation.creditsRemaining, 7)
            XCTAssertNil(capture.observation.readAt)
            XCTAssertFalse(capture.receivePayload(initial, now: now))
        }
    }

    func testSunoOnlyAcceptsTheReferencedSignedInViewer() throws {
        let ref = #""$8b:viewer""#
        for sessionViewer in [
            "null", "{userId:'other',sessionStatus:'user'}",
            "{userId:'member',sessionStatus:'guest'}", "{...props.serverViewerIdentity,impersonating:true}"
        ] {
            XCTAssertTrue(try messages(.suno, script: sunoPage(viewer: ref, sessionViewer: sessionViewer)).isEmpty)
        }
        let wrongSession = sunoPage(viewer: ref).replacingOccurrences(of: "$@8b", with: "$@8d")
        XCTAssertTrue(try messages(.suno, script: wrongSession).isEmpty)
        XCTAssertTrue(try messages(.suno, script: sunoPage(viewer: #""$8b:private""#)).isEmpty)
        XCTAssertTrue(try messages(.suno, script: sunoPage(viewer: #""$a:0:serverViewerIdentity""#)).isEmpty)
    }

    func testSunoRejectsForeignStaleAndSignedOutPageBalances() throws {
        XCTAssertTrue(try messages(.suno, script: sunoPage(viewer: #"{"userId":"other","sessionStatus":"user"}"#)).isEmpty)
        XCTAssertTrue(try messages(.suno, script: sunoPage(viewer: "null")).isEmpty)
        for t: Int64 in [1_799_999_399_000, 1_800_000_061_000] {
            var capture = MediaServiceCapture(provider: .suno)
            let payload = try XCTUnwrap(messages(.suno, script: sunoPage(timestamp: t)).first)
            XCTAssertFalse(capture.receivePayload(payload, now: now))
        }
        var capture = MediaServiceCapture(provider: .suno)
        let payload = try XCTUnwrap(messages(.suno, script: sunoPage()).first)
        capture.receivePayload(["signedOut":true])
        XCTAssertFalse(capture.receivePayload(payload, now: now))
        XCTAssertFalse(capture.observation.hasUsageData)
        var wrongProvider = MediaServiceCapture(provider: .mureka)
        XCTAssertFalse(wrongProvider.receivePayload(payload, now: now))
    }

    func testSunoSignOutInvalidatesTheServerBalanceEvenWithoutAnEmail() throws {
        let signedOut = "window.Clerk = {loaded:true, user:null};"
        XCTAssertTrue(try messages(.suno, script: signedOut + sunoPage()).isEmpty)
        let events = try messages(.suno, script: sunoPage() + "\n" + signedOut + " events.load();")
        var capture = MediaServiceCapture(provider: .suno)
        XCTAssertEqual(events.count, 2)
        for event in events { capture.receivePayload(event, now: now) }
        XCTAssertFalse(capture.observation.hasUsageData)
        XCTAssertTrue(capture.observation.signedOut)
    }

    func testOnlyTrustedUsageEndpointsAndSelectedTeamFieldsReachSwift() throws {
        let script = """
        xhr('https://api.runwayml.com/v1/features/?asTeamId=2&extra=omit', {
          id: 987, teams: [{id:1,currentPlan:'free'}, {id:2,currentPlan:'pro',teamName:'Studio',other:'omit'}],
          creditBalance: 0
        });
        xhr('https://api.runwayml.com.invalid/v1/features', {creditBalance: 100});
        xhr('https://api.runwayml.com/v1/plans', {creditBalance: 200});
        """
        XCTAssertTrue(try messages(.runway, host: "invalid.example", script: "if (window.__aiuvInstalled) throw Error('Unexpected capture')").isEmpty)
        let payloads = try messages(.runway, script: script)
        XCTAssertEqual(payloads.count, 1)
        let payload = try XCTUnwrap(payloads.first)
        XCTAssertFalse(String(describing: payload).contains("omit"))
        XCTAssertFalse(String(describing: payload).contains("987"))
        var capture = MediaServiceCapture(provider: .runway)
        XCTAssertTrue(capture.receivePayload(payload))
        XCTAssertEqual(capture.observation.plan, "Pro")
        XCTAssertEqual(capture.observation.accountLabel, "Studio")
        XCTAssertEqual(capture.observation.creditsRemaining, 0)
    }

    func testHiggsfieldWorkspaceSurvivesFiltering() throws {
        let payloads = try messages(.higgsfield, script: """
        xhr('https://higgsfield.ai/workspaces/wallet',{workspace_id:'one',subscription_balance:400});
        xhr('https://higgsfield.ai/workspaces/subscription',{workspace_id:'two',plan_name:'ultra'});
        """)
        var capture = MediaServiceCapture(provider: .higgsfield)
        for payload in payloads { capture.receivePayload(payload) }
        XCTAssertEqual(capture.observation.plan, "Ultra")
        XCTAssertNil(capture.observation.creditsRemaining)
    }

    func testMurekaAliasFieldsAndErrorEnvelopeSurviveFiltering() throws {
        let payloads = try messages(.mureka, script: """
        xhr('https://www.mureka.ai/api/payment/subscription/status',{code:200,data:{items:[
          {product_info:{levelName:'basic',periodName:'year',stripeInfo:{inEffect:1,subRenewTime:1900000000}}}
        ]}});
        xhr('https://www.mureka.ai/api/user/account',{code:0,data:{gold:0}});
        xhr('https://www.mureka.ai/api/user/account',{code:403,data:{gold:750}});
        """)
        var capture = MediaServiceCapture(provider: .mureka)
        for payload in payloads { capture.receivePayload(payload) }
        XCTAssertEqual(capture.observation.creditsRemaining, 0)
        XCTAssertEqual(capture.observation.plan, "Pro")
        XCTAssertEqual(capture.observation.billing.cycle, "Annual")
        XCTAssertEqual(capture.observation.billing.renewsAt, Date(timeIntervalSince1970:1_900_000_000))
    }

    func testFailedRefreshAndSignOutInvalidateCurrentUsage() {
        for (provider, path, body) in [
            (MediaServiceProvider.suno, "/api/billing/info", #"{"total_credits_left":0}"#),
            (.higgsfield, "/workspaces/wallet", #"{"subscription_balance":50}"#),
            (.runway, "/features", #"{"creditBalance":25}"#),
            (.mureka, "/api/user/account", #"{"gold":100}"#)
        ] {
            let url = "https://" + provider.domain + path
            var capture = MediaServiceCapture(provider: provider)
            var account = MediaServiceAccount(provider: provider)
            XCTAssertTrue(capture.record(url: url, status: 200, data: Data(body.utf8)))
            account.apply(capture.observation, now: now)
            XCTAssertFalse(account.isStale(at: now))
            account.apply(.init(), now: now.addingTimeInterval(1))
            XCTAssertTrue(account.isStale(at: now.addingTimeInterval(2)))
            XCTAssertEqual(account.updatedAt, now)
            XCTAssertTrue(capture.record(url: url, status: 401, data: Data()))
            XCTAssertTrue(capture.observation.signedOut)
            XCTAssertFalse(capture.observation.hasUsageData)
            XCTAssertNil(capture.observation.creditsRemaining)
        }
    }
}
