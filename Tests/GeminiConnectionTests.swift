import Foundation
import Security
import XCTest
@testable import CodexUsageViewerCore

@MainActor
final class GeminiConnectionTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let executable: URL
        var root: URL { base.appendingPathComponent("app/GeminiAccounts") }
        @MainActor func connection(loginTimeout: TimeInterval = 2) -> GeminiConnection {
            GeminiConnection(accountID: "account-1", executableURL: executable, accountRoot: root,
                             requestTimeout: 5, loginTimeout: loginTimeout,
                             keychainPassphrase: { _ in Data("test-slot-passphrase-1234567890".utf8) })
        }
        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    private func fixture(mode: String = "normal") throws -> Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("geminiusage-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let executable = base.appendingPathComponent("agy")
        let script = """
        #!/usr/bin/python3
        import json, os, sys, time
        mode = '\(mode)'
        args = sys.argv[1:]
        log_file = None
        clean = []
        i = 0
        while i < len(args):
            if args[i] == '--log-file' and i + 1 < len(args):
                log_file = args[i + 1]
                i += 2
            else:
                clean.append(args[i])
                i += 1
        assert 'GEMINI_API_KEY' not in os.environ
        assert 'GOOGLE_API_KEY' not in os.environ
        if mode.startswith('local-'):
            assert os.path.realpath(os.environ['HOME']) == os.path.realpath(os.path.join(os.path.dirname(__file__), 'local'))
            open(os.path.join(os.path.dirname(__file__), 'local-args'), 'w').write(' '.join(clean))
        else:
            assert os.path.realpath(os.environ['HOME']) == os.path.realpath(os.getcwd())

        def record(call):
            if not mode.startswith('local-'):
                open(os.path.join(os.path.dirname(__file__), 'calls'), 'a').write(call + '\\n')

        if clean == ['acp']:
            methods = []
            for raw in sys.stdin:
                msg = json.loads(raw)
                req_id = msg.get('id')
                method = msg.get('method')
                methods.append(method)
                # The client may close the session as soon as the response arrives.
                if mode.startswith('local-'):
                    open(os.path.join(os.path.dirname(__file__), 'local-methods'), 'w').write(','.join(methods))
                if method in ('session/new', 'session/list'): record(method)
                if method == 'initialize':
                    print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'result': {'protocolVersion': 1}}), flush=True)
                elif method == 'session/list':
                    if log_file and mode != 'local-signed-out':
                        open(log_file, 'w').write('I1210 00:43:31 server_oauth.go:251] applyAuthResult: email=' + ('local-gemini@example.com' if mode.startswith('local-') else 'gemini@example.com') + ', authMethod=consumer\\n')
                    if mode == 'local-signed-out':
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'error': {'code': -32000, 'message': 'Authentication required'}}), flush=True)
                    else:
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'result': {'sessions': []}}), flush=True)
                elif method == 'session/new':
                    if mode == 'unauthenticated':
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'error': {'code': -32000, 'message': 'Authentication required'}}), flush=True)
                    else:
                        if log_file:
                            open(log_file, 'w').write('I1210 00:43:31 server_oauth.go:251] applyAuthResult: email=gemini@example.com, authMethod=consumer\\n')
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'result': {'sessionId': 'sess-1', '_meta': {'antigravity': {'tier': {'name': 'Google AI Ultra', 'id': 'g1-ultra-lite-tier'}}}}}), flush=True)
                elif method == 'session/close':
                    print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'result': {}}), flush=True)
                elif method == 'logout':
                    open(os.path.join(os.environ['HOME'], 'logged_out'), 'w').write('yes')
                    if mode == 'logout-fail':
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'error': {'code': -1, 'message': 'failed'}}), flush=True)
                    else:
                        print(json.dumps({'jsonrpc': '2.0', 'id': req_id, 'result': {}}), flush=True)
        elif clean == ['conversations', 'clean', '--older-than', '1s', '--yes']:
            record('clean')
            if mode == 'clean-fail': sys.exit(1)
        elif clean == ['acp', '--login']:
            print('Open this link in a browser to log in with Google:\\n\\n  https://accounts.google.com/o/oauth2/auth?client_id=test&state=gem-state-123\\n', flush=True)
            if mode == 'manual-code':
                line = sys.stdin.readline().strip()
                if line not in ('auth-code-xyz', 'https://antigravity.google/oauth-callback?code=abc&state=gem-state-123'):
                    sys.exit(19)
            elif mode == 'wait':
                time.sleep(60)
            else:
                time.sleep(0.1)
        elif clean == ['usage', '--json']:
            if mode == 'usage-signed-out':
                print('Error: Please sign in to view account usage.', flush=True)
                sys.exit(1)
            print(json.dumps({
                'status': 'SUCCESS',
                'command': {
                    'name': 'usage',
                    'data': {
                        'groups': [
                            {
                                'name': 'Gemini Models',
                                'buckets': [
                                    {'id': 'gemini-weekly', 'name': 'Weekly Limit Remaining', 'window': 'weekly', 'remaining_fraction': 0.96, 'reset_time': '2026-12-16T18:57:10Z'},
                                    {'id': 'gemini-5h', 'name': 'Five Hour Limit Remaining', 'window': '5h', 'remaining_fraction': 0.88, 'reset_time': '2026-12-09T23:57:10Z'}
                                ]
                            },
                            {
                                'name': 'Claude and GPT models',
                                'buckets': [
                                    {'id': '3p-weekly', 'name': 'Weekly Limit Remaining', 'window': 'weekly', 'remaining_fraction': 1.0},
                                    {'id': '3p-5h', 'name': 'Five Hour Limit Remaining', 'window': '5h', 'remaining_fraction': 0.75}
                                ]
                            }
                        ]
                    }
                }
            }), flush=True)
        elif clean == ['-p', '/credits', '--output-format', 'json']:
            if mode == 'credits-fail':
                sys.exit(1)
            print(json.dumps({'status': 'SUCCESS', 'command': {'name': 'credits', 'data': {'remaining_credits': 42}}}), flush=True)
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return Fixture(base: base, executable: executable)
    }

    func testAccountReadsIdentityAndTierFromIsolatedSlot() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let identity = try await connection.account()
        XCTAssertEqual(identity?.type, "gemini")
        XCTAssertEqual(identity?.email, "gemini@example.com")
        XCTAssertEqual(identity?.planType, "Google AI Ultra")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.root.appendingPathComponent("account-1").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testPlanIsReadOnceThenSessionsAreListedAndCleaned() async throws {
        for mode in ["normal", "clean-fail"] {
            let fixture = try fixture(mode: mode)
            defer { fixture.remove() }
            let connection = fixture.connection()
            defer { connection.stop() }
            for _ in 0..<3 {
                let identity = try await connection.account()
                XCTAssertEqual(identity?.email, "gemini@example.com")
                XCTAssertEqual(identity?.planType, "Google AI Ultra")
            }
            let calls = try String(contentsOf: fixture.base.appendingPathComponent("calls"), encoding: .utf8)
            XCTAssertEqual(calls, "clean\nsession/new\nsession/list\nsession/list\n")

            try await connection.disconnect()
            _ = try await connection.account()
            let after = try String(contentsOf: fixture.base.appendingPathComponent("calls"), encoding: .utf8)
            XCTAssertEqual(after, calls + "clean\nsession/new\n")
        }
    }

    func testUnauthenticatedAccountReturnsNil() async throws {
        let fixture = try fixture(mode: "unauthenticated")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let identity = try await connection.account()
        XCTAssertNil(identity)
    }

    func testLocalIdentityUsesOnlyReadOnlyACPInitializeAndSessionList() async throws {
        let fixture = try fixture(mode: "local-normal")
        defer { fixture.remove() }
        let localHome = fixture.base.appendingPathComponent("local")
        let cliDir = localHome.appendingPathComponent(".gemini/antigravity-cli")
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)
        let identity = try await GeminiConnection.readLocalIdentity(executableURL: fixture.executable, userDirectory: localHome)
        XCTAssertEqual(identity?.email, "local-gemini@example.com")
        XCTAssertEqual(identity?.type, "gemini")
        XCTAssertNil(identity?.planType)
        XCTAssertEqual(try String(contentsOf: fixture.base.appendingPathComponent("local-args"), encoding: .utf8), "acp")
        XCTAssertEqual(try String(contentsOf: fixture.base.appendingPathComponent("local-methods"), encoding: .utf8), "initialize,session/list")
    }

    func testMissingLocalDirectoryDoesNotStartCLI() async throws {
        let fixture = try fixture(mode: "local-normal")
        defer { fixture.remove() }
        let localHome = fixture.base.appendingPathComponent("local")
        let identity = try await GeminiConnection.readLocalIdentity(executableURL: fixture.executable, userDirectory: localHome)
        XCTAssertNil(identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("local-args").path))
    }

    func testReadLimitsParsesUsageAndCreditsAndKeepsUsageWhenCreditsFail() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let limits = try await connection.readLimits()
        XCTAssertEqual(limits.rateLimits.limitId, "gemini")
        XCTAssertEqual(limits.rateLimits.primary?.remainingPercent, 88)
        XCTAssertEqual(limits.rateLimits.primary?.windowDurationMins, 300)
        XCTAssertEqual(limits.rateLimits.secondary?.remainingPercent, 96)
        XCTAssertEqual(limits.rateLimits.secondary?.windowDurationMins, 10_080)
        XCTAssertEqual(limits.rateLimits.credits, CreditBalance(hasCredits: true, unlimited: false, balance: "42", currency: nil))
        XCTAssertEqual(limits.buckets.count, 2)
        XCTAssertEqual(limits.buckets[1].limitName, "Claude and GPT models")
        XCTAssertEqual(limits.buckets[1].primary?.remainingPercent, 75)

        let noCreditsFixture = try self.fixture(mode: "credits-fail")
        defer { noCreditsFixture.remove() }
        let noCreditsConn = noCreditsFixture.connection()
        defer { noCreditsConn.stop() }
        let limitsWithoutCredits = try await noCreditsConn.readLimits()
        XCTAssertEqual(limitsWithoutCredits.rateLimits.primary?.remainingPercent, 88)
        XCTAssertNil(limitsWithoutCredits.rateLimits.credits)
    }

    func testReadLimitsThrowsSignInRequiredWhenSignedOut() async throws {
        let fixture = try fixture(mode: "usage-signed-out")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        do {
            _ = try await connection.readLimits()
            XCTFail("Expected signInRequired")
        } catch let error as GeminiConnectionError {
            XCTAssertEqual(error, .signInRequired)
        }
    }

    func testLoginFlowValidatesURLAndAcceptsCodeOrCallbackURL() async throws {
        let fixture = try fixture(mode: "manual-code")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        XCTAssertEqual(login.authURL.host, "accounts.google.com")

        do {
            try await connection.submitLoginCode(code: "https://antigravity.google/oauth-callback?code=abc&state=wrong-state", loginID: login.loginId)
            XCTFail("Expected state mismatch")
        } catch let error as GeminiConnectionError {
            XCTAssertEqual(error, .loginCodeMismatch)
        }

        try await connection.submitLoginCode(code: "https://antigravity.google/oauth-callback?code=abc&state=gem-state-123", loginID: login.loginId)
        try await connection.waitForLogin(loginID: login.loginId)
    }

    func testDisconnectSendsACPLogoutMethod() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        try await connection.disconnect()
        let marker = fixture.root.appendingPathComponent("account-1/logged_out")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testLogAndCreditParsersAndLoginURLValidation() {
        let log = Data("noise\nI1210 00:43:31 server_oauth.go:251] applyAuthResult: email=user@example.com, authMethod=consumer\n".utf8)
        XCTAssertEqual(GeminiLogParser.email(from: log), "user@example.com")
        XCTAssertNil(GeminiLogParser.email(from: Data("no email here".utf8)))

        let creditJSON = Data(#"{"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":12.5}}}"#.utf8)
        XCTAssertEqual(GeminiCreditParser.parse(creditJSON), CreditBalance(hasCredits: true, unlimited: false, balance: "12.5", currency: nil))
        let zeroCreditJSON = Data(#"{"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":0}}}"#.utf8)
        XCTAssertEqual(GeminiCreditParser.parse(zeroCreditJSON), CreditBalance(hasCredits: false, unlimited: false, balance: "0", currency: nil))
        XCTAssertNil(GeminiCreditParser.parse(Data(#"{"status":"ERROR"}"#.utf8)))

        XCTAssertNotNil(GeminiConnection.validatedLoginURL("https://accounts.google.com/o/oauth2/auth?state=abc"))
        XCTAssertNil(GeminiConnection.validatedLoginURL("http://accounts.google.com/o/oauth2/auth?state=abc"))
        XCTAssertNil(GeminiConnection.validatedLoginURL("https://evil.example/o/oauth2/auth?state=abc"))
        XCTAssertNil(GeminiConnection.validatedLoginURL("https://accounts.google.com/o/oauth2/auth"))
    }

    func testUsageParserRejectsOutOfBoundsFractions() {
        let bad = Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":1.5}]}]}}}"#.utf8)
        XCTAssertThrowsError(try GeminiUsageParser.parse(bad))
        let neg = Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":-0.2}]}]}}}"#.utf8)
        XCTAssertThrowsError(try GeminiUsageParser.parse(neg))
    }

    func testIsolatedAndLocalEnvironmentAndExecutableDiscovery() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("geminienv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let bin = base.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let agy = bin.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: agy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)

        let found = GeminiConnection.locateExecutable(override: nil, environment: [:], userDirectory: base)
        XCTAssertEqual(found?.path, agy.path)

        let accountDir = base.appendingPathComponent("slot")
        let isolated = GeminiConnection.isolatedEnvironment(
            executableURL: agy,
            accountDirectory: accountDir,
            inherited: ["HOME": "/Users/real", "GEMINI_API_KEY": "secret", "ANTHROPIC_API_KEY": "secret2", "PATH": "/usr/bin"]
        )
        XCTAssertEqual(isolated["HOME"], accountDir.path)
        XCTAssertNil(isolated["GEMINI_API_KEY"])
        XCTAssertNil(isolated["ANTHROPIC_API_KEY"])

        let local = GeminiConnection.localIdentityEnvironment(
            executableURL: agy,
            homeDirectory: base,
            inherited: ["HOME": "/Users/real", "GEMINI_API_KEY": "secret", "PATH": "/usr/bin"]
        )
        XCTAssertEqual(local["HOME"], base.path)
        XCTAssertNil(local["GEMINI_API_KEY"])
    }

    func testIsolatedSlotProvisionsAndUnlocksPrivateKeychain() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }

        let identity = try await connection.account()
        XCTAssertEqual(identity?.email, "gemini@example.com")

        let accountDir = fixture.root.appendingPathComponent("account-1", isDirectory: true)
        let keychainURL = accountDir.appendingPathComponent("Library/Keychains/gemini.keychain")
        let keychainDBURL = accountDir.appendingPathComponent("Library/Keychains/gemini.keychain-db")
        let plistURL = accountDir.appendingPathComponent("Library/Preferences/com.apple.security.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keychainDBURL.path) || FileManager.default.fileExists(atPath: keychainURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))

        var kc: SecKeychain?
        XCTAssertEqual(SecKeychainOpen(keychainURL.path, &kc), errSecSuccess)
        XCTAssertEqual(SecKeychainLock(kc), errSecSuccess)

        let reopenedIdentity = try await connection.account()
        XCTAssertEqual(reopenedIdentity?.email, "gemini@example.com")
    }
}
