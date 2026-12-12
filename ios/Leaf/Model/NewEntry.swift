import Foundation

/// 새 문서·새 폴더 이름 규칙. core/README.md의 "새 문서" 절과 같은 규칙이다.
///  - 이름 앞뒤 공백을 자른다.
///  - 문서는 항상 markdown: `.md`·`.markdown`으로 끝나면 그대로, 아니면 `.md`를 붙인다 (`a.txt` → `a.txt.md`).
///  - 거절: 빈 이름, `/`·`\`, 제어문자, `.`·`..`, `.`으로 시작, Windows 예약 이름, 끝의 점·공백, `:*?"<>|`, 255바이트 초과,
///    같은 폴더에 같은 이름(NFC+소문자 비교)이 이미 있음.
///  - 파일 이름은 NFC로 저장한다. 초기 내용은 `# <확장자를 뺀 이름>\n\n`.
enum NewEntry {
    enum Kind: Sendable { case document, folder }

    /// 이름이 왜 안 되는지. 화면에 그대로 보여 준다.
    enum Problem: Error, Equatable, LocalizedError {
        case empty
        case separator
        case controlCharacter
        case dotName
        case startsWithDot
        case reservedName
        case trailingDotOrSpace
        case invalidCharacter
        case tooLong
        case exists(String)

        var errorDescription: String? {
            switch self {
            case .empty: "이름을 입력하세요."
            case .separator: "이름에 / \\ 는 쓸 수 없습니다."
            case .controlCharacter: "이름에 제어문자는 쓸 수 없습니다."
            case .dotName: "‘.’, ‘..’은 이름으로 쓸 수 없습니다."
            case .startsWithDot: "이름은 점(.)으로 시작할 수 없습니다."
            case .reservedName: "Windows에서 쓰지 못하는 이름입니다 (CON, PRN, AUX, NUL, COM0~9, LPT0~9 등)."
            case .trailingDotOrSpace: "이름은 점(.)이나 공백으로 끝날 수 없습니다."
            case .invalidCharacter: "이름에 : * ? \" < > | 는 쓸 수 없습니다."
            case .tooLong: "이름이 너무 깁니다 (255바이트 이하)."
            case .exists(let name): "‘\(name)’이 이미 있습니다."
            }
        }
    }

    static let suggestedBase = "새 문서"
    static let suggestedFolderBase = "새 폴더"

    private static let reserved: Set<String> = {
        var names: Set<String> = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
        for n in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"] {
            names.insert("COM" + n)
            names.insert("LPT" + n)
        }
        return names
    }()

    /// 입력한 이름 → 실제로 만들 파일(폴더) 이름 (NFC). 규칙에 어긋나면 `Problem`을 던진다.
    /// - existing: 같은 폴더에 이미 있는 항목 이름들 (파일·폴더 모두)
    static func fileName(for input: String, kind: Kind, existing: [String]) throws(Problem) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        if trimmed.isEmpty { throw .empty }
        if trimmed.contains(where: { $0 == "/" || $0 == "\\" }) { throw .separator }
        if trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { throw .controlCharacter }
        if trimmed == "." || trimmed == ".." { throw .dotName }
        if trimmed.hasPrefix(".") { throw .startsWithDot }
        if trimmed.contains(where: { ":*?\"<>|".contains($0) }) { throw .invalidCharacter }
        if trimmed.hasSuffix(".") || trimmed.hasSuffix(" ") { throw .trailingDotOrSpace }

        var name = trimmed
        if kind == .document, !hasMarkdownExtension(name) { name += ".md" }
        // Windows는 첫 점 앞부분(끝 공백 무시)이 예약 이름이면 확장자가 있어도 막는다 (CON.md, CON .md 등).
        var stem = Substring(name.prefix(while: { $0 != "." }))
        while stem.last?.isWhitespace == true { stem = stem.dropLast() }
        if reserved.contains(stem.uppercased()) { throw .reservedName }
        if name.utf8.count > 255 { throw .tooLong }
        let key = compareKey(name)
        if let clash = existing.first(where: { compareKey($0) == key }) { throw .exists(clash.precomposedStringWithCanonicalMapping) }
        return name
    }

    /// 문제가 없으면 nil
    static func problem(for input: String, kind: Kind, existing: [String]) -> Problem? {
        do {
            _ = try fileName(for: input, kind: kind, existing: existing)
            return nil
        } catch {
            return error
        }
    }

    static func hasMarkdownExtension(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
    }

    /// 초기 내용: `# <확장자를 뺀 이름>\n\n`
    static func initialContent(fileName: String) -> String {
        "# \((fileName as NSString).deletingPathExtension)\n\n"
    }

    /// "새 문서", "새 문서 2" … 중 비어 있는 첫 이름 (문서는 `.md`를 붙여 비교한다)
    static func suggestedName(kind: Kind, existing: [String]) -> String {
        let base = kind == .document ? suggestedBase : suggestedFolderBase
        let keys = Set(existing.map(compareKey))
        var n = 1
        while true {
            let candidate = n == 1 ? base : "\(base) \(n)"
            let file = kind == .document ? candidate + ".md" : candidate
            if !keys.contains(compareKey(file)) { return candidate }
            n += 1
        }
    }

    /// 같은 이름 비교 키: NFC + 소문자
    static func compareKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// 폴더 안의 항목 이름들 (숨김 파일 포함)
    static func existingNames(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// 새 항목을 만들 수 있는 폴더인지: 볼트 안(심볼릭 링크를 풀어도), 실제로 있는 폴더, `.git` 안이 아님.
    /// core의 대상 폴더 규칙과 같다. 볼트 루트 자체도 된다.
    static func isValidTarget(_ folder: URL, root: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return false }
        let relative = path.dropFirst(rootPath.count).split(separator: "/")
        if relative.contains(where: { $0.lowercased() == ".git" || $0 == ".." }) { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// `folder` 안에 새 문서(또는 폴더)를 만들고 URL과 초기 내용을 돌려준다. 커밋은 하지 않는다.
    static func create(_ input: String, kind: Kind, in folder: URL) throws -> (url: URL, content: String) {
        let name = try fileName(for: input, kind: kind, existing: existingNames(in: folder))
        let url = folder.appending(path: name, directoryHint: kind == .folder ? .isDirectory : .notDirectory)
        switch kind {
        case .folder:
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw Problem.exists(name)
            }
            return (url, "")
        case .document:
            let content = initialContent(fileName: name)
            // 이미 있는 파일을 덮지 않는다 (검사와 쓰기 사이에 생긴 경우 포함).
            do {
                try Data(content.utf8).write(to: url, options: .withoutOverwriting)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw Problem.exists(name)
            }
            return (url, content)
        }
    }
}
