import Foundation
import UniformTypeIdentifiers
import WebKit

/// leaf:// 요청을 처리한다. 앱 리소스, 볼트 파일, 위키링크 대상을 한 출처(origin)로 제공해서
/// markdown 안의 상대 경로 이미지나 HTML 문서의 상대 경로 스크립트가 그대로 동작하게 한다.
@MainActor
final class LeafSchemeHandler: NSObject, WKURLSchemeHandler {
    weak var workspace: Workspace?
    /// 편집기 미리보기: `leaf://vault/<경로>?preview` 요청에 디스크 대신 이 내용(편집 중인 원문)을 렌더링한다.
    /// nil이면 preview 요청도 디스크 내용을 쓴다.
    var previewSource: (@MainActor () -> String?)?

    private static let webRoot = Bundle.main.url(forResource: "web", withExtension: nil)

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        #if DEBUG
        PerfTrace.mark("scheme start \(url.host() ?? "")\(url.path(percentEncoded: false))")
        let (status, data, mimeType) = PerfTrace.measure("scheme \(url.lastPathComponent)") { response(for: url) }
        #else
        let (status, data, mimeType) = response(for: url)
        #endif
        let headers = [
            "Content-Type": mimeType,
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            // 번들 파일(leaf://app)은 바뀌지 않으니 캐시를 허용하고, 볼트 파일은 항상 새로 읽는다.
            "Cache-Control": url.host() == LeafURL.appHost ? "max-age=31536000, immutable" : "no-store",
        ]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    private func response(for url: URL) -> (Int, Data, String) {
        let path = url.path(percentEncoded: false)
        switch url.host() {
        case LeafURL.appHost:
            guard let root = Self.webRoot else { return notFound(path) }
            let file = root.appending(path: path).standardizedFileURL
            guard file.path.hasPrefix(root.standardizedFileURL.path) else { return notFound(path) }
            return serveRaw(file)

        case LeafURL.vaultHost:
            guard let file = workspace?.fileURL(forVaultPath: path) else { return notFound(path) }
            let query = url.query() ?? ""
            if query.contains("preview") { return servePreview(file) }
            let raw = query.contains("raw")
            return raw ? serveRaw(file) : serveDocument(file)

        case LeafURL.wikilinkHost:
            // ![[이미지.png]] 같은 임베드
            guard let file = workspace?.resolveWikilink(String(path.dropFirst())) else { return notFound(path) }
            return serveRaw(file)

        default:
            return notFound(path)
        }
    }

    /// markdown/텍스트는 렌더링 페이지로 감싸고, 나머지(HTML, 이미지 등)는 그대로 보낸다.
    private func serveDocument(_ file: URL) -> (Int, Data, String) {
        let kind = DocumentKind(url: file)
        switch kind {
        case .markdown, .text:
            guard let data = try? Data(contentsOf: file) else { return notFound(file.path) }
            let source = String(decoding: data, as: UTF8.self)
            let mode: RenderPage.Mode = if case .text(let language) = kind { .code(language: language) } else { .markdown }
            #if DEBUG
            PerfTrace.note("pages=\(workspace?.pagePaths.count ?? 0) source=\(data.count)B")
            #endif
            let html = RenderPage.html(source: source, mode: mode, title: file.lastPathComponent, pages: workspace?.pagePaths ?? [], aliases: workspace?.aliasNames ?? [])
            return (200, Data(html.utf8), "text/html; charset=utf-8")
        default:
            return serveRaw(file)
        }
    }

    /// 편집기 미리보기 껍데기. 문서 보기와 같은 URL(같은 origin·기준 경로)에서 열리므로 상대 경로 이미지·위키링크가 똑같이 보인다.
    private func servePreview(_ file: URL) -> (Int, Data, String) {
        let source: String
        if let text = previewSource?() {
            source = text
        } else if let data = try? Data(contentsOf: file) {
            source = String(decoding: data, as: UTF8.self)
        } else {
            return notFound(file.path)
        }
        let html = RenderPage.html(source: source, mode: .markdown, title: file.lastPathComponent,
                                   pages: workspace?.pagePaths ?? [], aliases: workspace?.aliasNames ?? [], preview: true)
        return (200, Data(html.utf8), "text/html; charset=utf-8")
    }

    private func serveRaw(_ file: URL) -> (Int, Data, String) {
        guard let data = try? Data(contentsOf: file) else { return notFound(file.path) }
        return (200, data, Self.mimeType(for: file))
    }

    private func notFound(_ path: String) -> (Int, Data, String) {
        (404, Data("Not found: \(path)".utf8), "text/plain; charset=utf-8")
    }

    static func mimeType(for file: URL) -> String {
        let ext = file.pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "woff2": return "font/woff2"
        default:
            let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
            return mime.hasPrefix("text/") ? mime + "; charset=utf-8" : mime
        }
    }
}
