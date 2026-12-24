import AppKit
import Combine
import Foundation
import WebKit

@MainActor
enum MediaServiceWebConfig {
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
        contentController.add(handler, name: MediaServiceCaptureScript.handlerName)
        contentController.addUserScript(WKUserScript(
            source: MediaServiceCaptureScript.source(for: account.provider),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        config.userContentController = contentController
        return config
    }
}

private extension MediaServiceCapture {
    @MainActor @discardableResult
    mutating func receive(_ message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              provider.matchesHost(message.frameInfo.securityOrigin.host),
              let payload = message.body as? [String: Any] else { return false }
        return receivePayload(payload)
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
    @Published private(set) var loadIssue: String?
    private var detectionTask: Task<Void, Never>?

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
        view.load(URLRequest(url: account.isConnected ? provider.dashboardURL : provider.signInURL,
                             cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func reload() {
        webView.reloadFromOrigin()
    }

    func tearDown() {
        detectionTask?.cancel()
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
        webView.load(URLRequest(url: provider.dashboardURL, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        detectionTask?.cancel()
        loadIssue = nil
        capture = MediaServiceCapture(provider: provider)
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        guard let url = webView.url, let host = url.host, provider.matchesHost(host) else { return }
        detectionTask?.cancel()
        detectionTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, !self.observation.hasUsageData else { return }
            let onBillingPage = self.webView.url?.path == self.provider.dashboardURL.path
            self.loadIssue = onBillingPage
                ? "No usage detected. Check your sign-in and reload the page."
                : "No usage detected. Sign in here, then open Billing."
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        isLoading = false
        loadIssue = "Page couldn’t load. Check your connection and reload."
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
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
    private var retryTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var retried = false
    private var finished = false

    init(account: MediaServiceAccount) {
        self.account = account
        capture = MediaServiceCapture(provider: account.provider)
    }

    func fetch(timeout: TimeInterval = 45) async -> MediaServiceObservation {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let proxy = WeakScriptHandler()
            proxy.target = self
            let config = MediaServiceWebConfig.makeConfiguration(for: account, handler: proxy)
            // These views are never attached to a window. Keep billing requests
            // and their JavaScript callbacks running after the initial page load.
            config.preferences.inactiveSchedulingPolicy = .none
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1150, height: 800), configuration: config)
            view.navigationDelegate = self
            self.webView = view
            view.load(URLRequest(url: account.provider.dashboardURL, cachePolicy: .reloadIgnoringLocalCacheData))

            scheduleRetry(after: timeout / 2)

            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                self?.complete()
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let previous = capture.observation
        guard !finished, message.webView === webView, capture.receive(message) else { return }
        let observation = capture.observation
        guard observation != previous else { return }
        if let delay = observation.backgroundSettleDelay {
            scheduleSettle(after: delay)
        } else if observation.signedOut || isLoginPage {
            scheduleSettle(after: 8)
        } else {
            settleTask?.cancel()
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        settleTask?.cancel()
        capture = MediaServiceCapture(provider: account.provider)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A saved session may redirect through login before loading the account.
        if !finished, isLoginPage { scheduleSettle(after: 8) }
    }

    private var isLoginPage: Bool {
        guard let path = webView?.url?.path.lowercased() else { return false }
        return path.contains("login") || path.contains("sign-in") || path.contains("signin")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        handleLoadFailure()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        handleLoadFailure()
    }

    private func handleLoadFailure() {
        guard !finished else { return }
        if retried || capture.observation.creditsRemaining != nil {
            complete()
        } else {
            scheduleRetry(after: 2)
        }
    }

    // Keep a single retry within the original deadline, including failures
    // before WebKit has a URL and pages that never finish loading.
    private func scheduleRetry(after delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !self.finished, !self.retried, let page = self.webView,
                  self.capture.observation.creditsRemaining == nil,
                  !self.capture.observation.signedOut, !self.isLoginPage else { return }
            if let host = page.url?.host, !self.account.provider.matchesHost(host) { return }
            self.retried = true
            page.load(URLRequest(url: self.account.provider.dashboardURL, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    private func scheduleSettle(after delay: TimeInterval) {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.complete()
        }
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        retryTask?.cancel()
        settleTask?.cancel()
        timeoutTask?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        var result = capture.observation
        if !result.hasUsageData, isLoginPage {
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
