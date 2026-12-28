import SwiftUI
import WebKit

/// 편집 중인 markdown 원문을 문서 보기와 같은 렌더러로 보여 주는 미리보기.
///
/// 처음에는 `leaf://vault/<경로>?preview`를 로드한다. 스킴 핸들러가 디스크 대신 편집 중인 원문으로
/// `RenderPage` 껍데기(`window.LEAF.preview = true`)를 만들어 주므로 이미지·위키링크가 문서 보기와 똑같다.
/// 이후 입력은 200ms 디바운스해서 `LeafRender.update(source)`로 다시 그린다(스크롤 유지).
/// leaf.js에 `LeafRender.update`가 없으면 스크롤 위치를 기억해 두고 페이지를 다시 로드한다.
@MainActor
struct MarkdownPreviewView {
    let workspace: Workspace
    let fileURL: URL
    let text: String
    /// 나란히 보기에서 따라갈 원문 줄(0부터). nil이면 스크롤을 건드리지 않는다.
    let cursorLine: Int?
    /// 다른 문서로 가는 링크를 눌렀을 때. 편집 화면이 저장 확인 후 이동을 처리한다.
    let onInternalLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(workspace: workspace)
    }

    private func makeWebView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        coordinator.text = text
        coordinator.onInternalLink = onInternalLink

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(coordinator.schemeHandler, forURLScheme: LeafURL.scheme)
        // userContentController는 핸들러를 강하게 잡으므로 약한 참조 상자를 거친다.
        config.userContentController.add(WeakScriptHandler(coordinator), name: Coordinator.readyMessage)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.isInspectable = true
        webView.accessibilityIdentifier = "editor-preview"
        coordinator.webView = webView
        coordinator.loadPreview(of: workspace.webURL(for: fileURL))
        return webView
    }

    private func update(context: Context) {
        let coordinator = context.coordinator
        coordinator.onInternalLink = onInternalLink
        coordinator.setText(text, cursorLine: cursorLine)
    }

    static func dismantle(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.readyMessage)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let readyMessage = "leafPreviewReady"

        let workspace: Workspace
        let schemeHandler = LeafSchemeHandler()
        weak var webView: WKWebView?
        var onInternalLink: ((URL) -> Void)?

        /// 웹뷰에 반영할 최신 원문 (스킴 핸들러가 다시 로드할 때도 이 값을 쓴다)
        var text = ""
        private var renderedText: String?
        private var cursorLine: Int?
        private var scrolledLine: Int?
        private var loadedURL: URL?
        /// leaf.js가 `LeafRender.update`를 제공하는지. nil이면 아직 모른다(페이지 로드 중).
        private var supportsUpdate: Bool?
        private var isLoading = false
        /// 다시 로드하는 대체 동작에서 로드 뒤 되돌릴 스크롤 위치
        private var pendingScrollY: Double?
        private var updateTask: Task<Void, Never>?

        init(workspace: Workspace) {
            self.workspace = workspace
            super.init()
            schemeHandler.workspace = workspace
            schemeHandler.previewSource = { [weak self] in self?.text }
        }

        func cancel() {
            updateTask?.cancel()
        }

        func loadPreview(of documentURL: URL) {
            var components = URLComponents(url: documentURL, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            components?.query = "preview"
            guard let url = components?.url, let webView else { return }
            loadedURL = url
            isLoading = true
            renderedText = text
            webView.load(URLRequest(url: url))
        }

        func setText(_ newText: String, cursorLine line: Int?) {
            let textChanged = newText != text
            let lineChanged = line != cursorLine
            text = newText
            cursorLine = line
            guard textChanged || lineChanged else { return }
            updateTask?.cancel()
            updateTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }

        /// 디바운스가 끝난 뒤 웹뷰에 반영한다.
        private func flush() {
            guard let webView, !isLoading else { return }   // 로드가 끝나면 didFinish/ready에서 다시 부른다
            if text != renderedText {
                if supportsUpdate == true {
                    renderedText = text
                    webView.callAsyncJavaScript(
                        "if (window.LeafRender && LeafRender.update) { LeafRender.update(source) }",
                        arguments: ["source": text], in: nil, in: .page
                    ) { [weak self] _ in self?.syncScroll(force: true) }
                    return
                }
                reloadKeepingScroll()
                return
            }
            syncScroll(force: false)
        }

        /// 대체 동작: 스크롤 위치를 기억하고 다시 로드한다 (스킴 핸들러가 최신 원문으로 껍데기를 만든다).
        private func reloadKeepingScroll() {
            guard let webView, let loadedURL else { return }
            isLoading = true
            renderedText = text
            webView.evaluateJavaScript("window.scrollY") { [weak self] value, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingScrollY = value as? Double ?? (value as? NSNumber)?.doubleValue
                    webView.load(URLRequest(url: loadedURL))
                }
            }
        }

        /// 커서 줄로 미리보기를 스크롤한다 (leaf.js의 `LeafRender.scrollToLine`, 없으면 아무것도 안 함).
        private func syncScroll(force: Bool) {
            guard let webView, let line = cursorLine else { return }
            guard force || line != scrolledLine else { return }
            scrolledLine = line
            webView.callAsyncJavaScript(
                "if (window.LeafRender && LeafRender.scrollToLine) { LeafRender.scrollToLine(line) }",
                arguments: ["line": line], in: nil, in: .page, completionHandler: nil
            )
        }

        private func pageDidBecomeReady(supportsUpdate supported: Bool) {
            supportsUpdate = supported
            isLoading = false
            if let y = pendingScrollY {
                pendingScrollY = nil
                webView?.callAsyncJavaScript("window.scrollTo(0, y)", arguments: ["y": y], in: nil, in: .page, completionHandler: nil)
            }
            scrolledLine = nil
            flush()
        }

        // MARK: 메시지 · 탐색

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == Self.readyMessage else { return }
            pageDidBecomeReady(supportsUpdate: true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // ready 메시지를 보내지 않는 leaf.js(아직 API가 없음)도 있으니 직접 확인한다.
            webView.evaluateJavaScript("!!(window.LeafRender && LeafRender.update)") { [weak self] value, _ in
                MainActor.assumeIsolated {
                    guard let self, self.isLoading else { return }
                    self.pageDidBecomeReady(supportsUpdate: value as? Bool ?? false)
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            isLoading = false
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = action.request.url else { return decisionHandler(.allow) }
            let isMainFrame = action.targetFrame?.isMainFrame ?? true
            if url == loadedURL || !isMainFrame && action.targetFrame != nil {
                return decisionHandler(.allow)
            }
            switch url.scheme?.lowercased() {
            case LeafURL.scheme:
                if url.host() == LeafURL.appHost { return decisionHandler(.allow) }
                // 같은 문서 안의 #앵커는 미리보기 안에서 이동한다.
                if url.host() != LeafURL.wikilinkHost, url.withoutQueryAndFragment == loadedURL?.withoutQueryAndFragment {
                    scrollToFragment(url.fragment(percentEncoded: false))
                    return decisionHandler(.cancel)
                }
                // [[지금 문서#헤딩]]도 떠나지 않고 이동한다.
                if url.host() == LeafURL.wikilinkHost,
                   let target = workspace.resolveWikilink(String(url.path(percentEncoded: false).dropFirst())),
                   workspace.webURL(for: target).withoutQueryAndFragment == loadedURL?.withoutQueryAndFragment {
                    scrollToFragment(url.fragment(percentEncoded: false))
                    return decisionHandler(.cancel)
                }
                onInternalLink?(url)
                decisionHandler(.cancel)
            case "http", "https", "mailto", "tel":
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            default:
                decisionHandler(.allow)
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for action: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = action.request.url {
                if url.scheme == LeafURL.scheme { onInternalLink?(url) } else { UIApplication.shared.open(url) }
            }
            return nil
        }

        private func scrollToFragment(_ fragment: String?) {
            guard let webView, let fragment, !fragment.isEmpty else { return }
            webView.callAsyncJavaScript(
                "const el = document.getElementById(id); if (el) el.scrollIntoView()",
                arguments: ["id": fragment], in: nil, in: .page, completionHandler: nil
            )
        }
    }
}

extension MarkdownPreviewView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ webView: WKWebView, context: Context) { update(context: context) }
    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(webView, coordinator: coordinator) }
}

/// WKUserContentController가 코디네이터를 붙잡아 웹뷰와 순환 참조가 생기지 않게 한다.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

private extension URL {
    var withoutQueryAndFragment: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.fragment = nil
        components.query = nil
        return components.url ?? self
    }
}
