import AppKit
import Combine
import Foundation
import WebKit

/// Shared WebKit configuration and response-capture script for consumer web services.
/// Never reads or persists cookies, Authorization headers, or tokens — only observes JSON response bodies.
@MainActor
enum MediaServiceWebConfig {
    static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"
    static let handlerName = "usageCapture"

    static func makeConfiguration(
        for provider: MediaServiceProvider,
        handler: WKScriptMessageHandler
    ) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: provider.dataStoreID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let contentController = WKUserContentController()
        contentController.add(handler, name: handlerName)
        contentController.addUserScript(WKUserScript(
            source: captureScript(isSuno: provider == .suno),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        config.userContentController = contentController
        return config
    }

    private static func captureScript(isSuno: Bool) -> String {
        """
        (function() {
          if (window.__aiuvInstalled) return;
          window.__aiuvInstalled = true;
          const post = (msg) => {
            try { window.webkit.messageHandlers.\(handlerName).postMessage(msg); } catch (_) {}
          };
          const maxBytes = 524288;
          const forwardJSON = (url, status, text) => {
            if (!text || text.length > maxBytes) return;
            const trimmed = text.trim();
            if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) return;
            post({ kind: 'api', url: String(url || ''), status: Number(status || 0), body: trimmed });
          };
          const origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            window.fetch = function(input, init) {
              const reqUrl = typeof input === 'string' ? input : (input && input.url) || '';
              return origFetch.apply(this, arguments).then((res) => {
                try {
                  const ct = (res.headers && res.headers.get('content-type')) || '';
                  if (ct.includes('json') || res.status === 401 || res.status === 403) {
                    res.clone().text().then((t) => forwardJSON(res.url || reqUrl, res.status, t)).catch(() => {});
                  }
                } catch (_) {}
                return res;
              });
            };
          }
          const origOpen = XMLHttpRequest.prototype.open;
          const origSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function(method, url) {
            this.__aiuvUrl = url;
            return origOpen.apply(this, arguments);
          };
          XMLHttpRequest.prototype.send = function() {
            this.addEventListener('load', function() {
              try {
                if (this.responseType === '' || this.responseType === 'text') {
                  forwardJSON(this.responseURL || this.__aiuvUrl, this.status, this.responseText);
                }
              } catch (_) {}
            });
            return origSend.apply(this, arguments);
          };
          let sunoFetched = false;
          const probe = () => {
            try {
              const clerk = window.Clerk;
              if (clerk && clerk.user) {
                const email = (clerk.user.primaryEmailAddress && clerk.user.primaryEmailAddress.emailAddress) || '';
                const name = clerk.user.fullName || '';
                if (email || name) post({ kind: 'clerkUser', email: email, name: name });
              }
              if (\(isSuno ? "true" : "false") && !sunoFetched && clerk && clerk.session && typeof clerk.session.getToken === 'function') {
                sunoFetched = true;
                clerk.session.getToken().then((token) => {
                  if (!token) { sunoFetched = false; return; }
                  window.fetch('https://studio-api.prod.suno.com/api/billing/info/', {
                    headers: { Authorization: 'Bearer ' + token }
                  }).catch(() => {});
                }).catch(() => { sunoFetched = false; });
              }
            } catch (_) {}
          };
          document.addEventListener('DOMContentLoaded', probe);
          window.addEventListener('load', probe);
          setInterval(probe, 1500);
        })();
        """
    }
}

/// Interactive WebView controller used in `MediaServiceSignInSheet`.
@MainActor
final class MediaServiceWebController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let provider: MediaServiceProvider
    let webView: WKWebView
    @Published private(set) var observation = MediaServiceObservation()
    @Published private(set) var isLoading = true
    @Published private(set) var currentURL: URL?

    private var popupWindows: [NSWindow] = []

    init(provider: MediaServiceProvider) {
        self.provider = provider
        let proxy = WeakScriptHandler()
        let config = MediaServiceWebConfig.makeConfiguration(for: provider, handler: proxy)
        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = MediaServiceWebConfig.safariUserAgent
        self.webView = view
        super.init()
        proxy.target = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.load(URLRequest(url: provider.signInURL))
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
        guard let payload = message.body as? [String: Any],
              let kind = payload["kind"] as? String else { return }
        if kind == "clerkUser" {
            if let parsed = MediaServiceParser.parseClerkUser(
                email: payload["email"] as? String,
                name: payload["name"] as? String
            ) {
                observation.merge(parsed)
            }
            return
        }
        if kind == "api",
           let url = payload["url"] as? String,
           let body = payload["body"] as? String,
           let status = payload["status"] as? Int,
           let data = body.data(using: .utf8),
           let parsed = MediaServiceParser.parse(provider: provider, urlString: url, statusCode: status, data: data) {
            if !parsed.signedOut {
                observation.signedOut = false
                observation.merge(parsed)
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        currentURL = webView.url
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        currentURL = webView.url
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    /// Supports OAuth popups (e.g. Sign in with Google) sharing the same isolated cookie store.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 640), configuration: configuration)
        popup.customUserAgent = MediaServiceWebConfig.safariUserAgent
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
    private let provider: MediaServiceProvider
    private var webView: WKWebView?
    private var observation = MediaServiceObservation()
    private var continuation: CheckedContinuation<MediaServiceObservation, Never>?
    private var settleTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    init(provider: MediaServiceProvider) {
        self.provider = provider
    }

    func fetch(timeout: TimeInterval = 15) async -> MediaServiceObservation {
        await withCheckedContinuation { cont in
            self.continuation = cont
            let proxy = WeakScriptHandler()
            proxy.target = self
            let config = MediaServiceWebConfig.makeConfiguration(for: provider, handler: proxy)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
            view.customUserAgent = MediaServiceWebConfig.safariUserAgent
            view.navigationDelegate = self
            self.webView = view
            view.load(URLRequest(url: provider.dashboardURL))

            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.complete()
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !finished,
              let payload = message.body as? [String: Any],
              let kind = payload["kind"] as? String else { return }
        if kind == "clerkUser" {
            if let parsed = MediaServiceParser.parseClerkUser(
                email: payload["email"] as? String,
                name: payload["name"] as? String
            ) {
                observation.merge(parsed)
            }
            return
        }
        if kind == "api",
           let url = payload["url"] as? String,
           let body = payload["body"] as? String,
           let status = payload["status"] as? Int,
           let data = body.data(using: .utf8),
           let parsed = MediaServiceParser.parse(provider: provider, urlString: url, statusCode: status, data: data) {
            observation.merge(parsed)
            if observation.creditsRemaining != nil {
                scheduleSettle()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !finished, let path = webView.url?.path.lowercased() else { return }
        if path.contains("login") || path.contains("sign-in") || path.contains("signin") {
            observation.signedOut = true
            scheduleSettle(delay: .seconds(1))
        }
    }

    private func scheduleSettle(delay: Duration = .milliseconds(1_500)) {
        guard settleTask == nil else { return }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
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
        webView = nil
        let result = observation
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
