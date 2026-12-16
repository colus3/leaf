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
    /// Office 계열(엑셀·파워포인트·워드·iWork·한글). Leaf에서는 QuickLook으로 읽기만 하고, 고치려면 다른 앱으로 보낸다.
    case office(OfficeApp)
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
            } else if let app = OfficeApp(extension: ext) {
                self = .office(app)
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
        case .office(let app): app.systemImage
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

/// Office 계열 파일을 보통 여는 앱. "Excel에서 열기" 같은 버튼 이름에 쓴다.
/// iOS는 다른 앱을 직접 실행할 수 없으므로 실제로는 "다른 앱으로 보내기" 목록에서 사용자가 고른다.
enum OfficeApp: String, Sendable, Equatable, CaseIterable {
    case excel, powerpoint, word, numbers, keynote, pages, hangul

    init?(extension ext: String) {
        let ext = ext.lowercased()
        if let app = Self.byExtension[ext] {
            self = app
            return
        }
        // 표에 없는 확장자도 시스템이 스프레드시트·프레젠테이션으로 아는 형식이면 같은 계열로 본다.
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .spreadsheet) {
            self = .excel
        } else if type.conforms(to: .presentation) {
            self = .powerpoint
        } else {
            return nil
        }
    }

    private static let byExtension: [String: OfficeApp] = [
        "xlsx": .excel, "xlsm": .excel, "xlsb": .excel, "xls": .excel, "xltx": .excel, "xltm": .excel, "ods": .excel,
        "pptx": .powerpoint, "pptm": .powerpoint, "ppt": .powerpoint, "ppsx": .powerpoint, "pps": .powerpoint,
        "potx": .powerpoint, "odp": .powerpoint,
        "docx": .word, "docm": .word, "doc": .word, "dotx": .word, "dotm": .word, "odt": .word,
        "numbers": .numbers, "key": .keynote, "pages": .pages,
        "hwp": .hangul, "hwpx": .hangul,
    ]

    /// 앱 이름 ("Excel에서 열기"의 앞부분)
    var name: String {
        switch self {
        case .excel: "Excel"
        case .powerpoint: "PowerPoint"
        case .word: "Word"
        case .numbers: "Numbers"
        case .keynote: "Keynote"
        case .pages: "Pages"
        case .hangul: "한글"
        }
    }

    var openTitle: String { "\(name)에서 열기" }

    var systemImage: String {
        switch self {
        case .excel, .numbers: "tablecells"
        case .powerpoint, .keynote: "rectangle.on.rectangle"
        case .word, .pages, .hangul: "doc.text"
        }
    }
}
