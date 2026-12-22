import AppKit
import Combine
import Foundation
import WebKit

@MainActor
enum MediaServiceWebConfig {
    static let handlerName = "usageCapture"
    // Keep the profile alive between pages, including session-only cookies.
    static let sharedProfile = WKWebsiteDataStore(forIdentifier: MediaServiceProvider.sharedDataStoreID)

    static func makeConfiguration(
        for account: MediaServiceAccount,
        handler: WKScriptMessageHandler
    ) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = account.sessionID == MediaServiceProvider.sharedDataStoreID
            ? sharedProfile : WKWebsiteDataStore(forIdentifier: account.sessionID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let contentController = WKUserContentController()
        contentController.add(handler, name: handlerName)
        contentController.addUserScript(WKUserScript(
            source: captureScript(for: account.provider),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController = contentController
        return config
    }

    /// The website requests its own billing data. Only forward selected fields
    /// on the provider's pages. Never send headers, cookies or OAuth URLs to Swift.
    private static func captureScript(for provider: MediaServiceProvider) -> String {
        #"""
        (() => {
          const allowed = u => u.protocol === 'https:' && \#(provider.apiHostSuffixes).some(
            h => u.hostname === h || u.hostname.endsWith('.' + h));
          if (!allowed(location) || window.__aiuvInstalled) return;
          window.__aiuvInstalled = true;
          const post = msg => {
            try { window.webkit.messageHandlers.\#(handlerName).postMessage(msg); } catch (_) {}
          };
          const fields = `
            data result user profile email full_name username nickname display_name handle
            status subscription plan plan_name plan_type plan_key name tier subscription_type
            period period_start period_end billing_cycle billing_period current_period_start current_period_end
            cancel_on cancel_at cancel_at_period_end is_active is_paused is_past_due is_cancellation_requested
            is_cancel_inited expires_at renews_on renews_at next_billing_date subscription_anchor plan_ends_at
            plan_currency plan_currency_price total_credits_left remaining_credits credits_left credits credits_reset_at
            monthly_usage monthly_limit monthly_credits total_credits next_reset_time
            visuals_credits_left visuals_credits spin_credits credits_used credits_limit resets_at
            download_usage current_period_downloads_used current_period_downloads_limit
            features permitted used numPlanCredits planCreditsResetAt gpuCredits currentPlan planName
            pricePerSeatDollars purchasedSeats nextChargeAt expiresAt cancelAt usageRefreshAt billingCycle interval createdAt currentPeriodStart
            currentPeriodEnd planExpiration renewsAt creditBalance creditsBalance remainingCredits availableCredits
            monthlyCredits planCredits totalCredits creditLimit
            available_credits credit_balance balance subscription_credits total_plan_credits plan_credits credit_limit
            subscription_balance credits_balance on_demand_credits bonus_credits bonus_credits_expire_at next_credit_allocation_date
            vip_name vip_level_name vip_end vip_period_name is_vip items list product level_name in_effect sub_start sub_end sub_state sub_renew_time
            period_name gold all_gold used_gold monthly_reset_gold monthly_reset_total purchased_gold daily_reset_gold daily_reset_total
            monthly_reset_time gold_reset_at credit_info remain_credits credits_remaining left_credits credit points
            remain_points total_points vip_type member_level expire_time
          `.trim().split(/\s+/);
          const endpoint = raw => {
            if (!raw) return;
            const url = new URL(raw, location.href);
            if (!allowed(url) || !\#(provider.usagePaths).some(p => url.pathname.replace(/\/+$/, '').endsWith(p))) return;
            const team = url.searchParams.get('asTeamId');
            return url.origin + url.pathname + (team && /^\d+$/.test(team) ? '?asTeamId=' + team : '');
          };
          const forward = (url, status, json) => {
            if (status === 401 || status === 403) return post({url, status, body: ''});
            if (status < 200 || status >= 300 || !json) return;
            const body = JSON.stringify(json, fields);
            if (body && body.length <= 524288) post({url, status, body});
          };
          const origFetch = window.fetch;
          window.fetch = function() {
            return origFetch.apply(this, arguments).then(res => {
              try {
                const url = endpoint(res.url);
                if (url) {
                  if (!res.ok) forward(url, res.status, null);
                  else res.clone().json().then(json => forward(url, res.status, json)).catch(() => {});
                }
              } catch (_) {}
              return res;
            });
          };
          const origSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.send = function() {
            this.addEventListener('load', function() {
              try {
                const url = endpoint(this.responseURL);
                if (!url) return;
                if (this.status >= 400) forward(url, this.status, null);
                else forward(url, this.status, this.responseType === 'json' ? this.response : JSON.parse(this.responseText));
              } catch (_) {}
            }, {once: true});
            return origSend.apply(this, arguments);
          };
          let lastEmail;
          const identify = () => {
            const email = window.Clerk?.user?.primaryEmailAddress?.emailAddress;
            if (email && email !== lastEmail) { lastEmail = email; post({email}); }
          };
          window.addEventListener('load', identify);
          setInterval(identify, 1500);
        })();
        """#
    }
}

private extension MediaServiceCapture {
    @MainActor @discardableResult
    mutating func receive(_ message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              provider.matchesHost(message.frameInfo.securityOrigin.host),
              let payload = message.body as? [String: Any] else { return false }
        if let identity = MediaServiceParser.parseClerkUser(email: payload["email"] as? String, name: nil) {
            recordAccountResponse(identity)
            return true
        }
        guard let url = payload["url"] as? String, let body = payload["body"] as? String,
              let status = payload["status"] as? Int else { return false }
        return record(url: url, status: status, data: Data(body.utf8))
    }
}

/// Interactive WebView controller used in `MediaServiceSignInSheet`.
@MainActor
final class MediaServiceWebController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let provider: MediaServiceProvider
    let webView: WKWebView
    @Published private var capture: MediaServiceCapture
    var observation: MediaServiceObservation { capture.observation }
    @Published private(set) var isLoading = true

    private var popupWindows: [NSWindow] = []

    init(account: MediaServiceAccount) {
        let provider = account.provider
        self.provider = provider
        capture = MediaServiceCapture(provider: provider)
        let proxy = WeakScriptHandler()
        let config = MediaServiceWebConfig.makeConfiguration(for: account, handler: proxy)
        let view = WKWebView(frame: .zero, configuration: config)
        self.webView = view
        super.init()
        proxy.target = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.load(URLRequest(url: account.isConnected ? provider.dashboardURL : provider.signInURL))
    }

    func reload() {
        webView.reload()
    }

    func tearDown() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        for window in popupWindows { window.close() }
        popupWindows.removeAll()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView else { return }
        capture.receive(message)
    }

    func openBilling() {
        webView.load(URLRequest(url: provider.dashboardURL))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        capture = MediaServiceCapture(provider: provider)
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    /// Supports OAuth popups (e.g. Sign in with Google) sharing the same app-owned profile.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 640), configuration: configuration)
        popup.uiDelegate = self
        let window = NSWindow(
            contentRect: popup.frame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in to \(provider.displayName)"
        window.contentView = popup
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        popupWindows.append(window)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let index = popupWindows.firstIndex(where: { $0.contentView === webView }) {
            let window = popupWindows.remove(at: index)
            window.close()
        }
    }
}

/// Loads a service's dashboard offscreen using its persistent data store to capture fresh credits.
@MainActor
final class MediaServiceBackgroundRefresher: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private let account: MediaServiceAccount
    private var webView: WKWebView?
    private var capture: MediaServiceCapture
    private var continuation: CheckedContinuation<MediaServiceObservation, Never>?
    private var settleTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    init(account: MediaServiceAccount) {
        self.account = account
        capture = MediaServiceCapture(provider: account.provider)
    }

    func fetch(timeout: TimeInterval = 25) async -> MediaServiceObservation {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let proxy = WeakScriptHandler()
            proxy.target = self
            let config = MediaServiceWebConfig.makeConfiguration(for: account, handler: proxy)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1150, height: 800), configuration: config)
            view.navigationDelegate = self
            self.webView = view
            view.load(URLRequest(url: account.provider.dashboardURL))

            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.complete()
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !finished, capture.receive(message) else { return }
        let observation = capture.observation
        // Billing, wallet and identity requests can finish in any order. Wait
        // for the quiet period after the last change, bounded by the timeout.
        if observation.creditsRemaining != nil, observation.creditsTotal != nil, observation.billing != MediaBilling() {
            scheduleSettle()
        } else {
            settleTask?.cancel()
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        settleTask?.cancel()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !finished, let path = webView.url?.path.lowercased() else { return }
        if path.contains("login") || path.contains("sign-in") || path.contains("signin") {
            scheduleSettle()
        }
    }

    private func scheduleSettle() {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.complete()
        }
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        settleTask?.cancel()
        timeoutTask?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        var result = capture.observation
        if !result.hasUsageData, let path = webView?.url?.path.lowercased(),
           path.contains("login") || path.contains("sign-in") || path.contains("signin") {
            result.signedOut = true
        }
        webView = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: result)
    }
}

/// Breaks the retain cycle between `WKUserContentController` and its message handler.
@MainActor
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
