import Foundation
import UIKit
import WebKit

/// "다른 형식으로 저장" 형식 (화면에서는 "내보내기"라는 말을 쓰지 않는다)
enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case pdf, html, markdown

    var id: String { rawValue }

    /// 저장 메뉴 항목
    var title: String {
        switch self {
        case .pdf: "PDF로 저장"
        case .html: "HTML로 저장"
        case .markdown: "Markdown으로 저장"
        }
    }

    /// "공유…" 하위 메뉴 항목
    var shareTitle: String {
        switch self {
        case .pdf: "PDF"
        case .html: "HTML"
        case .markdown: "Markdown"
        }
    }

    var systemImage: String {
        switch self {
        case .html: "chevron.left.forwardslash.chevron.right"
        case .markdown: "doc.plaintext"
        case .pdf: "doc.richtext"
        }
    }

    /// 이 파일을 저장할 수 있는 형식들. markdown은 셋 다, HTML 문서는 PDF·HTML(원본 그대로), 그 밖은 없음(버튼을 숨긴다).
    static func available(for url: URL) -> [ExportFormat] {
        switch DocumentKind(url: url) {
        case .markdown: [.pdf, .html, .markdown]
        case .html: [.pdf, .html]
        default: []
        }
    }
}

/// 만든 파일을 어떻게 넘길지
enum ExportDestination: Sendable {
    /// 파일 앱에서 저장 위치를 고른다 (주 흐름)
    case save
    /// 공유 시트 (AirDrop, 메일 등 보조 흐름)
    case share
}

/// 문서 하나를 PDF·HTML·Markdown 파일로 만든다. 결과는 임시 폴더(`tmp/LeafExport/<uuid>/`)에 쓰고
/// 파일 앱 저장 위치 선택(`UIDocumentPickerViewController(forExporting:)`) 또는 공유 시트로 넘긴다. 끝나면 임시 폴더를 지운다.
///
/// HTML·PDF는 화면의 웹뷰가 아니라 보이지 않는 웹뷰에 문서를 따로 렌더링해서 만든다.
/// 그래서 편집 중이거나 사이드바에서 고른(열려 있지 않은) 문서도 내보낼 수 있다.
@MainActor
enum DocumentExporter {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 내보낸 파일들을 담는 임시 폴더의 상위
    static var exportRoot: URL { FileManager.default.temporaryDirectory.appending(path: "LeafExport", directoryHint: .isDirectory) }

    /// 지난 내보내기에서 남은 임시 파일을 지운다 (앱 시작·새 내보내기 전).
    static func removeLeftovers() {
        try? FileManager.default.removeItem(at: exportRoot)
    }

    /// 만든 파일들. 저장·공유가 끝나면 `directory`를 지운다.
    struct Output {
        /// 넘길 항목 (Markdown + 이미지 저장이면 md 파일과 `_files` 폴더 두 개)
        let items: [URL]
        let directory: URL
    }

    static func export(_ file: URL, as format: ExportFormat, for destination: ExportDestination, workspace: Workspace) async throws -> Output {
        guard let root = workspace.rootURL else { throw Failure(message: "열린 볼트가 없습니다.") }
        let directory = exportRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = file.deletingPathExtension().lastPathComponent
        do {
            let items: [URL]
            switch format {
            case .markdown:
                items = try exportMarkdown(file, name: name, root: root, workspace: workspace, into: directory,
                                           zipped: destination == .share)
            case .html:
                items = [try await exportHTML(file, name: name, workspace: workspace, into: directory)]
            case .pdf:
                items = [try await exportPDF(file, name: name, workspace: workspace, into: directory)]
            }
            return Output(items: items, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // MARK: - Markdown

    /// asset이 없으면 `<이름>.md` 하나. 있으면 저장은 `<이름>.md`와 `<이름>_files/` 폴더를 함께 고른 위치에 복사하고,
    /// 공유는 `<이름>/`(md + `_files`)을 묶은 `<이름>.zip` 하나를 넘긴다 (공유 시트에 폴더를 넘기면 받는 앱마다 동작이 달라서).
    private static func exportMarkdown(_ file: URL, name: String, root: URL, workspace: Workspace, into directory: URL, zipped: Bool) throws -> [URL] {
        guard let data = try? Data(contentsOf: file) else { throw Failure(message: "문서를 읽지 못했습니다.") }
        let result = MarkdownExporter.export(
            source: String(decoding: data, as: UTF8.self),
            document: file,
            root: root,
            resolve: { workspace.resolveWikilink($0) }
        )
        if result.assets.isEmpty {
            return [try MarkdownExporter.write(result, documentName: name, to: directory)]
        }
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        let md = try MarkdownExporter.write(result, documentName: name, to: folder)
        if zipped { return [try zip(folder, as: directory.appending(path: name + ".zip"))] }
        return [md, folder.appending(path: name + "_files", directoryHint: .isDirectory)]
    }

    /// `NSFileCoordinator`의 `.forUploading`은 폴더를 zip으로 묶은 임시 파일을 준다 (블록 안에서만 유효해 복사해 둔다).
    static func zip(_ folder: URL, as destination: URL) throws -> URL {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zipped in
            do {
                try FileManager.default.copyItem(at: zipped, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError { throw error }
        return destination
    }

    // MARK: - HTML

    private static func exportHTML(_ file: URL, name: String, workspace: Workspace, into directory: URL) async throws -> URL {
        let output = directory.appending(path: name + ".html")
        if DocumentKind(url: file) == .html {
            // HTML 문서는 원본 그대로가 가장 정확하다.
            try FileManager.default.copyItem(at: file, to: output)
            return output
        }
        let page = try await RenderedPage.load(file, workspace: workspace)
        defer { page.close() }
        let supported = try await page.webView.callAsyncJavaScript(
            "return typeof window.LeafRender?.exportHTML === 'function'", contentWorld: .page) as? Bool ?? false
        guard supported else {
            throw Failure(message: "이 버전의 렌더러는 HTML 저장을 지원하지 않습니다. PDF나 Markdown으로 저장해 주세요.")
        }
        let html = try await page.webView.callAsyncJavaScript(
            "return await LeafRender.exportHTML({title})",
            arguments: ["title": workspace.titles[file] ?? name],
            contentWorld: .page
        )
        guard let html = html as? String, !html.isEmpty else { throw Failure(message: "HTML을 만들지 못했습니다.") }
        try Data(html.utf8).write(to: output, options: .atomic)
        return output
    }

    // MARK: - PDF

    /// A4 크기로 페이지를 나눈 PDF. 한 장짜리 긴 PDF(`createPDF`)가 아니라 인쇄와 같은 페이지 나눔을 쓴다.
    private static func exportPDF(_ file: URL, name: String, workspace: Workspace, into directory: URL) async throws -> URL {
        let page = try await RenderedPage.load(file, workspace: workspace)
        defer { page.close() }
        // 렌더러의 인쇄 준비: 지연 렌더(Mermaid·글꼴·이미지)를 기다리고 Mermaid를 밝은 테마로 (design/README.md "내보내기·인쇄 API")
        _ = try? await page.webView.callAsyncJavaScript(
            "if (window.LeafRender && LeafRender.preparePrint) { await LeafRender.preparePrint(); } return true", contentWorld: .page)
        let data = paginatedPDF(from: page.webView)
        _ = try? await page.webView.callAsyncJavaScript(
            "if (window.LeafRender && LeafRender.finishPrint) { LeafRender.finishPrint(); } return true", contentWorld: .page)
        guard !data.isEmpty else { throw Failure(message: "PDF를 만들지 못했습니다.") }
        let output = directory.appending(path: name + ".pdf")
        try data.write(to: output, options: .atomic)
        return output
    }

    /// A4(595×842pt), 여백 40pt
    static let paperSize = CGSize(width: 595.2, height: 841.8)
    static let pageMargin: CGFloat = 40

    private static func paginatedPDF(from webView: WKWebView) -> Data {
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(webView.viewPrintFormatter(), startingAtPageAt: 0)
        let paper = CGRect(origin: .zero, size: paperSize)
        renderer.setValue(NSValue(cgRect: paper), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: paper.insetBy(dx: pageMargin, dy: pageMargin)), forKey: "printableRect")

        // 인쇄 화면 없이 페이지를 바로 PDF로 그린다.
        let count = renderer.numberOfPages
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: count))
        return UIGraphicsPDFRenderer(bounds: paper).pdfData { context in
            for index in 0..<count {
                context.beginPage()
                renderer.drawPage(at: index, in: context.pdfContextBounds)
            }
        }
    }

    // MARK: - 저장 위치 선택 · 공유 시트

    /// 파일 앱의 저장 위치 선택 화면을 띄운다. 고른 폴더에 복사(asCopy)하고, 끝나거나 취소하면 임시 폴더를 지운다.
    static func save(_ output: Output, onSaved: @escaping @MainActor ([URL]) -> Void) {
        guard let presenter = topViewController() else {
            try? FileManager.default.removeItem(at: output.directory)
            return
        }
        let picker = UIDocumentPickerViewController(forExporting: output.items, asCopy: true)
        let delegate = SavePickerDelegate(directory: output.directory, onSaved: onSaved)
        picker.delegate = delegate
        SavePickerDelegate.active = delegate
        presenter.present(picker, animated: true)
    }

    /// 공유 시트를 띄운다. iPad는 popover가 `anchor`(창 좌표, 없으면 오른쪽 위)를 가리킨다. 닫히면 임시 폴더를 지운다.
    /// 인쇄는 넣지 않는다 (저장·공유만).
    static func share(_ output: Output, anchor: CGRect? = nil) {
        guard let presenter = topViewController() else {
            try? FileManager.default.removeItem(at: output.directory)
            return
        }
        let controller = UIActivityViewController(activityItems: output.items, applicationActivities: nil)
        controller.excludedActivityTypes = [.print]
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: output.directory)
        }
        if let popover = controller.popoverPresentationController {
            let view = presenter.view!
            popover.sourceView = view
            popover.sourceRect = anchor ?? CGRect(x: view.bounds.maxX - 60, y: view.safeAreaInsets.top, width: 1, height: 1)
            if anchor == nil { popover.permittedArrowDirections = [.up] }
        }
        presenter.present(controller, animated: true)
    }

    static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
    }

    private static func topViewController() -> UIViewController? {
        var top = keyWindow()?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// 저장 위치 선택이 끝나면 임시 폴더를 지운다. 피커는 delegate를 약하게 잡으므로 끝날 때까지 여기서 붙잡아 둔다.
@MainActor
final class SavePickerDelegate: NSObject, UIDocumentPickerDelegate {
    static var active: SavePickerDelegate?
    private let directory: URL
    private let onSaved: @MainActor ([URL]) -> Void

    init(directory: URL, onSaved: @escaping @MainActor ([URL]) -> Void) {
        self.directory = directory
        self.onSaved = onSaved
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish()
        onSaved(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish() }

    private func finish() {
        try? FileManager.default.removeItem(at: directory)
        if Self.active === self { Self.active = nil }
    }
}

/// 내보내기용으로 문서를 렌더링한 보이지 않는 웹뷰. 창 밖 좌표에 붙여 두어 레이아웃·이미지 로드가 정상으로 돌게 한다.
@MainActor
final class RenderedPage: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let schemeHandler = LeafSchemeHandler()
    private var continuation: CheckedContinuation<Void, Error>?

    /// 렌더러가 준비될 때까지 기다리는 최대 시간
    private static let timeout: Duration = .seconds(20)

    private init(workspace: Workspace) {
        schemeHandler.workspace = workspace
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(schemeHandler, forURLScheme: LeafURL.scheme)
        webView = WKWebView(frame: CGRect(origin: .zero, size: CGSize(width: 820, height: 1100)), configuration: config)
        super.init()
        webView.navigationDelegate = self
        // 다크 모드에서도 종이처럼 밝은 테마로 렌더링한다.
        webView.overrideUserInterfaceStyle = .light
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
    }

    static func load(_ file: URL, workspace: Workspace) async throws -> RenderedPage {
        let page = RenderedPage(workspace: workspace)
        if let window = DocumentExporter.keyWindow() {
            page.webView.frame.origin = CGPoint(x: -page.webView.frame.width - 1000, y: 0)
            window.addSubview(page.webView)
        }
        do {
            try await page.load(workspace.webURL(for: file))
            try await page.waitUntilRendered(markdown: DocumentKind(url: file) != .html)
            return page
        } catch {
            page.close()
            throw error
        }
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
    }

    private func load(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
            Task { [weak self] in
                try? await Task.sleep(for: Self.timeout)
                self?.finish(DocumentExporter.Failure(message: "문서를 렌더링하는 데 시간이 너무 오래 걸립니다."))
            }
        }
    }

    /// markdown은 leaf.js 준비(`LeafRender.ready`)를, 모든 문서는 글꼴·이미지 로드를 기다린다. Mermaid 등 비동기 그림을 위해 조금 더 쉰다.
    private func waitUntilRendered(markdown: Bool) async throws {
        let script = """
        const deadline = Date.now() + 10000;
        if (markdown) {
          while (!(window.LeafRender && window.LeafRender.ready) && Date.now() < deadline) {
            await new Promise(r => setTimeout(r, 50));
          }
        }
        if (document.fonts && document.fonts.ready) await document.fonts.ready;
        await Promise.all(Array.from(document.images).filter(i => !i.complete).map(i => new Promise(r => {
          i.addEventListener('load', r, { once: true });
          i.addEventListener('error', r, { once: true });
          setTimeout(r, 5000);
        })));
        await new Promise(r => setTimeout(r, markdown ? 600 : 300));
        return true;
        """
        _ = try await webView.callAsyncJavaScript(script, arguments: ["markdown": markdown], contentWorld: .page)
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error) }

    /// 내보내기 웹뷰에서는 어떤 링크로도 이동하지 않는다 (문서 안 스크립트의 location 변경 포함).
    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        let allow = continuation != nil || !isMainFrame
        decisionHandler(allow ? .allow : .cancel)
    }
}

// MARK: - Workspace에서 다른 형식으로 저장

extension Workspace {
    /// 문서 하나를 다른 형식 파일로 만들어 저장 위치 선택(또는 공유 시트)을 띄운다. 편집 중인 문서면 먼저 저장한다.
    /// - anchor: 공유 시트 iPad popover가 가리킬 창 좌표 (nil이면 툴바 오른쪽 위)
    func export(_ file: URL, as format: ExportFormat, to destination: ExportDestination = .save, anchor: CGRect? = nil) {
        guard exportingFormat == nil else { return }
        exportingFormat = format
        Task {
            defer { exportingFormat = nil }
            if isEditing, selection == file, hasUnsavedEdits {
                requestSave()
                // 편집기는 다음 화면 갱신에서 저장한다.
                for _ in 0..<20 where hasUnsavedEdits { try? await Task.sleep(for: .milliseconds(25)) }
                if hasUnsavedEdits {
                    errorMessage = "편집 중인 내용을 저장하지 못해 \(format.shareTitle) 파일을 만들지 않았습니다. 저장한 뒤 다시 시도해 주세요."
                    return
                }
            }
            DocumentExporter.removeLeftovers()
            do {
                let output = try await DocumentExporter.export(file, as: format, for: destination, workspace: self)
                switch destination {
                case .save:
                    DocumentExporter.save(output) { urls in
                        let name = urls.first?.lastPathComponent ?? file.lastPathComponent
                        self.notice = WorkspaceNotice(message: "‘\(name)’을(를) 저장했습니다.")
                    }
                case .share:
                    DocumentExporter.share(output, anchor: anchor)
                }
            } catch {
                errorMessage = "\(format.shareTitle) 파일을 만들지 못했습니다: \(error.localizedDescription)"
            }
        }
    }
}
