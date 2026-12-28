import Foundation

/// markdown/코드 문서를 렌더링하는 HTML 껍데기. 실제 변환은 번들의 leaf.js(markdown-it)가 한다.
enum RenderPage {
    enum Mode {
        case markdown
        case code(language: String?)
    }

    /// - preview: 편집기 미리보기용 껍데기. `window.LEAF.preview = true`를 넣어 leaf.js가 문서 안 스크립트를 실행하지 않고
    ///   `LeafRender.update(source)`/`scrollToLine(line)`로 다시 그릴 수 있게 한다.
    static func html(source: String, mode: Mode, title: String, pages: [String] = [], aliases: [String] = [], preview: Bool = false) -> String {
        // pages: 볼트 파일 상대경로. leaf.js가 없는 위키링크에 a.wikilink.missing을 붙이는 데 쓴다.
        struct Payload: Encodable {
            var mode: String
            var source: String
            var language: String?
            var pages: [String]
            var aliases: [String]
            /// nil이면 JSON에 넣지 않는다 (문서 보기 껍데기는 그대로).
            var preview: Bool?
        }
        let previewFlag: Bool? = preview ? true : nil
        let payload: Payload = switch mode {
        case .markdown: Payload(mode: "markdown", source: source, language: nil, pages: pages, aliases: aliases, preview: previewFlag)
        case .code(let language): Payload(mode: "code", source: source, language: language, pages: pages, aliases: aliases, preview: previewFlag)
        }
        // JSONEncoder는 "/"를 "\/"로 이스케이프하므로 문서 안의 </script>가 태그를 닫지 못한다.
        let json = (try? JSONEncoder().encode(payload)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let app = "\(LeafURL.scheme)://\(LeafURL.appHost)"

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <title>\(escape(title))</title>
        <link rel="stylesheet" href="\(app)/vendor/katex/katex.min.css">
        <link rel="stylesheet" href="\(app)/vendor/hljs/github.css" media="print, (prefers-color-scheme: light)">
        <link rel="stylesheet" href="\(app)/vendor/hljs/github-dark.css" media="screen and (prefers-color-scheme: dark)">
        <link rel="stylesheet" href="\(app)/leaf.css">
        </head>
        <body>
        <article id="leaf-doc" class="leaf-doc"></article>
        <script>window.LEAF = \(json);</script>
        <script src="\(app)/vendor/markdown-it.min.js"></script>
        <script src="\(app)/vendor/markdown-it-footnote.min.js"></script>
        <script src="\(app)/vendor/markdown-it-task-lists.min.js"></script>
        <script src="\(app)/vendor/katex/katex.min.js"></script>
        <script src="\(app)/vendor/texmath.js"></script>
        <script src="\(app)/vendor/hljs/highlight.min.js"></script>
        <script src="\(app)/leaf.js"></script>
        </body>
        </html>
        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
