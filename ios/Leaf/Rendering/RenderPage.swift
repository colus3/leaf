import Foundation

/// markdown/코드 문서를 렌더링하는 HTML 껍데기. 실제 변환은 번들의 leaf.js(markdown-it)가 한다.
enum RenderPage {
    enum Mode {
        case markdown
        case code(language: String?)
    }

    static func html(source: String, mode: Mode, title: String) -> String {
        let payload: [String: String?] = switch mode {
        case .markdown: ["mode": "markdown", "source": source, "language": nil]
        case .code(let language): ["mode": "code", "source": source, "language": language]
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
        <link rel="stylesheet" href="\(app)/vendor/hljs/github.css" media="(prefers-color-scheme: light)">
        <link rel="stylesheet" href="\(app)/vendor/hljs/github-dark.css" media="(prefers-color-scheme: dark)">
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
