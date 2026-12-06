import Foundation

/// 볼트 목록의 한 줄
struct VaultEntry: Identifiable, Hashable, Sendable {
    enum Origin: Sendable {
        /// 앱이 Documents/Vaults 아래에 복제한 볼트 (이름 바꾸기·지우기 가능)
        case cloned
        /// 폴더 열기로 연 볼트 (목록에서 제거만, 파일은 지우지 않음)
        case opened
    }

    let url: URL
    let origin: Origin
    /// origin 원격 주소 (없으면 로컬 폴더)
    let remoteURL: String?
    /// `.git/config` 의 `leaf.connection`
    let connectionID: String?

    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var remoteLabel: String { VaultLibrary.remoteLabel(remoteURL) }
}

/// 지우기 전에 알릴 남은 작업
struct VaultPendingWork: Sendable, Equatable {
    /// 커밋하지 않은 파일 수
    var changes = 0
    /// push 하지 않은 커밋 수
    var unpushed = 0

    var isEmpty: Bool { changes == 0 && unpushed == 0 }

    /// 경고 문구. 남은 작업이 없으면 nil.
    var warning: String? {
        var parts: [String] = []
        if changes > 0 { parts.append("커밋하지 않은 변경 \(changes)개") }
        if unpushed > 0 { parts.append("push하지 않은 커밋 \(unpushed)개") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ") + "가 함께 사라집니다."
    }
}

/// 볼트 목록: Documents/Vaults 아래 복제한 볼트 + 폴더 열기로 연 볼트(보안 범위 북마크로 기억).
/// 함수는 파일 시스템·git 을 직접 읽으므로(블로킹) 목록 만들기는 메인 스레드 밖에서 부른다.
enum VaultLibrary {
    static let rememberedKey = "rememberedVaults"

    /// 복제한 볼트를 두는 폴더 (Documents/Vaults)
    static func vaultsDirectory(create: Bool = false) -> URL? {
        guard let docs = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ) else { return nil }
        let dir = docs.appending(path: "Vaults", directoryHint: .isDirectory)
        if create { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    /// 경로 비교용 표준 형태 (/private/var ↔ /var 차이 제거). Workspace.rootURL 도 같은 형태다.
    static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        canonical(a).path == canonical(b).path
    }

    /// Documents/Vaults 바로 아래 폴더인가
    static func isCloned(_ url: URL, vaultsDirectory: URL?) -> Bool {
        guard let vaultsDirectory else { return false }
        return samePath(url.deletingLastPathComponent(), vaultsDirectory)
    }

    /// Documents/Vaults 아래 볼트 폴더 (숨김 폴더 제외, 이름순)
    static func clonedFolders(in directory: URL?) -> [URL] {
        guard let directory,
              let items = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
              ) else { return [] }
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 목록 한 줄씩 만든다 (각 폴더의 git 원격·연결을 읽는다). 같은 폴더는 한 번만.
    static func entries(cloned: [URL], opened: [URL]) -> [VaultEntry] {
        var seen = Set<String>()
        var result: [VaultEntry] = []
        for (url, origin) in cloned.map({ ($0, VaultEntry.Origin.cloned) }) + opened.map({ ($0, .opened) }) {
            let key = canonical(url).path
            guard seen.insert(key).inserted else { continue }
            let scoped = origin == .opened && url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            result.append(VaultEntry(
                url: url,
                origin: origin,
                remoteURL: LeafGit.remoteURL(at: url),
                connectionID: LeafGit.repoConnection(at: url)
            ))
        }
        return result
    }

    /// "gitlab.example.com/group/llm-wiki". 원격이 없으면 "로컬 폴더".
    static func remoteLabel(_ remote: String?) -> String {
        guard let remote, !remote.isEmpty else { return "로컬 폴더" }
        let info = GitRemote.provider(for: remote)
        if !info.host.isEmpty, let owner = info.owner, let repo = info.repo {
            return "\(info.host)/\(owner)/\(repo)"
        }
        var text = remote
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        if let at = text.lastIndex(of: "@"), !text[..<at].contains("/") { text = String(text[text.index(after: at)...]) }
        if text.hasSuffix(".git") { text = String(text.dropLast(4)) }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// 원격 주소에서 볼트 폴더 이름: 저장소 이름 (`.git` 제외)
    static func defaultName(forRemote remote: String) -> String {
        let trimmed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = URL(string: trimmed)?.deletingPathExtension().lastPathComponent ?? ""
        if name.isEmpty || name == "/" { name = "vault" }
        return name
    }

    /// 겹치지 않는 다음 이름: base → base-2 → base-3 … (대소문자 무시, iOS 파일 시스템과 같게)
    static func nextAvailableName(_ base: String, existing: [String]) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var suffix = 2
        while taken.contains("\(base)-\(suffix)".lowercased()) { suffix += 1 }
        return "\(base)-\(suffix)"
    }

    /// 볼트 폴더 이름으로 쓸 수 없으면 이유를 돌려준다.
    static func nameProblem(_ name: String, existing: [String]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "이름을 입력하세요." }
        if trimmed.hasPrefix(".") { return "이름은 점(.)으로 시작할 수 없습니다." }
        if trimmed.contains(where: { "/\\:".contains($0) }) { return "이름에 / \\ : 는 쓸 수 없습니다." }
        if existing.contains(where: { $0.lowercased() == trimmed.lowercased() }) { return "같은 이름의 볼트가 이미 있습니다." }
        return nil
    }

    /// 지우기 전에 알릴 커밋 안 한 변경·push 안 한 커밋 수. git 저장소가 아니면 0.
    static func pendingWork(at url: URL) -> VaultPendingWork {
        guard LeafGit.isRepository(at: url), let status = try? LeafGit.status(at: url) else { return VaultPendingWork() }
        var work = VaultPendingWork(changes: status.changes.count)
        // 원격 추적 브랜치가 없으면(원격 없음, 첫 push 전) 모든 커밋이 이 폴더에만 있다.
        work.unpushed = (try? LeafGit.unpushedCount(at: url)) ?? 0
        return work
    }

    // MARK: - 폴더 열기로 연 볼트 기억 (보안 범위 북마크)

    /// 기억한 폴더들. 풀 수 없는(지워진) 항목은 빼고 저장한다.
    static func rememberedFolders(defaults: UserDefaults = .standard) -> [URL] {
        let stored = defaults.array(forKey: rememberedKey) as? [Data] ?? []
        var kept: [Data] = []
        var urls: [URL] = []
        for data in stored {
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else {
                continue
            }
            kept.append(data)
            urls.append(url)
        }
        if kept.count != stored.count { defaults.set(kept, forKey: rememberedKey) }
        return urls
    }

    static func remember(_ url: URL, defaults: UserDefaults = .standard) {
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        var stored = defaults.array(forKey: rememberedKey) as? [Data] ?? []
        stored.removeAll { other in
            var isStale = false
            guard let u = try? URL(resolvingBookmarkData: other, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else { return true }
            return samePath(u, url)
        }
        stored.append(data)
        defaults.set(stored, forKey: rememberedKey)
    }

    static func forget(_ url: URL, defaults: UserDefaults = .standard) {
        var stored = defaults.array(forKey: rememberedKey) as? [Data] ?? []
        stored.removeAll { other in
            var isStale = false
            guard let u = try? URL(resolvingBookmarkData: other, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else { return true }
            return samePath(u, url)
        }
        defaults.set(stored, forKey: rememberedKey)
    }
}
