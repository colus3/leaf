import Foundation

/// 볼트 폴더를 재귀적으로 훑어 트리와 링크 인덱스를 만든다. 메인 스레드 밖에서 실행된다.
struct VaultSnapshot: Sendable {
    var tree: [FileNode] = []
    var files: [FileNode] = []
    /// `files`와 같은 순서의 볼트 상대경로 (렌더러 window.LEAF.pages, 홈·변경 기록 찾기용)
    var pagePaths: [String] = []
    /// 위키링크 해석용: 소문자 키 → 파일 URL
    var linkIndex: [String: URL] = [:]
    /// 본문 검색용: markdown·텍스트 파일의 내용
    var texts: [URL: String] = [:]
    /// 대상 문서 → 그 문서를 링크한 문서들
    var backlinks: [URL: [Backlink]] = [:]
    /// frontmatter aliases 원문 (렌더러 window.LEAF.aliases용, 중복 제거·정렬)
    var aliasNames: [String] = []
    /// markdown 문서 제목 (사이드바 트리의 "문서 제목" 표시용). 제목이 없는 문서는 들어 있지 않다.
    var titles: [URL: String] = [:]
}

/// 다른 문서가 이 문서를 가리키는 링크 하나
struct Backlink: Identifiable, Hashable, Sendable {
    let source: URL
    /// 링크가 들어 있는 줄
    let context: String
    var id: String { source.path + "\u{0}" + context }
}

/// 본문 검색 결과 (파일 하나당 하나)
struct SearchHit: Identifiable, Hashable, Sendable {
    let url: URL
    /// 첫 일치 주변 줄
    let snippet: String
    let matchCount: Int
    var id: URL { url }
}

enum VaultScanner {
    /// 트리에서 제외할 폴더 (숨김 파일·Office 잠금 파일 등은 `JunkFiles`가 제외함)
    private static let ignoredDirectories: Set<String> = ["node_modules"]

    static func scan(root: URL) -> VaultSnapshot {
        var snapshot = VaultSnapshot()
        let root = root.standardizedFileURL
        snapshot.tree = children(of: root, files: &snapshot.files)

        let rootPath = root.standardizedFileURL.path
        snapshot.pagePaths = snapshot.files.map { relativePath(of: $0.url, rootPath: rootPath) }
        loadTexts(into: &snapshot)
        snapshot.linkIndex = linkIndex(files: snapshot.files.map(\.url), texts: snapshot.texts, rootPath: rootPath)
        snapshot.aliasNames = Set(snapshot.texts.filter { DocumentKind(url: $0.key) == .markdown }.values.flatMap { aliases(in: $0) }).sorted()
        loadTitles(into: &snapshot)
        snapshot.backlinks = buildBacklinks(snapshot, rootPath: rootPath)
        return snapshot
    }

    // MARK: - 본문 · 링크 인덱스

    private static let maxIndexedBytes = 1_000_000

    private static func loadTexts(into snapshot: inout VaultSnapshot) {
        for file in snapshot.files {
            switch file.kind {
            case .markdown, .text:
                guard let data = try? Data(contentsOf: file.url), data.count <= maxIndexedBytes,
                      let text = String(data: data, encoding: .utf8) else { continue }
                snapshot.texts[file.url] = text
            default:
                continue
            }
        }
    }

    // MARK: - 문서 제목

    /// 제목을 찾을 때 보는 문서 앞부분 길이. 제목은 보통 맨 앞에 있으므로 이 안에서 못 찾으면 없는 것으로 본다.
    static let titleScanLimit = 8 * 1024

    /// 스캔할 때 한 번만 계산한다. 본문 인덱스(texts)에 이미 읽은 내용을 쓰고,
    /// 너무 커서 인덱스에 없는 문서만 앞부분을 따로 읽는다.
    private static func loadTitles(into snapshot: inout VaultSnapshot) {
        for file in snapshot.files where file.kind == .markdown {
            let text: String
            if let indexed = snapshot.texts[file.url] {
                text = String(indexed.prefix(titleScanLimit))
            } else if let handle = try? FileHandle(forReadingFrom: file.url) {
                defer { try? handle.close() }
                guard let data = try? handle.read(upToCount: titleScanLimit) else { continue }
                // 잘린 끝의 UTF-8 조각은 대체 문자가 되지만 제목 줄에는 영향이 없다.
                text = String(decoding: data, as: UTF8.self)
            } else {
                continue
            }
            if let title = title(in: text) { snapshot.titles[file.url] = title }
        }
    }

    /// 문서 제목: frontmatter `title:` → 첫 `# h1`(코드 블록 안의 `#` 무시) → nil (호출 쪽이 파일명을 쓴다).
    /// 규칙은 core `core/src/title.rs`의 `extract_title`과 같다.
    static func title(in raw: String) -> String? {
        var text = raw
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // Swift는 "\r\n"을 한 Character로 보므로 먼저 "\n"으로 바꾼 뒤 줄로 나눈다.
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)

        var bodyStart = 0
        if lines.first == "---", lines.count > 1 {
            if let close = lines.indices.dropFirst().first(where: { lines[$0].trimmingTrailingWhitespace == "---" }) {
                for line in lines[1..<close] where line.hasPrefix("title:") {
                    // core와 같이 앞뒤 따옴표를 모두 벗긴다.
                    let quotes = CharacterSet(charactersIn: "\"'")
                    let value = line.dropFirst("title:".count).trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: quotes).trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { return value }
                }
                bodyStart = close + 1
            }
        }

        var fence: Character?
        for line in lines.dropFirst(bodyStart) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let marker = fence {
                if trimmed.hasPrefix(String(repeating: marker, count: 3)) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = trimmed.first
                continue
            }
            // 들여쓰기 4칸 이상은 코드 블록이므로 h1이 아니다.
            guard line.count - trimmed.count < 4 else { continue }
            guard trimmed.hasPrefix("# ") || trimmed.hasPrefix("#\t") else { continue }
            var heading = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            while heading.hasSuffix("#") { heading.removeLast() }
            heading = heading.trimmingCharacters(in: .whitespaces)
            if !heading.isEmpty { return heading }
        }
        return nil
    }

    // MARK: - frontmatter aliases

    /// 문서 맨 앞 `---` 블록에서 `aliases`/`alias` 값을 읽는다. 형태: `[a, b]`, `a, b`, `a`, 또는 다음 줄들의 `- a`.
    static func aliases(in text: String) -> [String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [] }
        var result: [String] = []
        var collecting = false
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." { break }
            if collecting {
                if trimmed.hasPrefix("- ") || trimmed == "-" {
                    result.append(unquote(String(trimmed.dropFirst(1))))
                    continue
                }
                if trimmed.isEmpty { continue }
                collecting = false
            }
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "aliases" || key == "alias" else { continue }
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.isEmpty { collecting = true; continue }
            if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
            result += value.split(separator: ",").map { unquote(String($0)) }
        }
        return result.filter { !$0.isEmpty }
    }

    private static func unquote(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, let f = s.first, let l = s.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// 위키링크 해석 인덱스 (소문자 키 → 파일 URL). 스캔과 문서 이동(VaultMover, 이동 뒤 상태 계산)이 함께 쓴다.
    /// 짧은 경로가 우선하도록 정렬 후 인덱싱한다 (같은 이름이면 루트에 가까운 파일이 이김).
    /// 깊이가 같으면 소문자 경로 사전순으로 고정한다 (core와 동일, 정렬 안정성에 기대지 않음).
    /// 파일 경로·이름 키가 먼저고, 별칭은 비어 있는 키에만 들어간다 (별칭끼리는 얕은 경로 → 경로 사전순).
    static func linkIndex(files: [URL], texts: [URL: String], rootPath: String) -> [String: URL] {
        func shallowFirst(_ a: URL, _ b: URL) -> Bool {
            let (l, r) = (a.pathComponents.count, b.pathComponents.count)
            if l != r { return l < r }
            return a.path.lowercased() < b.path.lowercased()
        }
        var index: [String: URL] = [:]
        for url in files.sorted(by: shallowFirst) {
            for key in linkKeys(for: url, rootPath: rootPath) where index[key] == nil {
                index[key] = url
            }
        }
        let docs = texts.keys.filter { DocumentKind(url: $0) == .markdown }.sorted(by: shallowFirst)
        for url in docs {
            for alias in aliases(in: texts[url] ?? "") {
                let key = alias.precomposedStringWithCanonicalMapping.lowercased()
                if index[key] == nil { index[key] = url }
            }
        }
        return index
    }

    /// 위키링크 해석 규칙(Workspace.resolveWikilink, core와 동일): 소문자 + 공백 제거 후 `이름` 또는 `이름.md`
    static func resolveWikilink(_ target: String, in linkIndex: [String: URL]) -> URL? {
        var key = target.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
        while key.hasPrefix("./") { key.removeFirst(2) }
        key = String(key.drop(while: { $0 == "/" }))
        guard !key.isEmpty else { return nil }
        return linkIndex[key] ?? linkIndex[key + ".md"]
    }

    // [[대상]], [[대상#헤딩]], [[대상|별칭]], ![[임베드]]
    static let wikilinkRegex = try! NSRegularExpression(pattern: #"\[\[([^\[\]|#]+)(?:#[^\[\]|]*)?(?:\|[^\[\]]*)?\]\]"#)
    // [텍스트](상대/경로.md#헤딩), [텍스트](<공백 있는 경로.md>)
    static let markdownLinkRegex = try! NSRegularExpression(pattern: #"\[[^\]]*\]\((<[^<>\n]+>|[^)\s]+)(?:\s+"[^"]*")?\)"#)

    private static func buildBacklinks(_ snapshot: VaultSnapshot, rootPath: String) -> [URL: [Backlink]] {
        var result: [URL: [Backlink]] = [:]
        let known = Set(snapshot.files.map { $0.url.standardizedFileURL })
        for (source, text) in snapshot.texts where DocumentKind(url: source) == .markdown {
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            let codeRanges = codeRanges(in: text)
            func inCode(_ range: NSRange) -> Bool { codeRanges.contains { NSIntersectionRange($0, range).length > 0 } }
            var seen = Set<URL>()

            func record(_ target: URL?, at range: NSRange) {
                guard let target, target != source, !seen.contains(target) else { return }
                seen.insert(target)
                let line = ns.substring(with: ns.lineRange(for: range)).trimmingCharacters(in: .whitespacesAndNewlines)
                result[target, default: []].append(Backlink(source: source, context: String(line.prefix(160))))
            }

            for match in wikilinkRegex.matches(in: text, range: full) where !inCode(match.range) {
                let target = ns.substring(with: match.range(at: 1))
                record(resolveWikilink(target, in: snapshot.linkIndex), at: match.range)
            }
            for match in markdownLinkRegex.matches(in: text, range: full) where !inCode(match.range) {
                var href = ns.substring(with: match.range(at: 1))
                if href.hasPrefix("<"), href.hasSuffix(">") { href = String(href.dropFirst().dropLast()) }
                if href.hasPrefix("#") || href.contains("://") || href.hasPrefix("mailto:") { continue }
                if let hash = href.firstIndex(of: "#") { href = String(href[..<hash]) }
                guard let decoded = href.removingPercentEncoding, !decoded.isEmpty else { continue }
                let base = decoded.hasPrefix("/") ? URL(filePath: rootPath, directoryHint: .isDirectory) : source.deletingLastPathComponent()
                var url = base.appending(path: decoded).standardizedFileURL
                if !known.contains(url) { url = base.appending(path: decoded + ".md").standardizedFileURL }
                record(known.contains(url) ? url : nil, at: match.range)
            }
        }
        for key in result.keys {
            result[key]?.sort { $0.source.path.localizedStandardCompare($1.source.path) == .orderedAscending }
        }
        return result
    }

    /// 코드 펜스(``` / ~~~)와 인라인 코드(`...`) 범위. 이 안의 링크는 백링크로 치지 않는다.
    static func codeRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        var fence: (marker: Character, start: Int)?
        var location = 0
        while location < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: location, length: 0))
            let line = ns.substring(with: lineRange).trimmingCharacters(in: .whitespaces)
            if let marker = line.first, marker == "`" || marker == "~", line.hasPrefix(String(repeating: marker, count: 3)) {
                if let open = fence, open.marker == marker {
                    ranges.append(NSRange(location: open.start, length: NSMaxRange(lineRange) - open.start))
                    fence = nil
                } else if fence == nil {
                    fence = (marker, lineRange.location)
                }
            } else if fence == nil {
                for match in inlineCodeRegex.matches(in: ns.substring(with: lineRange), range: NSRange(location: 0, length: lineRange.length)) {
                    ranges.append(NSRange(location: lineRange.location + match.range.location, length: match.range.length))
                }
            }
            location = NSMaxRange(lineRange)
        }
        if let open = fence { ranges.append(NSRange(location: open.start, length: ns.length - open.start)) }
        return ranges
    }

    private static let inlineCodeRegex = try! NSRegularExpression(pattern: "(`+)[^`\\n]+?\\1")

    // MARK: - 본문 검색

    static func search(_ query: String, texts: [URL: String], limit: Int = 100) -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var hits: [SearchHit] = []
        for (url, text) in texts {
            guard let first = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let ns = text as NSString
            let location = NSRange(first, in: text)
            let line = ns.substring(with: ns.lineRange(for: location)).trimmingCharacters(in: .whitespacesAndNewlines)
            var count = 0
            var searchRange = text.startIndex..<text.endIndex
            while let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
                count += 1
                searchRange = found.upperBound..<text.endIndex
                if count >= 999 { break }
            }
            hits.append(SearchHit(url: url, snippet: String(line.prefix(160)), matchCount: count))
        }
        hits.sort { ($0.matchCount, $1.url.path) > ($1.matchCount, $0.url.path) }
        return Array(hits.prefix(limit))
    }

    /// 파일 하나에 대한 위키링크 키들: 상대경로의 모든 접미사(a/b/c.md → a/b/c.md, b/c.md, c.md),
    /// markdown은 각각 확장자를 뗀 형태도 포함한다. (core/README.md "링크 해석 규칙")
    static func linkKeys(for url: URL, rootPath: String) -> [String] {
        let parts = relativePath(of: url, rootPath: rootPath).precomposedStringWithCanonicalMapping.lowercased().split(separator: "/").map(String.init)
        let isMarkdown = DocumentKind(url: url) == .markdown
        var keys: [String] = []
        for start in parts.indices {
            let suffix = parts[start...].joined(separator: "/")
            keys.append(suffix)
            if isMarkdown { keys.append((suffix as NSString).deletingPathExtension) }
        }
        return keys
    }

    static func relativePath(of url: URL, rootPath: String) -> String {
        // 스캔한 URL은 이미 standardized라서 대부분 바로 잘라 쓸 수 있다.
        // standardizedFileURL은 호출마다 수십 µs가 들어 사이드바 행마다 부르면 문서 전환이 수 초씩 멈췄다.
        let raw = url.path
        let path = raw.hasPrefix(rootPath) && isStandardized(raw) ? raw : url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// `.`/`..` 경로 성분이 없으면 standardizedFileURL을 거치지 않아도 같은 경로다.
    private static func isStandardized(_ path: String) -> Bool {
        !path.contains("/./") && !path.contains("/../") && !path.hasSuffix("/.") && !path.hasSuffix("/..")
    }

    private static func children(of directory: URL, files: inout [FileNode]) -> [FileNode] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var nodes: [FileNode] = []
        for url in urls.map(\.standardizedFileURL) {
            // skipsHiddenFiles는 `.`으로 시작하는 이름을 이미 빼지만, Office 잠금 파일(`~$`)·Thumbs.db 등은 여기서 뺀다.
            guard !JunkFiles.isHiddenInVault(name: url.lastPathComponent) else { continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                guard !ignoredDirectories.contains(url.lastPathComponent) else { continue }
                let sub = children(of: url, files: &files)
                nodes.append(FileNode(url: url, name: url.lastPathComponent, isDirectory: true, children: sub))
            } else {
                let node = FileNode(url: url, name: url.lastPathComponent, isDirectory: false, children: nil)
                nodes.append(node)
                files.append(node)
            }
        }
        return nodes.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

private extension Substring {
    var trimmingTrailingWhitespace: Substring {
        var s = self
        while let last = s.last, last.isWhitespace { s = s.dropLast() }
        return s
    }
}
