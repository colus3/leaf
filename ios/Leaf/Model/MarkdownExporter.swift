import Foundation

/// 문서 하나를 볼트 밖에서도 읽히는 markdown으로 바꾼다 (내보내기). 규칙은 core/README.md "내보내기"와 같다.
///
/// - frontmatter, 코드 블록·인라인 코드 안은 그대로 둔다. callout도 그대로다.
/// - `[[대상]]`, `[[대상|라벨]]`, `[[대상#헤딩]]`: 찾으면 `[라벨](<문서 폴더 기준 상대경로#slug>)`, 못 찾으면 라벨 텍스트만.
///   `[[#헤딩]]` → `[헤딩](#slug)`.
/// - `![[파일]]`: 이미지면 `<문서이름>_files/`로 복사해 `![설명](<…>)`(크기가 있으면 `<img>`), 다른 파일은 복사해 `[파일명](<…>)`,
///   markdown 임베드는 링크로 바꾼다. 못 찾으면 텍스트만.
/// - 일반 `![](상대경로)`, `<img src="상대경로">`가 볼트 안 파일이면 복사하고 경로를 바꾼다. 외부 URL은 그대로.
enum MarkdownExporter {
    struct Asset: Equatable, Sendable {
        /// 볼트 안 원본 파일
        let source: URL
        /// `<문서이름>_files/` 안의 파일 이름 (충돌하면 `img-2.png`)
        let name: String
    }

    struct Result: Equatable, Sendable {
        var text: String
        var assets: [Asset]
    }

    /// 렌더러 `leaf.js`의 `slugify`와 똑같이 헤딩 id를 만든다:
    /// `trim().toLowerCase()` → 공백 묶음을 `-`로 → 문자(`\p{L}`)·숫자(`\p{N}`)·`-`·`_` 외에는 지운다.
    static func slugify(_ text: String) -> String {
        let lowered = jsLowercased(jsTrim(text))
        var result = String.UnicodeScalarView()
        var inSpace = false
        for scalar in lowered.unicodeScalars {
            if isJSWhitespace(scalar) {
                if !inSpace { result.append("-") }
                inSpace = true
                continue
            }
            inSpace = false
            if scalar == "-" || scalar == "_" || isLetterOrNumber(scalar) { result.append(scalar) }
        }
        return String(result)
    }

    /// 이미지로 보는 확장자 (core `is_image`와 같다: 렌더러 IMAGE_RE + ico)
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "svg", "webp", "avif", "heic", "bmp", "ico"]

    /// - Parameters:
    ///   - source: 문서 원문
    ///   - document: 내보낼 문서 파일 (볼트 안)
    ///   - root: 볼트 루트
    ///   - stem: asset 폴더 이름 앞부분 (`<stem>_files`). nil이면 문서 파일 이름에서 확장자를 뗀 것
    ///   - resolve: 위키링크 대상 → 파일 (VaultScanner 해석 규칙)
    ///   - fileExists: 일반 이미지 경로가 실제 파일인지
    static func export(
        source: String,
        document: URL,
        root: URL,
        stem: String? = nil,
        resolve: (String) -> URL?,
        fileExists: (URL) -> Bool = { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    ) -> Result {
        let root = root.standardizedFileURL
        let document = document.standardizedFileURL
        let folder = document.deletingLastPathComponent()
        let filesDir = (stem ?? document.deletingPathExtension().lastPathComponent) + "_files"
        var assets = AssetTable()

        let ns = source as NSString
        let skipped = [frontmatterRange(in: source)].compactMap { $0 } + VaultScanner.codeRanges(in: source)
        func isSkipped(_ range: NSRange) -> Bool { skipped.contains { NSIntersectionRange($0, range).length > 0 } }

        /// 볼트 안의 파일인지 (밖으로 나가는 경로는 복사하지 않는다)
        func inVault(_ url: URL) -> Bool { url.path.hasPrefix(root.path + "/") }

        func assetPath(for file: URL) -> String { filesDir + "/" + assets.name(for: file) }

        // 바꿀 구간을 모두 모은 뒤 앞에서부터 적용한다. 겹치면 앞의 것만 쓴다 (core와 같다).
        // asset 번호가 원문 순서대로 붙도록 구간을 먼저 모으고, 위치 순으로 변환한다.
        enum Token { case wikilink(String, embed: Bool), image(String), html(String) }
        var tokens: [(range: NSRange, token: Token)] = []
        let full = NSRange(location: 0, length: ns.length)
        for match in wikilinkRegex.matches(in: source, range: full) where !isSkipped(match.range) {
            tokens.append((match.range, .wikilink(ns.substring(with: match.range(at: 2)), embed: match.range(at: 1).length > 0)))
        }
        for (range, dest) in markdownImageDestinations(in: ns) where !isSkipped(range) {
            tokens.append((range, .image(dest)))
        }
        for (range, value) in htmlImageSources(in: source) where !isSkipped(range) {
            tokens.append((range, .html(value)))
        }
        tokens.sort { $0.range.location < $1.range.location }

        var output = ""
        var cursor = 0
        for (range, token) in tokens where range.location >= cursor {
            let replacement: String?
            switch token {
            case .wikilink(let inner, let embed): replacement = wikilink(inner, embed: embed)
            case .image(let dest): replacement = localFile(dest).map { "<\(markdownPath(assetPath(for: $0)))>" }
            case .html(let value): replacement = localFile(value).map { htmlPath(assetPath(for: $0)) }
            }
            guard let replacement else { continue }
            output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            output += replacement
            cursor = NSMaxRange(range)
        }
        output += ns.substring(from: cursor)
        return Result(text: output, assets: assets.list)

        // MARK: 내부 함수

        /// 위키링크 하나를 표준 markdown으로. nil이면 그대로 둔다. (core `convert_wikilink`)
        func wikilink(_ inner: String, embed: Bool) -> String? {
            let (namePart, rawAlias) = splitOnce(inner, "|")
            let (rawPage, rawHeading) = splitOnce(namePart, "#")
            let page = rawPage.trimmingCharacters(in: .whitespacesAndNewlines)
            // 라벨·헤딩은 앞뒤 공백을 자르고, 빈 값은 없는 것으로 본다.
            let alias = rawAlias.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            let heading = rawHeading.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }

            // [[#헤딩]]: 같은 문서 안
            if page.isEmpty {
                guard let heading else { return nil }
                return "[\(escapeLabel(alias ?? heading))](#\(slugify(heading)))"
            }
            let size = embed ? alias.flatMap(imageSize) : nil

            // 못 찾음: 텍스트만 (라벨, 없으면 렌더러가 보여 주는 이름)
            guard let found = resolve(page)?.standardizedFileURL, inVault(found) else {
                if let alias, size == nil { return alias }
                if let heading, !embed { return "\(page) › \(heading)" }
                return page
            }
            let isMarkdown = DocumentKind(url: found) == .markdown

            // 임베드: 이미지·기타 파일은 asset으로
            if embed, !isMarkdown {
                let target = assetPath(for: found)
                if imageExtensions.contains(found.pathExtension.lowercased()) {
                    if let size {
                        let height = size.height.map { " height=\"\($0)\"" } ?? ""
                        return "<img src=\"\(htmlPath(target))\" width=\"\(size.width)\"\(height)>"
                    }
                    return "![\(escapeLabel(alias ?? page))](<\(markdownPath(target))>)"
                }
                let name = found.lastPathComponent
                let label = size != nil ? name : (alias ?? name)
                return "[\(escapeLabel(label))](<\(markdownPath(target))>)"
            }

            // 문서 링크 (markdown 임베드 포함)
            let name = displayName(found.lastPathComponent)
            let label: String
            if let alias, size == nil {
                label = alias
            } else if let heading {
                label = "\(name) › \(heading)"
            } else {
                label = name
            }
            let anchor = heading.map { "#" + slugify($0) } ?? ""
            let href = found == document && !anchor.isEmpty
                ? anchor
                : "<\(markdownPath(relativePath(from: folder, to: found)))\(anchor)>"
            return "[\(escapeLabel(label))](\(href))"
        }

        /// 일반 이미지 경로가 볼트 안의 markdown이 아닌 파일이면 그 파일 (core `resolve_relative_link`와 같은 해석)
        func localFile(_ raw: String) -> URL? {
            var href = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while href.hasPrefix("<") { href.removeFirst() }
            while href.hasSuffix(">") { href.removeLast() }
            guard !href.isEmpty, !href.hasPrefix("#"), !href.contains("://"), !href.hasPrefix("mailto:") else { return nil }
            if let cut = href.firstIndex(where: { $0 == "#" || $0 == "?" }) { href = String(href[..<cut]) }
            let decoded = percentDecode(href)
            guard !decoded.isEmpty else { return nil }
            var parts: [String] = decoded.hasPrefix("/") ? [] : VaultScanner.relativePath(of: folder, rootPath: root.path)
                .split(separator: "/").map(String.init)
            for segment in decoded.split(separator: "/") {
                switch segment {
                case ".": continue
                case "..":
                    guard !parts.isEmpty else { return nil }
                    parts.removeLast()
                default: parts.append(String(segment))
                }
            }
            guard !parts.isEmpty else { return nil }
            let url = root.appending(path: parts.joined(separator: "/")).standardizedFileURL
            guard inVault(url), DocumentKind(url: url) != .markdown, fileExists(url) else { return nil }
            return url
        }
    }

    // MARK: - 파일로 쓰기

    /// 내보낸 결과를 `directory`에 `<문서이름>.md`와 (asset이 있으면) `<문서이름>_files/`로 쓴다.
    /// 반환값은 만든 md 파일.
    @discardableResult
    static func write(_ result: Result, documentName: String, to directory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let md = directory.appending(path: documentName + ".md")
        try Data(result.text.utf8).write(to: md, options: .atomic)
        if !result.assets.isEmpty {
            let files = directory.appending(path: documentName + "_files", directoryHint: .isDirectory)
            try fm.createDirectory(at: files, withIntermediateDirectories: true)
            for asset in result.assets {
                let destination = files.appending(path: asset.name)
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: asset.source, to: destination)
            }
        }
        return md
    }

    // MARK: - 도우미

    /// `[[...]]`: 첫 `]]`까지, 안에 `[`·줄바꿈이 없어야 한다 (leaf.js·core와 같다). 1: `!`, 2: 안쪽
    private static let wikilinkRegex = try! NSRegularExpression(pattern: #"(!?)\[\[([^\[\n]+?)\]\]"#)

    /// `![alt](dest "title")`의 dest 구간(`<...>` 포함)과 값. core `markdown_image_dests`와 같은 규칙:
    /// `![[`·`\![`는 제외, alt의 괄호 짝을 맞추고, dest 뒤 같은 줄에 `)`가 있어야 한다.
    static func markdownImageDestinations(in ns: NSString) -> [(NSRange, String)] {
        let bang: unichar = 33, open: unichar = 91, close: unichar = 93, lparen: unichar = 40, rparen: unichar = 41
        let backslash: unichar = 92, lt: unichar = 60, gt: unichar = 62, space: unichar = 32, tab: unichar = 9, newline: unichar = 10
        var out: [(NSRange, String)] = []
        let length = ns.length
        func c(_ i: Int) -> unichar { ns.character(at: i) }
        var lineStart = 0
        while lineStart < length {
            var e = lineStart
            while e < length, c(e) != newline { e += 1 }
            var i = lineStart
            while i + 1 < e {
                guard c(i) == bang, c(i + 1) == open, !(i + 2 < e && c(i + 2) == open), i == lineStart || c(i - 1) != backslash else {
                    i += 1
                    continue
                }
                // 짝이 맞는 `]`
                var j = i + 2
                var depth = 1
                scan: while j < e {
                    switch c(j) {
                    case backslash: j += 1
                    case open: depth += 1
                    case close:
                        depth -= 1
                        if depth == 0 { break scan }
                    default: break
                    }
                    j += 1
                }
                guard j + 1 < e, c(j + 1) == lparen else {
                    i += 2
                    continue
                }
                var k = j + 2
                while k < e, c(k) == space || c(k) == tab { k += 1 }
                let start = k
                let end: Int
                let dest: NSRange
                if k < e, c(k) == lt {
                    var g = k + 1
                    while g < e, c(g) != gt { g += 1 }
                    guard g < e else {
                        i = k
                        continue
                    }
                    end = g + 1
                    dest = NSRange(location: k + 1, length: g - k - 1)
                } else {
                    var paren = 0
                    var p = k
                    walk: while p < e {
                        switch c(p) {
                        case space, tab: break walk
                        case lparen: paren += 1
                        case rparen:
                            if paren == 0 { break walk }
                            paren -= 1
                        default: break
                        }
                        p += 1
                    }
                    end = p
                    dest = NSRange(location: k, length: p - k)
                }
                let hasClose = (end..<e).contains { c($0) == rparen }
                if dest.length > 0, hasClose {
                    out.append((NSRange(location: start, length: end - start), ns.substring(with: dest)))
                }
                i = max(end, i + 2)
            }
            lineStart = e + 1
        }
        return out
    }

    private static let imgTagRegex = try! NSRegularExpression(pattern: #"<img(?=[\s/])[^>\n]*>"#, options: [.caseInsensitive])
    private static let srcRegex = try! NSRegularExpression(
        pattern: #"(?<=\s)src\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'][^\s]*))"#, options: [.caseInsensitive])

    /// `<img ... src="값">`의 값 구간(따옴표 안쪽)과 값. 태그마다 첫 `src` 하나만. (core `html_img_srcs`)
    static func htmlImageSources(in text: String) -> [(NSRange, String)] {
        let ns = text as NSString
        var out: [(NSRange, String)] = []
        for tag in imgTagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let src = srcRegex.firstMatch(in: text, range: tag.range) else { continue }
            for group in 1...3 {
                let range = src.range(at: group)
                if range.location != NSNotFound, range.length > 0 {
                    out.append((range, ns.substring(with: range)))
                    break
                }
            }
        }
        return out
    }

    /// 같은 원본은 같은 이름을 쓰고, 다른 원본끼리 이름이 겹치면 `이름-2.확장자`로 바꾼다.
    private struct AssetTable {
        private(set) var list: [Asset] = []

        mutating func name(for file: URL) -> String {
            if let existing = list.first(where: { $0.source == file }) { return existing.name }
            let taken = Set(list.map { key($0.name) })
            let original = file.lastPathComponent
            var name = original
            var n = 2
            // 확장자가 없거나 `.`으로 시작하는 이름은 끝에 번호를 붙인다.
            let base: String, ext: String
            if let dot = original.lastIndex(of: "."), dot != original.startIndex {
                (base, ext) = (String(original[..<dot]), String(original[dot...]))
            } else {
                (base, ext) = (original, "")
            }
            while taken.contains(key(name)) {
                name = "\(base)-\(n)\(ext)"
                n += 1
            }
            list.append(Asset(source: file, name: name))
            return name
        }

        /// 대소문자 무시 파일시스템에서도 겹치지 않게 NFC+소문자로 비교한다.
        private func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }
    }

    /// 문서 맨 앞 `---` 줄부터 다음 `---` 줄까지 (BOM 허용, 닫는 줄이 없으면 frontmatter가 아니다). core `frontmatter_end`와 같다.
    static func frontmatterRange(in text: String) -> NSRange? {
        let ns = text as NSString
        guard ns.length > 0 else { return nil }
        let first = ns.lineRange(for: NSRange(location: 0, length: 0))
        var opening = ns.substring(with: first)
        if opening.hasPrefix("\u{FEFF}") { opening.removeFirst() }
        guard opening.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n")) == "---" else { return nil }
        var location = NSMaxRange(first)
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            var trimmed = Substring(ns.substring(with: line))
            while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
            if trimmed == "---" { return NSRange(location: 0, length: NSMaxRange(line)) }
            location = NSMaxRange(line)
        }
        return nil
    }

    /// `80` → 너비, `80x60` → 너비·높이
    private static func imageSize(_ label: String) -> (width: String, height: String?)? {
        if label.range(of: #"^\d+$"#, options: .regularExpression) != nil { return (label, nil) }
        if label.range(of: #"^\d+x\d+$"#, options: .regularExpression) != nil {
            let parts = label.split(separator: "x").map(String.init)
            return (parts[0], parts[1])
        }
        return nil
    }

    /// 라벨 없는 링크에 보일 이름: 찾은 파일 이름, markdown이면 확장자를 뗀다 (`report.html`은 그대로).
    private static func displayName(_ fileName: String) -> String {
        DocumentKind(url: URL(filePath: "/" + fileName)) == .markdown ? (fileName as NSString).deletingPathExtension : fileName
    }

    /// `from` 폴더에서 `to` 파일로 가는 상대경로 (`sub/b.md`, `../other/c.md`)
    static func relativePath(from folder: URL, to file: URL) -> String {
        let base = folder.standardizedFileURL.pathComponents
        let target = file.standardizedFileURL.pathComponents
        var common = 0
        while common < base.count, common < target.count - 1, base[common] == target[common] { common += 1 }
        let ups = Array(repeating: "..", count: base.count - common)
        return (ups + target[common...]).joined(separator: "/")
    }

    private static func splitOnce(_ text: String, _ separator: Character) -> (String, String?) {
        guard let i = text.firstIndex(of: separator) else { return (text, nil) }
        return (String(text[..<i]), String(text[text.index(after: i)...]))
    }

    /// 링크 텍스트·alt의 `\` `[` `]` 앞에 `\`를 붙인다.
    private static func escapeLabel(_ text: String) -> String {
        var out = ""
        for ch in text {
            if ch == "\\" || ch == "[" || ch == "]" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// markdown `<...>` 안 경로: `%` `#` `?` `<` `>`만 퍼센트 인코딩 (공백·한글은 그대로)
    static func markdownPath(_ path: String) -> String { encode(path, "%#?<>") }

    /// HTML `src="..."` 안 경로: 위에 더해 공백 `"` `'` `&`도 인코딩
    static func htmlPath(_ path: String) -> String { encode(path, "%#?<> \"'&") }

    private static func encode(_ text: String, _ characters: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if characters.unicodeScalars.contains(scalar) {
                out.append(contentsOf: String(format: "%%%02X", scalar.value).unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// core `percent_decode`: 올바른 `%XX`만 바이트로 바꾸고 나머지는 그대로 둔다 (깨진 UTF-8은 대체 문자).
    static func percentDecode(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: b - 48
            case 65...70: b - 55
            case 97...102: b - 87
            default: nil
            }
        }
        var i = 0
        while i < bytes.count {
            if bytes[i] == 37, i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                out.append(h << 4 | l)
                i += 3
                continue
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - JS와 같은 공백·문자 판정

    /// JS `String.prototype.trim`, 정규식 `\s`가 공백으로 보는 문자
    private static func isJSWhitespace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }

    /// JS `toLowerCase`: 기본 소문자 변환에 더해 단어 끝의 `Σ`는 `ς`(Final_Sigma 규칙)로 바꾼다.
    private static func jsLowercased(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains("\u{03A3}") else { return text.lowercased() }
        func cased(before index: Int) -> Bool {
            var i = index - 1
            while i >= 0, scalars[i].properties.isCaseIgnorable { i -= 1 }
            return i >= 0 && scalars[i].properties.isCased
        }
        func cased(after index: Int) -> Bool {
            var i = index + 1
            while i < scalars.count, scalars[i].properties.isCaseIgnorable { i += 1 }
            return i < scalars.count && scalars[i].properties.isCased
        }
        var out = ""
        for (index, scalar) in scalars.enumerated() {
            if scalar == "\u{03A3}" {
                out += cased(before: index) && !cased(after: index) ? "\u{03C2}" : "\u{03C3}"
            } else {
                out += String(scalar).lowercased()
            }
        }
        return out
    }

    private static func jsTrim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let start = scalars.firstIndex(where: { !isJSWhitespace($0) }),
              let end = scalars.lastIndex(where: { !isJSWhitespace($0) }) else { return "" }
        return String(scalars[start...end])
    }

    private static func isLetterOrNumber(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }
}
