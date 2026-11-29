import SwiftUI
import WebKit

/// markdown, HTML, 이미지, 텍스트를 보여주는 WKWebView 래퍼.
/// 모든 문서는 leaf:// 스킴으로 로드되며, 링크 클릭은 Workspace 탐색으로 넘긴다.
@MainActor
struct LeafWebView {
    let workspace: Workspace
    let url: URL
    let reloadToken: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(workspace: workspace)
    }

    @MainActor
    private func makeWebView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // 문서마다 쿠키/스토리지가 남지 않게 한다 (LLM이 만든 HTML의 스크립트 격리)
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: LeafURL.scheme)
        config.preferences.isElementFullscreenEnabled = true
        #if DEBUG
        PerfTrace.mark("makeWebView (new WKWebView)")
        if PerfTrace.isEnabled {
            // 웹뷰 안의 타이밍: 문서 파싱 시작 → leaf.js 렌더 끝
            let js = """
            window.__leafT0 = performance.now();
            document.addEventListener('DOMContentLoaded', () => {
              const nav = performance.getEntriesByType('navigation')[0] || {};
              const res = performance.getEntriesByType('resource').map(r => r.name.split('/').pop() + ':' + Math.round(r.duration)).join(' ');
              webkit.messageHandlers.leafPerf.postMessage(`docStart=${Math.round(window.__leafT0)} domContentLoaded=${Math.round(performance.now())} responseEnd=${Math.round(nav.responseEnd||0)} res=[${res}]`);
            });
            """
            config.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            config.userContentController.add(context.coordinator, name: "leafPerf")
        }
        #endif

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.isInspectable = true
        #if os(macOS)
        webView.allowsMagnification = true
        #endif
        return webView
    }

    @MainActor
    private func update(_ webView: WKWebView, context: Context) {
        context.coordinator.load(url, token: reloadToken, in: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let workspace: Workspace
        let schemeHandler = LeafSchemeHandler()
        private var loadedURL: URL?
        private var loadedToken: Int?

        init(workspace: Workspace) {
            self.workspace = workspace
            schemeHandler.workspace = workspace
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            #if DEBUG
            PerfTrace.mark("JS: \(message.body)")
            #endif
        }

        #if DEBUG
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            PerfTrace.mark("didCommit")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            PerfTrace.mark("didFinish ✅")
            workspace.benchNext()
        }
        #endif

        func load(_ url: URL, token: Int, in webView: WKWebView) {
            #if DEBUG
            PerfTrace.mark("updateUIView → load \(url == loadedURL && token == loadedToken ? "(skip)" : "")")
            #endif
            guard url != loadedURL || token != loadedToken else { return }
            let sameDocument = loadedToken == token && url.withoutFragment == loadedURL?.withoutFragment
            loadedURL = url
            loadedToken = token
            if sameDocument, let fragment = url.fragment {
                let id = fragment.replacingOccurrences(of: "'", with: "\\'")
                webView.evaluateJavaScript("location.hash = '\(id)'")
            } else {
                webView.load(URLRequest(url: url))
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = action.request.url else { return decisionHandler(.allow) }

            // 우리가 직접 로드한 요청, 그리고 iframe 안의 이동은 그대로 둔다.
            let isMainFrame = action.targetFrame?.isMainFrame ?? true
            if url == loadedURL || !isMainFrame && action.targetFrame != nil {
                return decisionHandler(.allow)
            }

            switch url.scheme?.lowercased() {
            case LeafURL.scheme:
                // 같은 문서 안의 #앵커 이동
                if url.withoutFragment == webView.url?.withoutFragment, url.host() != LeafURL.wikilinkHost {
                    return decisionHandler(.allow)
                }
                if url.host() == LeafURL.appHost { return decisionHandler(.allow) }
                workspace.openLink(url)
                decisionHandler(.cancel)

            case "http", "https", "mailto", "tel":
                openExternally(url)
                decisionHandler(.cancel)

            default:
                decisionHandler(.allow)
            }
        }

        // target="_blank" / window.open
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for action: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = action.request.url {
                if url.scheme == LeafURL.scheme { workspace.openLink(url) } else { openExternally(url) }
            }
            return nil
        }

        private func openExternally(_ url: URL) {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
        }
    }
}

#if os(macOS)
extension LeafWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ webView: WKWebView, context: Context) { update(webView, context: context) }
}
#else
extension LeafWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ webView: WKWebView, context: Context) { update(webView, context: context) }
}
#endif

private extension URL {
    var withoutFragment: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.fragment = nil
        return components.url ?? self
    }
}
