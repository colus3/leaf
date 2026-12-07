import Foundation

/// 볼트 안에서 파일·폴더 하나를 다른 폴더로 옮기고, 그 때문에 깨지는 링크를 고친다.
/// 규칙은 core의 이동 규칙(`core/README.md`)과 같다. iOS는 core를 쓰지 않으므로 Swift로 같은 규칙을 구현한다.
///
/// - 이름은 그대로 두고 대상 폴더(또는 볼트 루트)로 옮긴다. 커밋은 하지 않는다 (이후 동기화 흐름에서 커밋).
/// - 거절: 대상 폴더에 같은 이름이 있음, 폴더를 자기 자신·하위로, 볼트 밖, `.git`.
/// - 링크: 이동 전과 이동 후의 위키링크 해석(VaultScanner)을 비교해 더는 같은 문서로 해석되지 않는 링크만 고친다.
///   markdown 상대 링크는 문서 위치 기준으로 다시 계산한다. 코드 블록·인라인 코드·외부 URL은 건드리지 않는다.
enum VaultMover {
    struct MoveError: Error, Equatable, LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    /// 링크를 고칠 문서 하나 (이동 뒤 경로 기준)
    struct DocumentEdit: Equatable, Sendable {
        /// 이동 뒤 볼트 상대경로
        let path: String
        let newText: String
        let linkCount: Int
    }

    /// 이동 계획. 미리 보기(`plan`)와 실제 이동(`move`)이 같은 계산을 쓴다.
    struct Plan: Equatable, Sendable {
        /// 볼트 상대경로
        let source: String
        let destination: String
        let isDirectory: Bool
        let edits: [DocumentEdit]

        var documentCount: Int { edits.count }
        var linkCount: Int { edits.reduce(0) { $0 + $1.linkCount } }
    }

    // MARK: - 계획

    /// - source: 옮길 파일·폴더의 볼트 상대경로
    /// - folder: 대상 폴더의 볼트 상대경로 (""이면 볼트 루트)
    static func plan(root: URL, source: String, toFolder folder: String) throws -> Plan {
        let root = root.standardizedFileURL
        let rootPath = root.path
        let fm = FileManager.default

        let src = try resolveInside(root, source)
        guard src.path != rootPath else { throw MoveError("볼트 자체는 옮길 수 없습니다.") }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else { throw MoveError("옮길 항목이 없습니다: \(source)") }
        let srcIsDir = isDir.boolValue

        let dest = try resolveInside(root, folder)
        var destIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dest.path, isDirectory: &destIsDir), destIsDir.boolValue else {
            throw MoveError("대상 폴더가 없습니다: \(folder.isEmpty ? "/" : folder)")
        }
        if srcIsDir, dest.path == src.path || dest.path.hasPrefix(src.path + "/") {
            throw MoveError("폴더를 자기 자신이나 그 하위 폴더로 옮길 수 없습니다.")
        }
        let target = dest.appending(path: src.lastPathComponent, directoryHint: srcIsDir ? .isDirectory : .notDirectory).standardizedFileURL
        // 같은 폴더로 옮기는 경우도 여기서 걸린다 (자기 자신이 같은 이름). 대소문자 무시 파일시스템이면 대소문자만 다른 이름도 걸린다.
        if fm.fileExists(atPath: target.path) || containsName(dest, src.lastPathComponent) {
            throw MoveError("‘\(folder.isEmpty ? "볼트 루트" : folder)’에 같은 이름(\(src.lastPathComponent))이 이미 있습니다.")
        }

        let edits = linkEdits(root: root, from: src, to: target)
        return Plan(
            source: VaultScanner.relativePath(of: src, rootPath: rootPath),
            destination: VaultScanner.relativePath(of: target, rootPath: rootPath),
            isDirectory: srcIsDir,
            edits: edits
        )
    }

    /// 계획을 다시 계산한 뒤(그사이 바뀐 내용 반영) 옮기고, `updateLinks`면 링크도 고친다.
    @discardableResult
    static func move(root: URL, source: String, toFolder folder: String, updateLinks: Bool) throws -> Plan {
        let plan = try plan(root: root, source: source, toFolder: folder)
        let root = root.standardizedFileURL
        let from = root.appending(path: plan.source)
        let to = root.appending(path: plan.destination)
        do {
            try FileManager.default.moveItem(at: from, to: to)
        } catch {
            throw MoveError("옮기지 못했습니다: \(error.localizedDescription)")
        }
        guard updateLinks else { return plan }
        var failed: [String] = []
        for edit in plan.edits {
            do {
                try Data(edit.newText.utf8).write(to: root.appending(path: edit.path), options: .atomic)
            } catch {
                failed.append(edit.path)
            }
        }
        if !failed.isEmpty {
            throw MoveError("옮겼지만 일부 문서의 링크를 고치지 못했습니다: \(failed.joined(separator: ", "))")
        }
        return plan
    }

    // MARK: - 경로 확인

    /// 볼트 상대경로 → 볼트 안 URL. 볼트 밖이나 `.git`이면 거절한다.
    private static func resolveInside(_ root: URL, _ relative: String) throws -> URL {
        let trimmed = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let url = trimmed.isEmpty ? root : root.appending(path: trimmed).standardizedFileURL
        guard url.path == root.path || url.path.hasPrefix(root.path + "/") else {
            throw MoveError("볼트 밖 경로입니다: \(relative)")
        }
        let parts = VaultScanner.relativePath(of: url, rootPath: root.path).split(separator: "/")
        if parts.contains(where: { $0.lowercased() == ".git" }) {
            throw MoveError("`.git` 폴더는 옮길 수 없습니다.")
        }
        return url
    }

    /// 대상 폴더에 대소문자·정규화만 다른 같은 이름이 있는지 (대소문자를 구분하는 파일시스템 대비)
    private static func containsName(_ folder: URL, _ name: String) -> Bool {
        let key = name.precomposedStringWithCanonicalMapping.lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.contains { $0.precomposedStringWithCanonicalMapping.lowercased() == key }
    }

    // MARK: - 링크 고치기

    /// 이동 전 URL → 이동 뒤 URL
    private struct Mapping {
        let from: String
        let to: String
        func apply(_ url: URL) -> URL {
            let path = url.path
            if path == from { return URL(filePath: to) }
            if path.hasPrefix(from + "/") { return URL(filePath: to + path.dropFirst(from.count)) }
            return url
        }
    }

    private static func linkEdits(root: URL, from src: URL, to target: URL) -> [DocumentEdit] {
        let rootPath = root.path
        let snapshot = VaultScanner.scan(root: root)
        let map = Mapping(from: src.path, to: target.path)

        // 링크를 고칠 문서는 모든 markdown 문서다. 인덱스에 없는 큰 문서는 따로 읽는다.
        var texts = snapshot.texts
        for file in snapshot.files where file.kind == .markdown && texts[file.url] == nil {
            if let data = try? Data(contentsOf: file.url) { texts[file.url] = String(decoding: data, as: UTF8.self) }
        }

        let before = snapshot.linkIndex
        let filesAfter = snapshot.files.map { map.apply($0.url) }
        let textsAfter = Dictionary(uniqueKeysWithValues: snapshot.texts.map { (map.apply($0.key), $0.value) })
        let after = VaultScanner.linkIndex(files: filesAfter, texts: textsAfter, rootPath: rootPath)
        let knownBefore = Set(snapshot.files.map(\.url))

        var edits: [DocumentEdit] = []
        for file in snapshot.files where file.kind == .markdown {
            guard let text = texts[file.url] else { continue }
            let docAfter = map.apply(file.url)
            let (newText, count) = rewrite(
                text, doc: file.url, docAfter: docAfter, rootPath: rootPath, map: map,
                before: before, after: after, knownBefore: knownBefore
            )
            if count > 0 {
                edits.append(DocumentEdit(path: VaultScanner.relativePath(of: docAfter, rootPath: rootPath), newText: newText, linkCount: count))
            }
        }
        return edits.sorted { $0.path < $1.path }
    }

    /// 문서 하나의 링크를 고친 결과와 고친 링크 수
    private static func rewrite(
        _ text: String, doc: URL, docAfter: URL, rootPath: String, map: Mapping,
        before: [String: URL], after: [String: URL], knownBefore: Set<URL>
    ) -> (String, Int) {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let code = VaultScanner.codeRanges(in: text)
        func inCode(_ range: NSRange) -> Bool { code.contains { NSIntersectionRange($0, range).length > 0 } }
        var replacements: [(NSRange, String)] = []

        // [[대상]] · [[대상#헤딩]] · [[대상|별칭]] · ![[임베드]]: 대상 부분만 바꾼다.
        for match in VaultScanner.wikilinkRegex.matches(in: text, range: full) where !inCode(match.range) {
            let range = match.range(at: 1)
            let raw = ns.substring(with: range)
            guard let old = VaultScanner.resolveWikilink(raw, in: before) else { continue }
            let expected = map.apply(old)
            if VaultScanner.resolveWikilink(raw, in: after) == expected { continue }
            guard let replacement = wikilinkTarget(for: expected, original: raw, rootPath: rootPath, index: after),
                  replacement != raw else { continue }
            replacements.append((range, replacement))
        }

        // [텍스트](상대/경로.md#헤딩), ![이미지](경로.png)
        for match in VaultScanner.markdownLinkRegex.matches(in: text, range: full) where !inCode(match.range) {
            let range = match.range(at: 1)
            let href = ns.substring(with: range)
            guard let replacement = markdownHref(
                href, doc: doc, docAfter: docAfter, rootPath: rootPath, map: map, knownBefore: knownBefore
            ), replacement != href else { continue }
            replacements.append((range, replacement))
        }

        guard !replacements.isEmpty else { return (text, 0) }
        let result = NSMutableString(string: text)
        for (range, value) in replacements.sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: value)
        }
        return (result as String, replacements.count)
    }

    /// 위키링크의 새 대상 이름.
    /// - 원래 경로(`/`)가 들어 있었으면 새 볼트 상대 전체 경로
    /// - 이름만 썼으면 새 위치에서 그 파일로 해석되는 가장 짧은 경로 접미사
    /// - 원래 `.md`를 붙였으면 붙이고, 아니면 markdown은 확장자를 뗀다.
    static func wikilinkTarget(for url: URL, original: String, rootPath: String, index: [String: URL]) -> String? {
        let trimmed = original.trimmingCharacters(in: .whitespaces)
        let relative = VaultScanner.relativePath(of: url, rootPath: rootPath)
        let parts = relative.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        let isMarkdown = DocumentKind(url: url) == .markdown
        let keepExtension = !isMarkdown || trimmed.lowercased().hasSuffix("." + url.pathExtension.lowercased())
        // 확장자를 뗀 형태가 다른 파일로 해석되면 확장자를 붙인 형태를 쓴다.
        func form(_ suffix: [String]) -> String? {
            let joined = suffix.joined(separator: "/")
            let short = (joined as NSString).deletingPathExtension
            for candidate in keepExtension ? [joined] : [short, joined]
            where VaultScanner.resolveWikilink(candidate, in: index) == url {
                return candidate
            }
            return nil
        }
        if trimmed.contains("/") {
            return form(parts) ?? parts.joined(separator: "/")
        }
        for start in parts.indices.reversed() {
            if let candidate = form(Array(parts[start...])) { return candidate }
        }
        return parts.joined(separator: "/")
    }

    /// markdown 링크의 href를 고칠 필요가 있으면 새 href, 아니면 nil.
    private static func markdownHref(
        _ href: String, doc: URL, docAfter: URL, rootPath: String, map: Mapping, knownBefore: Set<URL>
    ) -> String? {
        // <경로> 감싸기는 벗겨서 처리하고 다시 감싼다.
        if href.hasPrefix("<"), href.hasSuffix(">"), href.count > 2 {
            let inner = String(href.dropFirst().dropLast())
            return markdownHref(inner, doc: doc, docAfter: docAfter, rootPath: rootPath, map: map, knownBefore: knownBefore)
                .map { "<" + $0 + ">" }
        }
        if href.hasPrefix("#") || href.hasPrefix("//") || href.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil {
            return nil
        }
        // 경로와 #헤딩·?쿼리를 나눈다. 뒤쪽은 그대로 붙인다.
        let cut = href.firstIndex(where: { $0 == "#" || $0 == "?" }) ?? href.endIndex
        let pathPart = String(href[..<cut])
        let tail = String(href[cut...])
        guard !pathPart.isEmpty, let decoded = pathPart.removingPercentEncoding else { return nil }

        let rootURL = URL(filePath: rootPath, directoryHint: .isDirectory)
        let isAbsolute = decoded.hasPrefix("/")
        func resolve(from base: URL) -> (url: URL, addedMarkdown: Bool)? {
            let direct = base.appending(path: decoded).standardizedFileURL
            if knownBefore.contains(direct) { return (direct, false) }
            let withMD = base.appending(path: decoded + ".md").standardizedFileURL
            if knownBefore.contains(withMD) { return (withMD, true) }
            return nil
        }
        let baseBefore = isAbsolute ? rootURL : doc.deletingLastPathComponent()
        guard let (old, addedMarkdown) = resolve(from: baseBefore) else { return nil }
        let expected = map.apply(old)

        // 이동 뒤 같은 href가 그대로 새 위치를 가리키면 고치지 않는다.
        let baseAfter = isAbsolute ? rootURL : docAfter.deletingLastPathComponent()
        let afterDirect = baseAfter.appending(path: decoded + (addedMarkdown ? ".md" : "")).standardizedFileURL
        if afterDirect.path == expected.path { return nil }

        var newPath: String
        if isAbsolute {
            newPath = "/" + VaultScanner.relativePath(of: expected, rootPath: rootPath)
        } else {
            newPath = relativePath(from: docAfter.deletingLastPathComponent(), to: expected, rootPath: rootPath)
            if decoded.hasPrefix("./"), !newPath.hasPrefix("../") { newPath = "./" + newPath }
        }
        if addedMarkdown { newPath = (newPath as NSString).deletingPathExtension }
        return encode(newPath, likeOriginal: pathPart) + tail
    }

    /// 폴더 `from`에서 파일 `to`로 가는 상대경로 (둘 다 볼트 안)
    static func relativePath(from folder: URL, to file: URL, rootPath: String) -> String {
        let base = VaultScanner.relativePath(of: folder, rootPath: rootPath).split(separator: "/").map(String.init)
        let target = VaultScanner.relativePath(of: file, rootPath: rootPath).split(separator: "/").map(String.init)
        // 볼트 루트 자체의 relativePath는 마지막 경로 성분이 되므로 바로잡는다.
        let baseParts = folder.standardizedFileURL.path == rootPath ? [] : base
        var common = 0
        while common < baseParts.count, common < target.count - 1, baseParts[common] == target[common] { common += 1 }
        let ups = Array(repeating: "..", count: baseParts.count - common)
        return (ups + target[common...]).joined(separator: "/")
    }

    /// 원래 href 경로에 `%XX`가 있었으면 영숫자와 `-._~/` 외 모든 바이트를 `%XX`(대문자)로 인코딩한다.
    /// 없었으면 링크 문법을 깨는 공백·`%`·`(`·`)`만 인코딩한다. (core와 동일)
    static func encode(_ path: String, likeOriginal original: String) -> String {
        if original.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil {
            var out = ""
            for byte in path.utf8 {
                let c = Character(Unicode.Scalar(byte))
                if byte < 0x80, c.isLetter || c.isNumber || "-._~/".contains(c) {
                    out.append(c)
                } else {
                    out += String(format: "%%%02X", byte)
                }
            }
            return out
        }
        var out = ""
        for c in path {
            switch c {
            case " ": out += "%20"
            case "%": out += "%25"
            case "(": out += "%28"
            case ")": out += "%29"
            default: out.append(c)
            }
        }
        return out
    }
}
