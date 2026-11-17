import Foundation
import Observation

/// 현재 열린 볼트(문서 폴더)와 탐색 상태.
@MainActor
@Observable
final class Workspace {
    private(set) var rootURL: URL?
    private(set) var tree: [FileNode] = []
    private(set) var files: [FileNode] = []
    private(set) var selection: URL?
    /// 선택된 문서 안에서 스크롤할 위치 (헤딩 id)
    private(set) var fragment: String?
    /// 값이 바뀌면 열린 문서를 다시 렌더링한다.
    private(set) var reloadToken = 0
    var isImporterPresented = false
    var isSyncPresented = false
    var errorMessage: String?
    /// 편집 모드 (markdown/텍스트 파일에만 적용)
    var isEditing = false
    /// 값이 바뀌면 열린 편집기가 즉시 저장한다 (⌘S).
    private(set) var saveRequest = 0

    private(set) var backlinks: [URL: [Backlink]] = [:]
    /// git 동기화 상태와 동작
    let sync = SyncModel()

    private var linkIndex: [String: URL] = [:]
    private(set) var texts: [URL: String] = [:]
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var scopedURL: URL?

    private static let bookmarkKey = "vaultBookmark"
    private static let homeCandidates = ["index.md", "readme.md", "home.md", "wiki/index.md", "wiki/readme.md"]

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    init() {
        sync.onFilesChanged = { [weak self] in self?.rescan() }
        #if DEBUG
        // 개발용: `-LeafOpenVault <경로>` 실행 인자로 폴더를 바로 연다.
        if let path = UserDefaults.standard.string(forKey: "LeafOpenVault") {
            open(folder: URL(filePath: path, directoryHint: .isDirectory))
            return
        }
        #endif
        restoreVault()
    }

    // MARK: - 볼트 열기

    func open(folder url: URL) {
        stopAccessing()
        if url.startAccessingSecurityScopedResource() {
            scopedURL = url
        }
        rootURL = url.resolvingSymlinksInPath()
        selection = nil
        fragment = nil
        backStack.removeAll()
        forwardStack.removeAll()
        saveBookmark(for: url)
        sync.attach(root: rootURL)
        rescan(selectHome: true)
    }

    func rescan(selectHome: Bool = false) {
        guard let root = rootURL else { return }
        sync.refresh()
        Task {
            let snapshot = await Task.detached(priority: .userInitiated) {
                VaultScanner.scan(root: root)
            }.value
            guard root == rootURL else { return }
            tree = snapshot.tree
            files = snapshot.files
            linkIndex = snapshot.linkIndex
            texts = snapshot.texts
            backlinks = snapshot.backlinks
            // pull 등으로 열려 있던 문서가 사라졌으면 홈으로 돌아간다.
            if let current = selection, !FileManager.default.fileExists(atPath: current.path) {
                selection = nil
                isEditing = false
            }
            if selectHome || selection == nil {
                selection = selection ?? homeDocument()
            }
            reloadToken += 1
        }
    }

    private func homeDocument() -> URL? {
        guard let rootPath = rootURL?.path else { return nil }
        for candidate in Self.homeCandidates {
            if let match = files.first(where: {
                VaultScanner.relativePath(of: $0.url, rootPath: rootPath).lowercased() == candidate
            }) {
                return match.url
            }
        }
        return files.first(where: { $0.kind == .markdown })?.url
    }

    // MARK: - 탐색

    func navigate(to url: URL, fragment: String? = nil) {
        if url == selection {
            self.fragment = fragment
            return
        }
        if let current = selection {
            backStack.append(current)
        }
        forwardStack.removeAll()
        selection = url
        self.fragment = fragment
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        if let current = selection { forwardStack.append(current) }
        selection = previous
        fragment = nil
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let current = selection { backStack.append(current) }
        selection = next
        fragment = nil
    }

    func reload() {
        rescan()
    }

    // MARK: - 편집

    var canEditSelection: Bool {
        guard let selection else { return false }
        return DocumentKind.isEditable(DocumentKind(url: selection))
    }

    func toggleEditing() {
        guard canEditSelection || isEditing else { return }
        isEditing.toggle()
    }

    func requestSave() {
        saveRequest += 1
    }

    /// 볼트 안의 텍스트 파일을 원자적으로 저장하고, 보기 화면이 새 내용을 다시 그리게 한다.
    func write(_ text: String, to url: URL) throws {
        guard let root = rootURL,
              url.standardizedFileURL.path.hasPrefix(root.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        // 본문 검색·백링크 인덱스와 git 상태도 함께 갱신한다 (rescan이 reloadToken을 올린다).
        rescan()
    }

    /// 렌더러 안에서 클릭된 leaf:// 링크를 처리한다.
    func openLink(_ url: URL) {
        let fragment = url.fragment(percentEncoded: false)
        switch url.host() {
        case LeafURL.vaultHost:
            let path = url.path(percentEncoded: false)
            if let file = fileURL(forVaultPath: path) ?? fileURL(forVaultPath: path + ".md") {
                navigate(to: file, fragment: fragment)
            } else {
                errorMessage = "문서를 찾을 수 없습니다: \(path)"
            }
        case LeafURL.wikilinkHost:
            let target = String(url.path(percentEncoded: false).dropFirst())
            if let file = resolveWikilink(target) {
                navigate(to: file, fragment: fragment)
            } else {
                errorMessage = "‘\(target)’ 문서가 아직 없습니다."
            }
        default:
            break
        }
    }

    // MARK: - 경로 변환

    func resolveWikilink(_ target: String) -> URL? {
        VaultScanner.resolveWikilink(target, in: linkIndex)
    }

    /// leaf://vault/<상대경로> → 실제 파일 URL. 볼트 밖으로 벗어나는 경로는 거부한다.
    func fileURL(forVaultPath path: String) -> URL? {
        guard let root = rootURL else { return nil }
        let relative = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let url = root.appending(path: relative).standardizedFileURL
        guard url.path == root.path || url.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func relativePath(of url: URL) -> String {
        VaultScanner.relativePath(of: url, rootPath: rootURL?.path ?? "")
    }

    func webURL(for fileURL: URL, fragment: String? = nil) -> URL {
        LeafURL.vault(relativePath(of: fileURL), fragment: fragment)
    }

    // MARK: - 보안 범위 북마크 (앱 재실행 시 볼트 복원)

    private func saveBookmark(for url: URL) {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        if let data = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        }
    }

    private func restoreVault() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
            return
        }
        open(folder: url)
    }

    private func stopAccessing() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }
}

/// 렌더러가 쓰는 leaf:// URL 규칙
///  - leaf://app/<경로>      앱 번들의 Web 리소스 (CSS, JS)
///  - leaf://vault/<경로>    볼트 안의 파일 (.md는 HTML로 렌더링, ?raw 면 원본)
///  - leaf://wikilink/<이름> [[위키링크]] 대상 (이름으로 파일을 찾음)
enum LeafURL {
    static let scheme = "leaf"
    static let appHost = "app"
    static let vaultHost = "vault"
    static let wikilinkHost = "wikilink"

    static func vault(_ relativePath: String, fragment: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = vaultHost
        components.path = "/" + relativePath
        components.fragment = fragment
        return components.url!
    }
}
