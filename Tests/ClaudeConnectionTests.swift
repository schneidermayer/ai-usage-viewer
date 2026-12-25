import Foundation
import XCTest
@testable import CodexUsageViewerCore

@MainActor
final class ClaudeConnectionTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let executable: URL
        var root: URL { base.appendingPathComponent("app/ClaudeAccounts") }
        @MainActor func connection(loginTimeout: TimeInterval = 2,
                        load: ((URL) async throws -> ClaudeOAuthCredential?)? = nil,
                        fetch: ((URLRequest) async throws -> (Data, HTTPURLResponse))? = nil) -> ClaudeConnection {
            ClaudeConnection(accountID: "account-1", executableURL: executable, accountRoot: root,
                             requestTimeout: 5, loginTimeout: loginTimeout, loadCredential: load, fetchUsage: fetch)
        }
        func remove() { try? FileManager.default.removeItem(at: base) }
    }
    private func fixture(mode: String = "normal") throws -> Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("claudeusage-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let executable = base.appendingPathComponent("claude")
        let script = """
        #!/usr/bin/python3
        import json, os, sys, time
        mode = '\(mode)'
        local = mode.startswith('local-')
        folder = os.path.join(os.path.dirname(__file__), 'local') if local else os.environ['CLAUDE_CONFIG_DIR']
        assert os.getcwd() == os.path.realpath(folder)
        assert 'ANTHROPIC_API_KEY' not in os.environ
        if not local:
            open(os.path.join(folder, 'commands'), 'a').write(' '.join(sys.argv[1:]) + '\\n')
        if local:
            assert 'CLAUDE_CONFIG_DIR' not in os.environ
            assert sys.argv[1:] == ['auth', 'status', '--json']
            open(os.path.join(os.path.dirname(__file__), 'local-transcript'), 'w').write('auth status --json')
            if mode == 'local-wait':
                time.sleep(60)
        if sys.argv[1:3] == ['auth', 'status']:
            print(json.dumps({'loggedIn': mode != 'local-signed-out', 'authMethod': 'api_key' if mode == 'local-api-key' else 'claude.ai', 'email': 'claude@example.com', 'subscriptionType': 'pro', 'configDirectory': '/tmp/wrong' if mode.endswith('wrong-directory') else folder}), flush=True)
            if mode == 'local-signed-out':
                sys.exit(1)
        elif sys.argv[1:3] == ['auth', 'login']:
            if os.environ.get('CLAUDE_CODE_OAUTH_REFRESH_TOKEN'):
                assert os.environ['CLAUDE_CODE_OAUTH_SCOPES'] == 'user:profile'
                # Without this the real CLI spends the stored single-use token a second time.
                assert os.environ['CLAUDE_CODE_OAUTH_TOKEN'] == 'expiring-fixture'
                if mode == 'renew-offline':
                    sys.exit("Couldn't log in: timeout of 30000ms exceeded")
                if mode == 'renew-refused':
                    sys.exit("Couldn't log in: Request failed with status code 400")
                if mode == 'renew-slow':
                    open(os.path.join(folder, 'renewing'), 'w').write('yes')
                    time.sleep(0.6)
                open(os.path.join(folder, 'renewed'), 'w').write('yes')
                print('Login successful.', flush=True)
            else:
                if mode == 'short-link' and os.environ.get('CLAUDE_CODE_FULL_SIGN_IN_LINK') != '1':
                    print('If the browser did not open, visit: https://claude.ai/oauth/authorize?opaque-fixture', flush=True)
                elif mode == 'split-link':
                    sys.stdout.write('If the browser did not open, visit: https://claude.com/cai/oauth/authorize?state=fix')
                    sys.stdout.flush()
                    time.sleep(0.2)
                    print('ture&code_challenge=complete', flush=True)
                else:
                    print('If the browser did not open, visit: https://claude.ai/oauth/authorize?state=fixture', flush=True)
                if mode in ('manual-code', 'manual-code-rejected'):
                    line = sys.stdin.readline()
                    if line != 'synthetic-code#fixture\\n':
                        sys.exit(19)
                    if mode == 'manual-code-rejected':
                        sys.stderr.write('private provider diagnostic must not be surfaced')
                        sys.exit(1)
                    print('Login successful.', flush=True)
                elif mode == 'wait':
                    time.sleep(60)
                else:
                    time.sleep(0.15)
        elif sys.argv[1:] == ['--version']:
            print('2.1.200 (Claude Code)' if mode == 'old-cli' else '2.1.400 (Claude Code)', flush=True)
        elif sys.argv[1:3] == ['auth', 'logout']:
            open(os.path.join(folder, 'logout'), 'w').write('yes')
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return Fixture(base: base, executable: executable)
    }

    func testOfficialIdentityRequiresMatchingIsolatedDirectory() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let identity = try await connection.account()
        XCTAssertEqual(identity?.type, "claude")
        XCTAssertEqual(identity?.email, "claude@example.com")
        XCTAssertEqual(identity?.planType, "pro")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.root.appendingPathComponent("account-1").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    private func worker(_ script: String) throws -> ManagedProcess {
        try ProcessSupport.spawnManaged(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
            directory: FileManager.default.temporaryDirectory, environment: [:],
            unavailableError: ClaudeConnectionError.unavailable
        )
    }

    func testWorkerDrainsFinalOutputWithoutWaitingForInheritedWriter() async throws {
        // The extra writer stays open until our end of stdin closes during cleanup.
        let process = try worker("""
            exec 3<&0
            /bin/cat <&3 &
            /usr/bin/head -c 1048573 /dev/zero
            printf end
            exit 7
            """)
        defer { process.close() }
        let result = try await process.waitForExit(timeout: 5, errors: ClaudeConnectionError.self)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.data.count, 1_048_576)
        XCTAssertEqual(result.data.suffix(3), Data("end".utf8))
    }

    func testWorkerRejectsOverLimitOutputWhileProcessIsStillRunning() async throws {
        let process = try worker("/usr/bin/head -c 1048577 /dev/zero; exec /bin/cat")
        defer { process.close() }
        do {
            _ = try await process.waitForExit(timeout: 5, errors: GeminiConnectionError.self)
            XCTFail("Expected output limit to terminate the wait")
        } catch { XCTAssertEqual(error as? GeminiConnectionError, .invalidResponse) }
    }

    func testWorkerWaitRespondsToCancellationAfterPartialOutput() async throws {
        let process = try worker("printf ready; exec /bin/cat")
        defer { process.close() }
        let ready = expectation(description: "CLI wrote a partial response")
        let waiter = Task { () -> Int32 in
            var received = false
            return try await process.wait(timeout: 5, errors: ClaudeConnectionError.self) { data, status in
                if !received, data == Data("ready".utf8) {
                    received = true
                    ready.fulfill()
                }
                return status
            }
        }
        await fulfillment(of: [ready], timeout: 5)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testLocalIdentityUsesOnlyStatusWithoutChangingDefaultStorage() async throws {
        let fixture = try fixture(mode: "local-normal")
        defer { fixture.remove() }
        let directory = fixture.base.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o755])
        let sentinel = directory.appendingPathComponent(".credentials.json")
        let original = Data("Not a credential; the viewer must never parse this file.".utf8)
        try original.write(to: sentinel)
        let identity = try await ClaudeConnection.readLocalIdentity(executableURL: fixture.executable, configDirectory: directory)
        XCTAssertEqual(identity?.email, "claude@example.com")
        XCTAssertEqual(identity?.type, "claude")
        XCTAssertNil(identity?.fullName)
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [".credentials.json"])
        XCTAssertEqual(try String(contentsOf: fixture.base.appendingPathComponent("local-transcript")), "auth status --json")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o755)
    }

    func testMissingLocalDirectoryDoesNotStartCLIOrCreateStorage() async throws {
        let fixture = try fixture(mode: "local-normal")
        defer { fixture.remove() }
        let directory = fixture.base.appendingPathComponent("local")
        let identity = try await ClaudeConnection.readLocalIdentity(executableURL: fixture.executable, configDirectory: directory)
        XCTAssertNil(identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("local-transcript").path))
    }

    func testLocalStatusRejectsWrongDirectoryAndAPIKeysAndAllowsSignedOut() async throws {
        for (mode, expected) in [("local-wrong-directory", ClaudeConnectionError.outdatedCLI), ("local-api-key", .subscriptionRequired)] {
            let fixture = try fixture(mode: mode)
            defer { fixture.remove() }
            let directory = fixture.base.appendingPathComponent("local")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                _ = try await ClaudeConnection.readLocalIdentity(executableURL: fixture.executable, configDirectory: directory)
                XCTFail("Expected local identity rejection")
            } catch { XCTAssertEqual(error as? ClaudeConnectionError, expected) }
        }
        let fixture = try fixture(mode: "local-signed-out")
        defer { fixture.remove() }
        let directory = fixture.base.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = try await ClaudeConnection.readLocalIdentity(executableURL: fixture.executable, configDirectory: directory)
        XCTAssertNil(identity)
    }

    func testLocalStatusHasBoundedWaitAndFiltersInheritedAuthenticationOverrides() async throws {
        let fixture = try fixture(mode: "local-wait")
        defer { fixture.remove() }
        let directory = fixture.base.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            _ = try await ClaudeConnection.readLocalIdentity(executableURL: fixture.executable, configDirectory: directory, requestTimeout: 0.1)
            XCTFail("Expected bounded local lookup")
        } catch { XCTAssertEqual(error as? ClaudeConnectionError, .timedOut) }
        let environment = ClaudeConnection.localIdentityEnvironment(executableURL: fixture.executable, inherited: [
            "CLAUDE_CONFIG_DIR": "/other-account", "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/other-keychain",
            "CLAUDE_CODE_OAUTH_TOKEN": "synthetic", "ANTHROPIC_API_KEY": "synthetic", "NODE_OPTIONS": "--require fixture"
        ])
        for key in ["CLAUDE_CONFIG_DIR", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "NODE_OPTIONS"] {
            XCTAssertNil(environment[key])
        }
        XCTAssertEqual(environment["BROWSER"], "/usr/bin/true")
    }

    func testWrongDirectoryIsRejectedBeforeLogin() async throws {
        let fixture = try fixture(mode: "wrong-directory")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        do { _ = try await connection.beginLogin(); XCTFail("Expected isolation rejection") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .outdatedCLI) }
    }

    func testLoginURLAndCompletion() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        XCTAssertEqual(login.authURL.host, "claude.ai")
        try await connection.waitForLogin(loginID: login.loginId)
        try await connection.disconnect()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("account-1/logout").path))
    }

    func testCurrentClaudeDomainAndSplitLoginURL() async throws {
        let fixture = try fixture(mode: "split-link")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        XCTAssertEqual(login.authURL.absoluteString, "https://claude.com/cai/oauth/authorize?state=fixture&code_challenge=complete")
        try await connection.waitForLogin(loginID: login.loginId)
    }

    func testInteractiveLoginRequestsFullSignInLink() async throws {
        let fixture = try fixture(mode: "short-link")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        XCTAssertEqual(login.authURL.query, "state=fixture")
        await connection.cancelLogin(loginID: login.loginId)
    }

    func testLoginURLParserWaitsForTerminatorAndHandlesTerminalHyperlinks() {
        let url = "https://claude.com/cai/oauth/authorize?state=fixture&code_challenge=complete"
        XCTAssertNil(ClaudeConnection.loginURL(in: Data(url.utf8)))
        XCTAssertNil(ClaudeConnection.loginURL(in: Data("\(url)".dropLast(8).utf8)))
        XCTAssertEqual(ClaudeConnection.loginURL(in: Data("\(url)\n".utf8))?.absoluteString, url)
        let hyperlink = "\u{001B}]8;;\(url)\u{001B}\\Sign in\u{001B}]8;;\u{001B}\\"
        XCTAssertEqual(ClaudeConnection.loginURL(in: Data(hyperlink.utf8))?.absoluteString, url)
        XCTAssertNil(ClaudeConnection.loginURL(in: Data("Read https://claude.com/docs\n".utf8)))
    }

    /// Explicit smoke only: start the installed CLI in an empty private directory and cancel before sign-in.
    func testInstalledClaudeCLIReturnsCompleteLoginURL() async throws {
        guard ProcessInfo.processInfo.environment["CLAUDE_USAGE_LIVE_CLI_SMOKE"] == "1" else {
            throw XCTSkip("Set CLAUDE_USAGE_LIVE_CLI_SMOKE=1 to check the installed CLI without signing in.")
        }
        guard let executable = ClaudeConnection.locateExecutable(override: nil) else { throw XCTSkip("Claude Code is not installed") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claudeusage-live-smoke-\(UUID().uuidString)/app/ClaudeAccounts")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent()) }
        let connection = ClaudeConnection(accountID: "account-1", executableURL: executable, accountRoot: root, requestTimeout: 10)
        defer { connection.stop() }
        let identity = try await connection.account()
        XCTAssertNil(identity)
        let login = try await connection.beginLogin()
        XCTAssertTrue(["claude.ai", "claude.com"].contains(login.authURL.host ?? ""))
        XCTAssertTrue(["/oauth/authorize", "/cai/oauth/authorize"].contains(login.authURL.path))
        let components = try XCTUnwrap(URLComponents(url: login.authURL, resolvingAgainstBaseURL: false))
        for key in ["state", "code_challenge", "redirect_uri", "client_id"] {
            XCTAssertFalse(components.queryItems?.first(where: { $0.name == key })?.value?.isEmpty ?? true, "Missing OAuth field: \(key)")
        }
        await connection.cancelLogin(loginID: login.loginId)
    }

    func testCancelUnblocksLoginWaiter() async throws {
        let fixture = try fixture(mode: "wait")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        let waiter = Task { try await connection.waitForLogin(loginID: login.loginId) }
        try await Task.sleep(for: .milliseconds(100))
        await connection.cancelLogin(loginID: login.loginId)
        do { try await waiter.value; XCTFail("Expected cancellation") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped) }
    }

    func testManualAuthenticationCodeCompletesWaitingLoginThroughPrivateStdin() async throws {
        let fixture = try fixture(mode: "manual-code")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        let waiter = Task { try await connection.waitForLogin(loginID: login.loginId) }
        try await connection.submitLoginCode(code: "  synthetic-code#fixture\n", loginID: login.loginId)
        try await waiter.value
        do { try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: login.loginId); XCTFail("A completed attempt must reject submissions") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped) }
    }

    func testManualCodeValidationDoesNotConsumeActiveAttempt() async throws {
        let fixture = try fixture(mode: "manual-code")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        for code in ["", "synthetic-code", "#fixture", "synthetic-code#", "synthetic-code#fixture#extra", "synthetic\ncode#fixture", String(repeating: "x", count: 8_193) + "#fixture"] {
            do { try await connection.submitLoginCode(code: code, loginID: login.loginId); XCTFail("Expected malformed code rejection") }
            catch { XCTAssertEqual(error as? ClaudeConnectionError, .invalidLoginCode) }
        }
        do { try await connection.submitLoginCode(code: "synthetic-code#other-attempt", loginID: login.loginId); XCTFail("Expected state mismatch") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .loginCodeMismatch) }
        do { try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: "old-attempt"); XCTFail("Expected attempt mismatch") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped) }
        try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: login.loginId)
        do { try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: login.loginId); XCTFail("Expected duplicate rejection") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .loginCodeAlreadySubmitted) }
        try await connection.waitForLogin(loginID: login.loginId)
    }

    func testCanceledLoginCannotReceiveManualCode() async throws {
        let fixture = try fixture(mode: "manual-code")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        await connection.cancelLogin(loginID: login.loginId)
        do { try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: login.loginId); XCTFail("Expected canceled attempt rejection") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped) }
    }

    func testRejectedManualCodeReturnsGenericErrorWithoutProviderDiagnostics() async throws {
        let fixture = try fixture(mode: "manual-code-rejected")
        defer { fixture.remove() }
        let connection = fixture.connection()
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        try await connection.submitLoginCode(code: "synthetic-code#fixture", loginID: login.loginId)
        do { try await connection.waitForLogin(loginID: login.loginId); XCTFail("Expected rejected sign-in") }
        catch {
            XCTAssertEqual(error as? ClaudeConnectionError, .loginFailed)
            XCTAssertFalse(error.localizedDescription.contains("private provider diagnostic"))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-code"))
        }
    }

    func testLoginTimeout() async throws {
        let fixture = try fixture(mode: "wait")
        defer { fixture.remove() }
        let connection = fixture.connection(loginTimeout: 0.5)
        defer { connection.stop() }
        let login = try await connection.beginLogin()
        do { try await connection.waitForLogin(loginID: login.loginId); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .timedOut) }
    }

    func testUsageRequestUsesOwnCredentialAndParsesWindows() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection(load: { directory in
            XCTAssertEqual(directory, fixture.root.appendingPathComponent("account-1", isDirectory: true))
            return ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
        }, fetch: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "claude-cli/2.1.400 (external, cli)")
            if request.url?.path == "/api/oauth/profile" {
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
            XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")
            let data = Data(#"{"five_hour":{"utilization":22.5,"resets_at":"2030-01-02T03:04:05.000Z"},"seven_day":{"utilization":40,"resets_at":"2030-01-04T03:04:05Z"},"seven_day_opus":null}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        defer { connection.stop() }
        let limits = try await connection.readLimits()
        XCTAssertEqual(limits.rateLimits.id, "claude")
        XCTAssertEqual(limits.rateLimits.primary?.usedPercent, 22.5)
        XCTAssertEqual(limits.rateLimits.secondary?.windowDurationMins, 10_080)
        XCTAssertNil(limits.rateLimits.credits)
        XCTAssertNil(limits.rateLimitResetCredits)
    }

    func testPrepaidBalanceUsesOfficialProfileAndNeverSpendLimitHeadroom() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        var paths: [String] = []
        let connection = fixture.connection(load: { _ in
            ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
        }, fetch: { request in
            let path = request.url!.path
            paths.append(path)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "claude-cli/2.1.400 (external, cli)")
            let body: String
            switch path {
            case "/api/oauth/usage":
                body = #"{"seven_day":{"utilization":40},"extra_usage":{"is_enabled":true,"monthly_limit":100000,"used_credits":100}}"#
            case "/api/oauth/profile":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
                XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
                body = #"{"account":{"uuid":"account-fixture","email":"claude@example.com"},"organization":{"uuid":"org-fixture"}}"#
            case "/api/oauth/organizations/org-fixture/prepaid/credits":
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-organization-uuid"), "org-fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-client-platform"), "claude_code_cli")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                body = #"{"amount":3275,"currency":"eur","auto_reload_settings":{"enabled":true},"expiry_policy_months":null}"#
            default:
                XCTFail("Unexpected account request")
                throw ClaudeConnectionError.invalidResponse
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        defer { connection.stop() }
        let limits = try await connection.readLimits()
        XCTAssertEqual(paths, ["/api/oauth/usage", "/api/oauth/profile", "/api/oauth/organizations/org-fixture/prepaid/credits"])
        XCTAssertEqual(limits.rateLimits.credits, CreditBalance(hasCredits: true, unlimited: false, balance: "32.75", currency: "EUR"))
        XCTAssertEqual(limits.buckets.first?.credits, limits.rateLimits.credits)
        XCTAssertEqual(limits.rateLimits.secondary?.usedPercent, 40)
    }

    func testOptionalBillingFailuresPreservePlanUsage() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        for failure in ["profile-http", "profile-shape", "profile-network", "balance-http", "balance-shape", "balance-network"] {
            var prepaidRequests = 0
            let connection = fixture.connection(load: { _ in
                ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
            }, fetch: { request in
                let path = request.url!.path
                var status = 200
                var body = #"{"seven_day":{"utilization":40},"extra_usage":{"monthly_limit":100000,"used_credits":0}}"#
                if path == "/api/oauth/profile" {
                    if failure == "profile-network" { throw ClaudeConnectionError.network }
                    if failure == "profile-http" { status = 401 }
                    body = failure == "profile-shape" ? #"{"organization":{"uuid":"org-fixture"}}"#
                        : #"{"account":{"uuid":"account-fixture","email":"claude@example.com"},"organization":{"uuid":"org-fixture"}}"#
                } else if path.hasSuffix("/prepaid/credits") {
                    prepaidRequests += 1
                    if failure == "balance-network" { throw ClaudeConnectionError.network }
                    if failure == "balance-http" { status = 403 }
                    body = failure == "balance-shape" ? #"{"amount":5000}"# : #"{"amount":5000,"currency":"USD"}"#
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
            let limits = try await connection.readLimits()
            connection.stop()
            XCTAssertEqual(limits.rateLimits.secondary?.usedPercent, 40, failure)
            XCTAssertNil(limits.rateLimits.credits, failure)
            XCTAssertEqual(prepaidRequests, failure.hasPrefix("profile") ? 0 : 1, failure)
        }
    }

    func testPrepaidCurrencyMinorUnitsAndDepletedBalances() throws {
        for (currency, amount, expected) in [("USD", "1234.567", "12.34567"), ("EUR", "2500", "25"),
                                              ("JPY", "2500", "2500"), ("KRW", "2500", "2500"), ("VND", "2500", "2500"),
                                              ("USD", "0", "0"), ("USD", "-25", "0")] {
            let parsed = try XCTUnwrap(ClaudeCreditParser.parse(Data("{\"amount\":\(amount),\"currency\":\"\(currency)\"}".utf8)))
            XCTAssertEqual(parsed.balance, expected)
            XCTAssertEqual(parsed.currency, currency)
            XCTAssertEqual(parsed.hasCredits, expected != "0")
            XCTAssertFalse(parsed.unlimited)
        }
        for body in [#"{}"#, #"{"amount":null,"currency":"USD"}"#, #"{"amount":"100","currency":"USD"}"#,
                     #"{"amount":true,"currency":"USD"}"#, #"{"amount":100}"#, #"{"amount":100,"currency":null}"#,
                     #"{"amount":100,"currency":" US"}"#, #"{"amount":100,"currency":"USDD"}"#,
                     #"{"amount":1e1000,"currency":"USD"}"#] {
            XCTAssertNil(ClaudeCreditParser.parse(Data(body.utf8)), body)
        }
    }

    func testCreditProfileRequiresIdentityAndSafeOrganizationPath() {
        for body in [#"{}"#, #"{"organization":{"uuid":"org-fixture"}}"#,
                     #"{"account":{"uuid":"account","email":""},"organization":{"uuid":"org-fixture"}}"#,
                     #"{"account":{"uuid":"account","email":"a@example.com"},"organization":{"uuid":"../other"}}"#,
                     #"{"account":{"uuid":"account","email":"a@example.com"},"organization":{"uuid":"org?query=1"}}"#] {
            XCTAssertNil(ClaudeCreditParser.organization(from: Data(body.utf8)), body)
        }
    }

    func testStoppedConnectionDiscardsInFlightBillingResponse() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        for stoppedPath in ["/api/oauth/profile", "/api/oauth/organizations/org-fixture/prepaid/credits"] {
            let started = expectation(description: "Billing request started for \(stoppedPath)")
            let connection = fixture.connection(load: { _ in
                ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
            }, fetch: { request in
                let path = request.url!.path
                if path == stoppedPath {
                    started.fulfill()
                    try await Task.sleep(for: .milliseconds(100))
                }
                let body = path == "/api/oauth/usage" ? #"{"seven_day":{"utilization":40}}"#
                    : path == "/api/oauth/profile" ? #"{"account":{"uuid":"account","email":"a@example.com"},"organization":{"uuid":"org-fixture"}}"#
                    : #"{"amount":5000,"currency":"USD"}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let pending = Task { try await connection.readLimits() }
            await fulfillment(of: [started], timeout: 10)
            connection.stop()
            do { _ = try await pending.value; XCTFail("Expected stopped billing read") }
            catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped, stoppedPath) }
        }
    }

    func testCanceledBillingReadDoesNotReturnUsageAsSuccessfulRefresh() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let started = expectation(description: "Profile request started")
        let connection = fixture.connection(load: { _ in
            ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
        }, fetch: { request in
            if request.url!.path == "/api/oauth/profile" {
                started.fulfill()
                try await Task.sleep(for: .seconds(5))
            }
            return (Data(#"{"seven_day":{"utilization":40}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        defer { connection.stop() }
        let pending = Task { try await connection.readLimits() }
        await fulfillment(of: [started], timeout: 10)
        pending.cancel()
        do { _ = try await pending.value; XCTFail("Expected canceled billing read") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testExpiredCredentialRenewsThroughCLI() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        var loads = 0
        let connection = fixture.connection(load: { _ in
            loads += 1
            return ClaudeOAuthCredential(accessToken: loads == 1 ? "expiring-fixture" : "renewed-fixture",
                                         refreshToken: "refresh-fixture", expiresAt: .now.addingTimeInterval(loads == 1 ? -30 : 600), scopes: ["user:profile"])
        }, fetch: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer renewed-fixture")
            return (Data(#"{"five_hour":null,"seven_day":null}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        defer { connection.stop() }
        let limits = try await connection.readLimits()
        XCTAssertEqual(loads, 2)
        XCTAssertNil(limits.rateLimits.secondary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("account-1/renewed").path))
    }

    /// Until the fixture CLI has renewed, storage holds a login with `remaining` seconds left.
    private func renewing(_ fixture: Fixture, remaining: TimeInterval) -> ClaudeConnection {
        fixture.connection(load: { directory in
            let renewed = FileManager.default.fileExists(atPath: directory.appendingPathComponent("renewed").path)
            return ClaudeOAuthCredential(accessToken: renewed ? "renewed-fixture" : "expiring-fixture", refreshToken: "refresh-fixture",
                                         expiresAt: .now.addingTimeInterval(renewed ? 28_800 : remaining), scopes: ["user:profile"])
        })
    }

    private func commands(_ fixture: Fixture) -> [String] {
        let text = try? String(contentsOf: fixture.root.appendingPathComponent("account-1/commands"), encoding: .utf8)
        return (text ?? "").split(separator: "\n").map(String.init)
    }

    func testRenewsBeforeStatusCanSpendTheSingleUseToken() async throws {
        for remaining in [20 * 60, 100, -3_600] as [TimeInterval] {
            let fixture = try fixture()
            defer { fixture.remove() }
            let connection = renewing(fixture, remaining: remaining)
            defer { connection.stop() }
            let identity = try await connection.account()
            XCTAssertEqual(identity?.email, "claude@example.com")
            XCTAssertEqual(commands(fixture), ["--version", "auth login --claudeai", "auth status --json"])
        }
        let fresh = try fixture()
        defer { fresh.remove() }
        let connection = renewing(fresh, remaining: 3_600)
        defer { connection.stop() }
        _ = try await connection.account()
        XCTAssertEqual(commands(fresh), ["auth status --json"])
    }

    func testFailedEarlyRenewalKeepsUsingTheCurrentToken() async throws {
        for mode in ["renew-offline", "renew-refused"] {
            let fixture = try fixture(mode: mode)
            defer { fixture.remove() }
            let connection = renewing(fixture, remaining: 20 * 60)
            defer { connection.stop() }
            let identity = try await connection.account()
            XCTAssertEqual(identity?.email, "claude@example.com")
        }
    }

    func testOnlyARefusedOrClearedLoginRequiresSignIn() async throws {
        for (mode, expected) in [("renew-offline", ClaudeConnectionError.renewalFailed), ("renew-refused", .signInRequired), ("old-cli", .outdatedCLI)] {
            let fixture = try fixture(mode: mode)
            defer { fixture.remove() }
            let connection = renewing(fixture, remaining: 100)
            defer { connection.stop() }
            do { _ = try await connection.account(); XCTFail("Expected \(expected)") }
            catch { XCTAssertEqual(error as? ClaudeConnectionError, expected) }
            // `auth status` would start a renewal of its own here.
            XCTAssertFalse(commands(fixture).contains("auth status --json"))
        }
        let fixture = try fixture(mode: "renew-offline")
        defer { fixture.remove() }
        var loads = 0
        let connection = fixture.connection(load: { _ in
            loads += 1
            return loads > 1 ? nil : ClaudeOAuthCredential(accessToken: "expiring-fixture", refreshToken: "refresh-fixture",
                                                           expiresAt: .now.addingTimeInterval(-1), scopes: ["user:profile"])
        })
        defer { connection.stop() }
        do { _ = try await connection.account(); XCTFail("Expected sign-in required") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .signInRequired) }
    }

    func testStoppingOrCancelingLetsARenewalFinish() async throws {
        let fixture = try fixture(mode: "renew-slow")
        defer { fixture.remove() }
        let connection = renewing(fixture, remaining: 100)
        let pending = Task { try await connection.account() }
        let folder = fixture.root.appendingPathComponent("account-1")
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("renewing").path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        connection.stop()
        pending.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("renewed").path))
        await ClaudeConnection.finishCommands(within: .seconds(10))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("renewed").path))
        do { _ = try await pending.value; XCTFail("Expected a stopped connection") } catch {}
        XCTAssertFalse(commands(fixture).contains("auth status --json"))
    }

    func testSleepPausesRenewalWithoutSigningOut() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        ClaudeConnection.pausesRenewal = true
        defer { ClaudeConnection.pausesRenewal = false }
        let connection = renewing(fixture, remaining: -1)
        defer { connection.stop() }
        do { _ = try await connection.account(); XCTFail("Expected a paused renewal") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .renewalFailed) }
        XCTAssertEqual(commands(fixture), [])
    }

    func testServerFailureCannotSurfacePrivateResponse() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection(load: { _ in
            ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
        }, fetch: { request in
            (Data("private-token-content".utf8), HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
        })
        defer { connection.stop() }
        do { _ = try await connection.readLimits(); XCTFail("Expected HTTP failure") }
        catch {
            XCTAssertEqual(error as? ClaudeConnectionError, .http(429))
            XCTAssertFalse(error.localizedDescription.contains("private-token"))
        }
    }

    func testExpiredCredentialWithoutRenewalIsNeverSent() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let connection = fixture.connection(load: { _ in
            ClaudeOAuthCredential(accessToken: "expired-fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(-1), scopes: [])
        }, fetch: { _ in
            XCTFail("An expired credential must not reach the usage endpoint")
            throw ClaudeConnectionError.network
        })
        defer { connection.stop() }
        do { _ = try await connection.readLimits(); XCTFail("Expected sign-in required") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .signInRequired) }
    }

    func testCredentialClearedByCLIRequiresSignIn() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let data = Data(#"""
        {"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,
                          "scopes":["user:profile"],"loginEnded":"time_limit"}}
        """#.utf8)
        let connection = fixture.connection(load: { _ in
            try ClaudeOAuthCredential.parse(data)
        }, fetch: { _ in
            XCTFail("A cleared credential must never reach the usage endpoint")
            throw ClaudeConnectionError.network
        })
        defer { connection.stop() }
        do {
            _ = try await connection.readLimits()
            XCTFail("Expected sign-in required")
        } catch {
            XCTAssertEqual(error as? ClaudeConnectionError, .signInRequired)
        }
    }

    func testStoppedConnectionDiscardsInFlightUsageResponse() async throws {
        let fixture = try fixture()
        defer { fixture.remove() }
        let started = expectation(description: "Usage request started")
        let connection = fixture.connection(load: { _ in
            ClaudeOAuthCredential(accessToken: "fixture", refreshToken: nil, expiresAt: .now.addingTimeInterval(600), scopes: [])
        }, fetch: { request in
            started.fulfill()
            try await Task.sleep(for: .milliseconds(100))
            return (Data(#"{"seven_day":{"utilization":0}}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let pending = Task { try await connection.readLimits() }
        await fulfillment(of: [started], timeout: 10)
        connection.stop()
        do { _ = try await pending.value; XCTFail("Expected stopped connection") }
        catch { XCTAssertEqual(error as? ClaudeConnectionError, .stopped) }
    }

    func testMissingWindowsAreUnknownAndMalformedPercentRejected() throws {
        let missing = try ClaudeUsageParser.parse(Data(#"{"five_hour":null,"seven_day":null}"#.utf8))
        XCTAssertNil(missing.rateLimits.primary)
        XCTAssertNil(missing.rateLimits.secondary)
        for value in [#"{"seven_day":{"utilization":-2}}"#,
                      #"{"seven_day":{"utilization":12,"resets_at":"tomorrow"}}"#,
                      #"{"seven_day":{"utilization":"12"}}"#] {
            XCTAssertThrowsError(try ClaudeUsageParser.parse(Data(value.utf8)))
        }
        let noReset = try ClaudeUsageParser.parse(Data(#"{"seven_day":{"utilization":0}}"#.utf8))
        XCTAssertNil(noReset.rateLimits.secondary?.resetDate)
    }

    func testFableLimitAndEarnedResetsAreSeparate() throws {
        let data = Data(#"""
        {"seven_day":{"utilization":40},"limits":[{"kind":"session"},
         {"kind":"weekly_scoped","group":"weekly","percent":75,"resets_at":"2030-01-05T00:00:00Z","scope":{"model":{"display_name":"Fable"}}}],
         "cedar_ember":{"eligible":true,"grants":[
           {"id":"a","resets_left":2,"ends_at":"2030-02-01T00:00:00Z","clears":["five_hour","seven_day"],"type":"full"},
           {"id":"b","resets_left":1,"ends_at":"2030-01-20T00:00:00Z","clears":[],"gives_back_weekly":true},
           {"id":"c","resets_left":4,"ends_at":"2030-01-10T00:00:00Z","clears":["five_hour"],"paused":true},
           {"id":"d","resets_left":0,"ends_at":"2030-01-01T00:00:00Z","clears":["seven_day"]}]}}
        """#.utf8)
        let limits = try ClaudeUsageParser.parse(data)
        let fable = try XCTUnwrap(limits.buckets.first { $0.id == "claude_fable" })
        XCTAssertEqual(fable.title, "Fable")
        XCTAssertEqual(fable.secondary?.remainingPercent, 25)
        XCTAssertEqual(fable.secondary?.resetsAt, 1_893_801_600)
        XCTAssertEqual(limits.rateLimitResetCredits, RateLimitResetCredits(availableCount: 2, earliestExpiresAt: 1_896_134_400))
        XCTAssertEqual(limits.fableResetCredits, RateLimitResetCredits(availableCount: 1, earliestExpiresAt: 1_895_097_600))

        let ineligible = try ClaudeUsageParser.parse(Data(#"{"cedar_ember":{"eligible":false}}"#.utf8))
        XCTAssertNil(ineligible.rateLimitResetCredits, "No grant list means resets are unknown")
        let changed = try ClaudeUsageParser.parse(Data(#"{"seven_day":{"utilization":5},"limits":{"new":1},"cedar_ember":{"grants":[{"id":"x"}]}}"#.utf8))
        XCTAssertEqual(changed.rateLimits.secondary?.usedPercent, 5, "Optional sections never block regular usage")
        XCTAssertNil(changed.fableResetCredits)
        XCTAssertNil(changed.buckets.first { $0.id == "claude_fable" })
        let noGrants = try ClaudeUsageParser.parse(Data(#"{"cedar_ember":{"eligible":true,"grants":[]}}"#.utf8))
        XCTAssertEqual(noGrants.fableResetCredits?.availableCount, 0)
    }

    func testEnvironmentRemovesOverridesAndKeepsPrivateConfig() {
        let directory = URL(fileURLWithPath: "/app/account-1")
        let env = ClaudeConnection.isolatedEnvironment(executableURL: URL(fileURLWithPath: "/bin/claude"), accountDirectory: directory,
                inherited: ["HOME": "/Users/fixture", "CLAUDE_CONFIG_DIR": "/normal", "CLAUDE_SECURESTORAGE_CONFIG_DIR": "",
                            "CLAUDE_CODE_OAUTH_TOKEN": "fixture", "ANTHROPIC_API_KEY": "fixture", "ANTHROPIC_BASE_URL": "https://evil.invalid",
                            "USE_STAGING_OAUTH": "1", "NODE_OPTIONS": "--require unsafe.js"])
        XCTAssertEqual(env["CLAUDE_CONFIG_DIR"], directory.path)
        XCTAssertEqual(env["HOME"], "/Users/fixture")
        for name in ["CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "USE_STAGING_OAUTH", "NODE_OPTIONS"] {
            XCTAssertNil(env[name])
        }
    }

    func testLoginHostsAndKeychainScopes() {
        XCTAssertNotNil(ClaudeConnection.validatedLoginURL("https://claude.ai/oauth/authorize?state=fixture"))
        XCTAssertNotNil(ClaudeConnection.validatedLoginURL("https://claude.com/cai/oauth/authorize?state=fixture"))
        for raw in ["http://claude.ai/login", "https://claude.ai.evil.test/login", "https://user@claude.ai/login", "https://claude.ai:8080/login",
                    "https://claude.com.evil.test/cai/oauth/authorize", "https://evilclaude.com/cai/oauth/authorize"] {
            XCTAssertNil(ClaudeConnection.validatedLoginURL(raw))
        }
        let first = ClaudeConnection.keychainService(for: URL(fileURLWithPath: "/app/account-1"))
        let second = ClaudeConnection.keychainService(for: URL(fileURLWithPath: "/app/account-2"))
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix("Claude Code-credentials-"))
        XCTAssertNotEqual(first, "Claude Code-credentials")
    }
}
