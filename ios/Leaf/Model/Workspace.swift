import Foundation
import Observation

/// 현재 열린 볼트(문서 폴더)와 탐색 상태.
@MainActor
@Observable
final class Workspace {
    private(set) var rootURL: URL?
    private(set) var tree: [FileNode] = []
    private(set) var files: [FileNode] = []
    /// 사이드바 트리에서 펼친 폴더. 다시 스캔해도 유지하고, 볼트를 바꾸면 비운다.
    var expandedFolders: Set<URL> = []
    private(set) var selection: URL? {
        // 새로 연 문서는 그 시점의 파일 상태로 그려지므로, 다음 스캔에서 비교할 기준으로 기록한다.
        didSet { if selection != oldValue { displayedStamp = selection.flatMap(FileStamp.init) } }
    }
    /// 선택된 문서 안에서 스크롤할 위치 (헤딩 id)
    private(set) var fragment: String?
    /// 값이 바뀌면 열린 문서를 다시 렌더링한다.
    private(set) var reloadToken = 0
    var isImporterPresented = false
    /// 볼트 목록(전환·관리) 시트
    var isVaultListPresented = false
    var isSyncPresented = false
    var isBacklinksPresented = false
    /// iPhone 하단 탭의 검색: 사이드바로 가서 검색창을 연다.
    var isSearchPresented = false
    /// 없는 위키링크를 눌렀을 때 새 문서를 만들지 묻는 요청
    var newDocumentRequest: NewDocumentRequest?
    /// 새 문서·새 폴더 이름을 묻는 시트 (사이드바 버튼, ⌘N, 행 메뉴)
    var newEntryRequest: NewEntryRequest?
    var errorMessage: String?
    /// 짧은 알림 (문서 이동 완료 등). 몇 초 뒤 사라진다.
    var notice: WorkspaceNotice?
    /// "이동…"으로 폴더 고르기 시트를 띄울 항목
    var moveSourceRequest: MoveSource?
    /// 고칠 링크가 있어 확인을 기다리는 이동
    var pendingMove: VaultMover.Plan?
    /// 편집 모드 (markdown/텍스트 파일에만 적용)
    var isEditing = false
    /// 값이 바뀌면 열린 편집기가 즉시 저장한다 (⌘S).
    private(set) var saveRequest = 0
    /// 값이 바뀌면 열린 편집기가 미리보기 배치를 다음 것으로 바꾼다 (⌘⇧P).
    private(set) var previewToggleRequest = 0
    /// 내보내는 중인 형식 (진행 표시용). nil이면 내보내는 중이 아니다.
    var exportingFormat: ExportFormat?
    /// 열린 편집기에 저장하지 않은 내용이 있는지. 편집기가 기록하고, 내보내기 전에 확인한다.
    @ObservationIgnored var hasUnsavedEdits = false

    private(set) var backlinks: [URL: [Backlink]] = [:]
    /// git 동기화 상태와 동작
    let sync = SyncModel()

    #if DEBUG
    private var debugDocument: String?
    #endif
    private let watcher = VaultWatcher()
    /// 방금 만든 새 문서와 초기 내용. 아무것도 쓰지 않고 떠나면 지운다.
    private var untouchedNewDocument: (url: URL, content: String)?
    private var linkIndex: [String: URL] = [:]
    private(set) var texts: [URL: String] = [:]
    /// frontmatter aliases 원문 (렌더러에 넘김)
    private(set) var aliasNames: [String] = []
    /// markdown 문서 제목 (사이드바 "문서 제목" 표시용). 스캔할 때 한 번 만든다.
    private(set) var titles: [URL: String] = [:]
    /// 볼트 파일의 상대경로 목록 (렌더러에 넘겨 없는 위키링크를 표시). 스캔할 때 한 번 만든다.
    private(set) var pagePaths: [String] = []
    /// 홈 문서 (index.md, wiki/index.md 등)
    private(set) var homeURL: URL?
    /// 변경 기록 문서 (log.md 또는 wiki/log.md)
    private(set) var logURL: URL?
    /// 열린 문서가 마지막으로 그려질 때의 파일 상태. 스캔 후 이 값이 그대로면 다시 그리지 않는다.
    @ObservationIgnored private var displayedStamp: FileStamp?
    /// 스캔이 진행 중이면 새 요청은 합쳐 두었다가 끝난 뒤 한 번만 다시 스캔한다.
    @ObservationIgnored private(set) var isScanning = false
    @ObservationIgnored private var pendingScan: (selectHome: Bool, forceReload: Bool)?
    private var backStack: [URL] = []
    private var forwardStack: [URL] = []
    private var scopedURL: URL?

    private static let bookmarkKey = "vaultBookmark"
    /// 사이드바 트리에 문서 제목을 보여줄지 (@AppStorage 키, 기본: 파일명)
    nonisolated static let treeTitlesKey = "sidebarTreeTitles"
    private static let homeCandidates = ["index.md", "readme.md", "home.md", "wiki/index.md", "wiki/readme.md"]

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    init() {
        #if DEBUG
        PerfTrace.begin("launch")
        #endif
        sync.onFilesChanged = { [weak self] in self?.rescan() }
        watcher.onChange = { [weak self] in self?.rescan() }
        #if DEBUG
        // 개발용: `-LeafReset YES`면 저장된 볼트와 복제한 볼트(Documents/Vaults)를 지우고 빈 상태로 시작한다.
        if UserDefaults.standard.bool(forKey: "LeafReset") {
            UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
            UserDefaults.standard.removeObject(forKey: VaultLibrary.rememberedKey)
            if let docs = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
                try? FileManager.default.removeItem(at: docs.appending(path: "Vaults"))
            }
            return
        }
        // 개발용: `-LeafOpenVault <경로>` 실행 인자로 폴더를 바로 연다.
        if let path = UserDefaults.standard.string(forKey: "LeafOpenVault") {
            open(folder: URL(filePath: path, directoryHint: .isDirectory), remember: false)
            // 화면 점검용: -LeafOpenDoc <상대경로>, -LeafEdit YES, -LeafShowSync YES, -LeafShowBacklinks YES
            let defaults = UserDefaults.standard
            debugDocument = defaults.string(forKey: "LeafOpenDoc")
            isEditing = defaults.bool(forKey: "LeafEdit")
            isSyncPresented = defaults.bool(forKey: "LeafShowSync")
            isBacklinksPresented = defaults.bool(forKey: "LeafShowBacklinks")
            isSearchPresented = defaults.bool(forKey: "LeafShowSearch")
            return
        }
        #endif
        restoreVault()
    }

    // MARK: - 볼트 열기

    /// - remember: 폴더 열기로 연 볼트(Documents/Vaults 밖)를 볼트 목록에 기억한다.
    func open(folder url: URL, remember: Bool = true) {
        stopAccessing()
        if url.startAccessingSecurityScopedResource() {
            scopedURL = url
        }
        // /private/var ↔ /var 같은 표기 차이로 경로 비교가 어긋나지 않게 항상 standardized 형태를 쓴다.
        rootURL = VaultLibrary.canonical(url)
        expandedFolders = []
        selection = nil
        fragment = nil
        isEditing = false
        untouchedNewDocument = nil
        backStack.removeAll()
        forwardStack.removeAll()
        saveBookmark(for: url)
        if remember, !VaultLibrary.isCloned(url, vaultsDirectory: VaultLibrary.vaultsDirectory()) {
            VaultLibrary.remember(url)
        }
        sync.attach(root: rootURL)
        rescan(selectHome: true)
    }

    // MARK: - 볼트 전환·관리

    /// 다른 볼트로 바꾼다. 편집 중이면 먼저 저장하게 한 뒤 바꾼다 (저장은 지금 볼트 안에서만 된다).
    func switchVault(to url: URL) {
        if let root = rootURL, VaultLibrary.samePath(root, url) { return }
        guard isEditing else {
            open(folder: url)
            return
        }
        requestSave()
        isEditing = false
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            open(folder: url)
        }
    }

    /// 열린 볼트를 닫고 빈 상태로 돌아간다.
    func closeVault() {
        watcher.stop()
        stopAccessing()
        rootURL = nil
        tree = []
        files = []
        expandedFolders = []
        selection = nil
        fragment = nil
        isEditing = false
        untouchedNewDocument = nil
        backStack.removeAll()
        forwardStack.removeAll()
        linkIndex = [:]
        texts = [:]
        aliasNames = []
        backlinks = [:]
        pagePaths = []
        homeURL = nil
        logURL = nil
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        sync.attach(root: nil)
        reloadToken += 1
    }

    func isCurrent(_ entry: VaultEntry) -> Bool {
        rootURL.map { VaultLibrary.samePath($0, entry.url) } ?? false
    }

    /// 지금 볼트에 git 작업이 돌고 있으면 폴더를 옮기거나 지우지 않는다.
    private func ensureIdle(_ entry: VaultEntry) throws {
        if isCurrent(entry), sync.isBusy || sync.isAutoRunning {
            throw GitError("동기화가 끝난 뒤 다시 시도하세요.")
        }
    }

    /// 복제한 볼트의 폴더 이름을 바꾼다. 열려 있던 볼트면 새 이름으로 다시 연다.
    func renameVault(_ entry: VaultEntry, to newName: String, existing: [String]) throws {
        guard entry.origin == .cloned else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != entry.name else { return }
        // 대소문자만 바꾸는 경우는 자기 자신과 겹쳐도 된다.
        let others = existing.filter { $0.lowercased() != entry.name.lowercased() }
        if let problem = VaultLibrary.nameProblem(name, existing: others) { throw GitError(problem) }
        try ensureIdle(entry)
        let wasCurrent = isCurrent(entry)
        if wasCurrent { closeVault() }
        let destination = entry.url.deletingLastPathComponent().appending(path: name, directoryHint: .isDirectory)
        do {
            try FileManager.default.moveItem(at: entry.url, to: destination)
        } catch {
            if wasCurrent { open(folder: entry.url) }
            throw GitError("이름을 바꾸지 못했습니다: \(error.localizedDescription)")
        }
        SyncModel.moveSettings(from: VaultLibrary.canonical(entry.url), to: VaultLibrary.canonical(destination))
        if wasCurrent { open(folder: destination) }
    }

    /// 복제한 볼트는 폴더를 지우고, 폴더 열기로 연 볼트는 목록에서만 뺀다.
    /// 지금 볼트였으면 남은 볼트 중 첫 번째를 열고, 없으면 빈 상태로 둔다.
    func removeVault(_ entry: VaultEntry, next: URL?) throws {
        try ensureIdle(entry)
        let wasCurrent = isCurrent(entry)
        if wasCurrent { closeVault() }
        switch entry.origin {
        case .cloned:
            do {
                try FileManager.default.removeItem(at: entry.url)
            } catch {
                if wasCurrent { open(folder: entry.url) }
                throw GitError("볼트를 지우지 못했습니다: \(error.localizedDescription)")
            }
            SyncModel.moveSettings(from: VaultLibrary.canonical(entry.url), to: nil)
        case .opened:
            VaultLibrary.forget(entry.url)
        }
        if wasCurrent, let next { open(folder: next) }
    }

    /// 볼트를 다시 훑어 트리·인덱스를 갱신한다.
    /// - selectHome: 끝난 뒤 (선택이 없으면) 홈 문서를 연다.
    /// - forceReload: 열린 문서의 파일이 그대로여도 다시 그린다 (새로고침 버튼, 저장).
    ///   아니면 열린 문서 파일이 바뀌었거나 파일 목록이 달라졌을 때만 다시 그린다.
    func rescan(selectHome: Bool = false, forceReload: Bool = false) {
        guard let root = rootURL else { return }
        if isScanning {
            pendingScan = (selectHome || pendingScan?.selectHome == true, forceReload || pendingScan?.forceReload == true)
            return
        }
        isScanning = true
        sync.refresh()
        Task {
            defer {
                isScanning = false
                if let pending = pendingScan {
                    pendingScan = nil
                    rescan(selectHome: pending.selectHome, forceReload: pending.forceReload)
                }
            }
            #if DEBUG
            let scanStart = Date()
            #endif
            let snapshot = await Task.detached(priority: .userInitiated) {
                VaultScanner.scan(root: root)
            }.value
            #if DEBUG
            PerfTrace.note("vault scan \(snapshot.files.count) files: \(Int(Date().timeIntervalSince(scanStart) * 1000))ms")
            #endif
            guard root == rootURL else { return }
            let previousSelection = selection
            let pagesChanged = snapshot.pagePaths != pagePaths || snapshot.aliasNames != aliasNames
            tree = snapshot.tree
            files = snapshot.files
            linkIndex = snapshot.linkIndex
            texts = snapshot.texts
            aliasNames = snapshot.aliasNames
            if titles != snapshot.titles { titles = snapshot.titles }
            backlinks = snapshot.backlinks
            pagePaths = snapshot.pagePaths
            (homeURL, logURL) = Self.specialDocuments(files: snapshot.files, paths: snapshot.pagePaths)
            watcher.update(directories: [root] + Self.directories(in: snapshot.tree), file: selection)
            // pull 등으로 열려 있던 문서가 사라졌으면 홈으로 돌아간다.
            if let current = selection, !isEditing, !FileManager.default.fileExists(atPath: current.path) {
                selection = nil
                isEditing = false
            }
            #if DEBUG
            if let doc = debugDocument, let url = fileURL(forVaultPath: doc) {
                selection = url
                fragment = UserDefaults.standard.string(forKey: "LeafOpenFragment")
                debugDocument = nil
            }
            #endif
            if selectHome || selection == nil {
                selection = selection ?? homeURL
            }
            if forceReload || pagesChanged || selection != previousSelection || needsReload(selection) {
                displayedStamp = selection.flatMap(FileStamp.init)
                reloadToken += 1
            }
        }
    }

    /// 열린 문서를 다시 그려야 하는지. markdown·텍스트는 그 파일만 보면 되지만,
    /// HTML·PDF·이미지는 다른 볼트 파일(스크립트, 이미지)을 쓸 수 있으므로 항상 다시 그린다.
    private func needsReload(_ url: URL?) -> Bool {
        guard let url else { return false }
        switch DocumentKind(url: url) {
        case .markdown, .text: return FileStamp(url) != displayedStamp
        default: return true
        }
    }

    private static func directories(in nodes: [FileNode]) -> [URL] {
        nodes.flatMap { node in node.isDirectory ? [node.url] + directories(in: node.children ?? []) : [] }
    }

    /// 홈·변경 기록 문서를 찾는다. 문서를 열 때마다 사이드바가 읽으므로 계산은 스캔 때 한 번만 한다.
    private static func specialDocuments(files: [FileNode], paths: [String]) -> (home: URL?, log: URL?) {
        let lowered = paths.map { $0.lowercased() }
        var home: URL?
        for candidate in homeCandidates {
            if let index = lowered.firstIndex(of: candidate) { home = files[index].url; break }
        }
        home = home ?? files.first(where: { $0.kind == .markdown })?.url
        let log = lowered.firstIndex { $0 == "log.md" || $0 == "wiki/log.md" }.map { files[$0].url }
        return (home, log)
    }

    // MARK: - 탐색

    /// 새로 만든 문서를 아무것도 쓰지 않고 떠났다면 지운다. 편집기가 마지막 저장을 끝낼 시간을 둔 뒤 확인한다.
    private func scheduleUntouchedCheck() {
        guard let pending = untouchedNewDocument else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard untouchedNewDocument?.url == pending.url else { return }
            let stillOpenForEditing = selection == pending.url && isEditing
            guard !stillOpenForEditing else { return }
            untouchedNewDocument = nil
            if let data = try? Data(contentsOf: pending.url),
               String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == pending.content.trimmingCharacters(in: .whitespacesAndNewlines) {
                try? FileManager.default.removeItem(at: pending.url)
                if selection == pending.url { selection = nil }
                rescan(selectHome: true)
            }
        }
    }

    func navigate(to url: URL, fragment: String? = nil) {
        #if DEBUG
        PerfTrace.begin(relativePath(of: url))
        defer { PerfTrace.mark("navigate done") }
        #endif
        defer { scheduleUntouchedCheck() }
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
        rewatch()
    }

    func goBack() {
        defer { scheduleUntouchedCheck() }
        guard let previous = backStack.popLast() else { return }
        if let current = selection { forwardStack.append(current) }
        selection = previous
        fragment = nil
        rewatch()
    }

    func goForward() {
        defer { scheduleUntouchedCheck() }
        guard let next = forwardStack.popLast() else { return }
        if let current = selection { backStack.append(current) }
        selection = next
        fragment = nil
        rewatch()
    }

    /// 편집 중 삭제된 문서 배너의 [닫기]
    func closeDeletedDocument() {
        isEditing = false
        selection = nil
        rescan(selectHome: true)
    }

    private func rewatch() {
        guard let root = rootURL else { return }
        watcher.update(directories: [root] + Self.directories(in: tree), file: selection)
    }

    func reload() {
        rescan(forceReload: true)
    }

    #if DEBUG
    /// 개발용 벤치마크: `-LeafBench "a.md|b.md|..."`면 문서 로드가 끝날 때마다 다음 문서로 넘어간다.
    @ObservationIgnored private var benchQueue: [String]?
    func benchNext() {
        if benchQueue == nil {
            benchQueue = UserDefaults.standard.string(forKey: "LeafBench")?.split(separator: "|").map(String.init) ?? []
        }
        guard let next = benchQueue?.first else { return }
        benchQueue?.removeFirst()
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            if let url = fileURL(forVaultPath: next) { navigate(to: url) }
        }
    }
    #endif

    // MARK: - 편집

    var canEditSelection: Bool {
        guard let selection else { return false }
        return DocumentKind.isEditable(DocumentKind(url: selection))
    }

    func toggleEditing() {
        guard canEditSelection || isEditing else { return }
        isEditing.toggle()
        if !isEditing { scheduleUntouchedCheck() }
    }

    func requestSave() {
        saveRequest += 1
    }

    /// 편집기의 편집/나란히/미리보기 전환을 요청한다. markdown 편집 중에만 의미가 있다.
    func requestPreviewToggle() {
        guard isEditing else { return }
        previewToggleRequest += 1
    }

    /// 편집 중인 문서가 markdown이라 미리보기를 쓸 수 있는지
    var canPreviewSelection: Bool {
        guard isEditing, let selection else { return false }
        return DocumentKind(url: selection) == .markdown
    }

    /// 볼트 안의 텍스트 파일을 원자적으로 저장하고, 보기 화면이 새 내용을 다시 그리게 한다.
    func write(_ text: String, to url: URL) throws {
        guard let root = rootURL,
              url.standardizedFileURL.path.hasPrefix(root.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try Data(text.utf8).write(to: url, options: .atomic)
        // 본문 검색·백링크 인덱스와 git 상태도 함께 갱신한다 (rescan이 reloadToken을 올린다).
        rescan(forceReload: true)
        sync.scheduleAutoPush()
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
                let folder = selection?.deletingLastPathComponent() ?? rootURL
                if let folder {
                    newDocumentRequest = NewDocumentRequest(name: target, folder: folder)
                }
            }
        default:
            break
        }
    }

    /// 없는 위키링크의 새 문서를 링크한 문서와 같은 폴더에 만들고 편집기로 연다.
    /// `[[a/b]]`의 마지막 `/` 앞은 폴더(없으면 폴더 규칙으로 만든다), 뒤는 문서 이름이다.
    /// 이름 규칙은 사이드바 새 문서와 같다 (NewEntry, core/README.md "새 문서").
    func createDocument(_ request: NewDocumentRequest) {
        guard let root = rootURL else { return }
        var name = request.name
        if let hash = name.firstIndex(of: "#") { name = String(name[..<hash]) }
        let components = name.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0 != "." && !$0.isEmpty }
        guard let last = components.last, !components.contains("..") else {
            errorMessage = NewEntry.Problem.empty.errorDescription
            return
        }
        do {
            var folder = request.folder.standardizedFileURL
            guard NewEntry.isValidTarget(folder, root: root) else { throw GitError("여기에는 만들 수 없습니다.") }
            for part in components.dropLast() {
                // 있는 폴더는 NFC+소문자로 찾아 쓰고, 없으면 만든다.
                let key = NewEntry.compareKey(part)
                if let match = NewEntry.existingNames(in: folder).first(where: { NewEntry.compareKey($0) == key }) {
                    folder = folder.appending(path: match, directoryHint: .isDirectory)
                    guard NewEntry.isValidTarget(folder, root: root) else { throw NewEntry.Problem.exists(match) }
                } else {
                    folder = try NewEntry.create(part, kind: .folder, in: folder).url
                }
            }
            do {
                let created = try NewEntry.create(last, kind: .document, in: folder)
                untouchedNewDocument = (created.url, created.content)
                rescan()
                navigate(to: created.url)
                isEditing = true
            } catch NewEntry.Problem.exists(let existing) {
                // 그사이 같은 이름의 문서가 생겼으면 그 문서를 연다.
                let url = folder.appending(path: existing)
                guard DocumentKind.isEditable(DocumentKind(url: url)) else { throw NewEntry.Problem.exists(existing) }
                rescan()
                navigate(to: url)
                isEditing = true
            }
        } catch {
            errorMessage = "문서를 만들지 못했습니다: \(error.localizedDescription)"
        }
    }

    // MARK: - 새 문서·새 폴더

    /// 새 문서를 만들 기본 위치: 열린 문서의 폴더, 없으면 볼트 루트
    var defaultNewEntryFolder: URL? {
        guard let root = rootURL else { return nil }
        return selection?.deletingLastPathComponent().standardizedFileURL ?? root
    }

    /// 이름 입력 시트를 띄운다. `folder`가 nil이면 기본 위치.
    func requestNewEntry(_ kind: NewEntry.Kind, in folder: URL? = nil) {
        guard let base = folder ?? defaultNewEntryFolder else { return }
        newEntryRequest = NewEntryRequest(kind: kind, folder: base.standardizedFileURL)
    }

    /// 볼트 안의 `folder`에 새 문서(폴더)를 만든다. 이름이 규칙에 어긋나면 `NewEntry.Problem`을 던진다.
    /// 문서는 만든 뒤 바로 편집기로 연다. 아무것도 쓰지 않고 떠나면 지운다(untouchedNewDocument).
    /// 커밋하지 않는다: 편집 저장(write)이 자동 push 흐름을 탄다.
    func createEntry(_ name: String, kind: NewEntry.Kind, in folder: URL) throws {
        guard let root = rootURL else { return }
        guard NewEntry.isValidTarget(folder, root: root) else {
            throw GitError("여기에는 만들 수 없습니다 (볼트 밖, .git 안, 없는 폴더).")
        }
        let created = try NewEntry.create(name, kind: kind, in: folder.standardizedFileURL)
        switch kind {
        case .folder:
            notice = WorkspaceNotice(message: "‘\(created.url.lastPathComponent)’ 폴더를 만들었습니다.")
            rescan()
        case .document:
            untouchedNewDocument = (created.url, created.content)
            rescan()
            navigate(to: created.url)
            isEditing = true
        }
    }

    // MARK: - 문서 이동

    /// 파일·폴더 `item`을 볼트 안의 `folder`로 옮기려 한다. 고칠 링크가 있으면 확인 창(pendingMove)을 띄우고,
    /// 없으면 바로 옮긴다. 편집 중이면 먼저 저장한다.
    func requestMove(_ item: URL, to folder: URL) {
        guard let root = rootURL else { return }
        // 볼트 밖에서 끌어 온 항목은 받지 않는다 (relativePath는 볼트 밖이면 파일명만 돌려준다).
        func inside(_ url: URL) -> Bool {
            let path = url.standardizedFileURL.path
            return path == root.path || path.hasPrefix(root.path + "/")
        }
        guard inside(item), inside(folder) else {
            errorMessage = "볼트 안의 항목만 옮길 수 있습니다."
            return
        }
        let source = relativePath(of: item.standardizedFileURL)
        let target = folder.standardizedFileURL.path == root.path ? "" : relativePath(of: folder.standardizedFileURL)
        let wasEditing = isEditing
        if wasEditing { requestSave() }
        Task {
            // 편집기가 저장을 끝낼 시간을 둔다 (switchVault와 같은 방식).
            if wasEditing { try? await Task.sleep(for: .milliseconds(150)) }
            do {
                let plan = try await Task.detached(priority: .userInitiated) {
                    try VaultMover.plan(root: root, source: source, toFolder: target)
                }.value
                guard root == rootURL else { return }
                if plan.linkCount > 0 {
                    pendingMove = plan
                } else {
                    performMove(plan, updateLinks: false)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 확인한 이동을 실행한다. 실행 직전에 계획을 다시 계산한다 (그사이 바뀐 내용 반영).
    func performMove(_ plan: VaultMover.Plan, updateLinks: Bool) {
        guard let root = rootURL else { return }
        pendingMove = nil
        let folder = (plan.destination as NSString).deletingLastPathComponent
        let source = plan.source
        let wasEditing = isEditing
        if wasEditing { requestSave() }
        Task {
            if wasEditing { try? await Task.sleep(for: .milliseconds(150)) }
            do {
                let done = try await Task.detached(priority: .userInitiated) {
                    try VaultMover.move(root: root, source: source, toFolder: folder, updateLinks: updateLinks)
                }.value
                guard root == rootURL else { return }
                followMove(from: root.appending(path: done.source).standardizedFileURL,
                           to: root.appending(path: done.destination).standardizedFileURL)
                let name = (done.destination as NSString).lastPathComponent
                let place = folder.isEmpty ? "볼트 루트" : folder
                notice = WorkspaceNotice(message: updateLinks && done.linkCount > 0
                    ? "‘\(name)’을 \(place)로 옮기고 링크 \(done.linkCount)개를 고쳤습니다."
                    : "‘\(name)’을 \(place)로 옮겼습니다.")
            } catch {
                errorMessage = error.localizedDescription
            }
            rescan(forceReload: true)
            sync.scheduleAutoPush()
        }
    }

    /// 옮긴 항목(또는 그 안)에 있던 열린 문서·이력을 새 경로로 바꾼다.
    private func followMove(from old: URL, to new: URL) {
        func map(_ url: URL) -> URL {
            let path = url.standardizedFileURL.path
            if path == old.path { return new }
            if path.hasPrefix(old.path + "/") { return URL(filePath: new.path + path.dropFirst(old.path.count)) }
            return url
        }
        backStack = backStack.map(map)
        forwardStack = forwardStack.map(map)
        if let current = selection {
            let moved = map(current)
            if moved != current { selection = moved }
        }
        if let pending = untouchedNewDocument { untouchedNewDocument = (map(pending.url), pending.content) }
        rewatch()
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

/// 파일 내용이 바뀌었는지 가볍게 비교하기 위한 수정 시각·크기·inode.
/// URL.resourceValues는 URL 인스턴스에 값이 캐시되므로 매번 파일 시스템에서 직접 읽는다.
struct FileStamp: Equatable {
    let modified: Date?
    let size: Int?
    let inode: Int?

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        modified = attributes[.modificationDate] as? Date
        size = (attributes[.size] as? NSNumber)?.intValue
        inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue
    }
}

/// 화면 아래에 잠깐 보이는 알림
struct WorkspaceNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

/// "이동…"으로 옮길 항목
struct MoveSource: Identifiable {
    let url: URL
    let isDirectory: Bool
    var id: URL { url }
}

/// 없는 위키링크를 눌렀을 때의 새 문서 요청
struct NewDocumentRequest: Identifiable {
    let name: String
    let folder: URL
    var id: String { folder.path + "/" + name }
}

/// 사이드바 버튼·메뉴의 새 문서·새 폴더 요청
struct NewEntryRequest: Identifiable {
    let id = UUID()
    let kind: NewEntry.Kind
    let folder: URL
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
