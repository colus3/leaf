import Foundation
import UniformTypeIdentifiers

/// 볼트 안의 파일/폴더 하나. 파일이면 `children == nil` (OutlineGroup이 펼침 버튼을 그리지 않음).
struct FileNode: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    var children: [FileNode]?

    var id: URL { url }
    var kind: DocumentKind { isDirectory ? .folder : DocumentKind(url: url) }
}

/// 파일을 어떤 방식으로 보여줄지 결정한다.
enum DocumentKind: Sendable, Equatable {
    case folder
    case markdown
    case html
    case pdf
    case image
    case text(language: String?)
    case unsupported

    init(url: URL) {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "md", "markdown", "mdown", "mkd", "mdx":
            self = .markdown
        case "html", "htm", "xhtml":
            self = .html
        case "pdf":
            self = .pdf
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "bmp", "ico", "avif":
            self = .image
        default:
            if let language = Self.codeLanguages[ext] {
                self = .text(language: language)
            } else if let type = UTType(filenameExtension: ext), type.conforms(to: .text) {
                self = .text(language: nil)
            } else {
                self = .unsupported
            }
        }
    }

    /// 확장자 → highlight.js 언어 이름
    private static let codeLanguages: [String: String] = [
        "txt": "plaintext", "log": "plaintext", "csv": "plaintext", "tsv": "plaintext",
        "json": "json", "jsonl": "json", "yaml": "yaml", "yml": "yaml", "toml": "ini", "ini": "ini",
        "xml": "xml", "plist": "xml", "css": "css", "scss": "scss",
        "js": "javascript", "mjs": "javascript", "ts": "typescript", "tsx": "typescript", "jsx": "javascript",
        "swift": "swift", "py": "python", "rb": "ruby", "go": "go", "rs": "rust", "java": "java",
        "kt": "kotlin", "c": "c", "h": "c", "cpp": "cpp", "hpp": "cpp", "m": "objectivec",
        "sh": "bash", "zsh": "bash", "bash": "bash", "sql": "sql", "diff": "diff", "patch": "diff",
    ]

    var systemImage: String {
        switch self {
        case .folder: "folder"
        case .markdown: "doc.richtext"
        case .html: "globe"
        case .pdf: "doc.text.image"
        case .image: "photo"
        case .text: "doc.plaintext"
        case .unsupported: "doc"
        }
    }

    static func isEditable(_ kind: DocumentKind) -> Bool {
        switch kind {
        case .markdown, .text: true
        default: false
        }
    }

    var isViewable: Bool {
        switch self {
        case .folder, .unsupported: false
        default: true
        }
    }
}
