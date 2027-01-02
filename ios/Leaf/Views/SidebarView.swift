import SwiftUI

struct SidebarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var query = ""
    @State private var contentHits: [SearchHit] = []
    /// 트리에 문서 제목을 보여줄지 (설정 → 표시). 기본은 파일명.
    @AppStorage(Workspace.treeTitlesKey) private var showsTitles = false
    /// 끌어 온 항목이 지금 올라가 있는 폴더 (루트면 볼트 URL). 강조 표시용.
    @State private var dropTarget: URL?

    var body: some View {
        #if DEBUG
        let _ = PerfTrace.mark("SidebarView.body")
        #endif
        @Bindable var workspace = workspace
        // 행마다 다시 계산하지 않도록 한 번만 만든다. (행 수 × 볼트 파일 수로 커져 문서 전환이 수 초씩 멈췄었다)
        let context = RowContext(
            changeKinds: changeKinds,
            logURL: workspace.logURL,
            selection: workspace.selection,
            rootPath: workspace.rootURL?.path ?? "",
            titles: showsTitles ? workspace.titles : nil
        )
        // 검색 결과는 지금처럼 파일명으로 보여 준다 (트리만 제목 표시 옵션을 따른다).
        let searchContext = context.withoutTitles
        List(selection: selection) {
            if query.isEmpty {
                Section {} header: { vaultTitle }
                if workspace.homeURL != nil || workspace.logURL != nil {
                    Section {
                        if let home = workspace.homeURL { pinnedRow("홈", systemImage: "house", url: home) }
                        if let log = workspace.logURL { pinnedRow("변경 기록", systemImage: "clock.arrow.circlepath", url: log) }
                    }
                }
                TreeRows(nodes: workspace.tree, isExpanded: expansion) { node in
                    row(node, context)
                }
                .listRowBackground(Color.clear)
            } else {
                if !searchResults.isEmpty {
                    Section("파일 이름") {
                        ForEach(searchResults) { node in
                            row(node, searchContext, showPath: true)
                        }
                    }
                }
                if !contentHits.isEmpty {
                    Section("본문") {
                        ForEach(contentHits) { hit in
                            hitRow(hit)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(LeafColor.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { SyncStatusBar() }
        .searchable(text: $query, isPresented: $workspace.isSearchPresented, placement: .sidebar, prompt: "파일 이름·본문 검색")
        .task(id: query) {
            // 입력이 멈춘 뒤에만 본문을 검색한다.
            guard !query.isEmpty else { contentHits = []; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let texts = workspace.texts
            let needle = query
            contentHits = await Task.detached(priority: .userInitiated) {
                VaultScanner.search(needle, texts: texts)
            }.value
        }
        .navigationTitle(workspace.rootURL?.lastPathComponent ?? "Leaf")
        #if os(iOS)
        // 큰 제목은 목록 맨 위의 볼트 이름 버튼(vaultTitle)이 대신한다.
        // toolbar .largeTitle 자리의 뷰는 눌리지 않아서(iOS 26) 목록 안에 둔다. 막대의 작은 제목은 숨긴다.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) } }
        #endif
        .overlay {
            if !query.isEmpty, searchResults.isEmpty, contentHits.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    /// 사이드바 맨 위의 볼트 이름(큰 제목). 누르면 볼트 목록이 열린다.
    private var vaultTitle: some View {
        Button {
            workspace.isVaultListPresented = true
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: LeafSpace.sm) {
                Text(workspace.rootURL?.lastPathComponent ?? "Leaf")
                    .font(.largeTitle.bold())
                    .foregroundStyle(LeafColor.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(LeafColor.muted)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .listRowInsets(EdgeInsets(top: 0, leading: LeafSpace.xs, bottom: LeafSpace.sm, trailing: 0))
        .accessibilityIdentifier("vault-switcher")
        // 볼트 이름(루트)에도 폴더 행과 같은 메뉴를 둔다.
        .contextMenu { if let root = workspace.rootURL { newEntryButtons(in: root) } }
        .accessibilityHint("볼트 목록을 엽니다")
        // 볼트 이름에 놓으면 볼트 루트로 옮긴다.
        .background(dropTarget != nil && dropTarget == workspace.rootURL ? LeafColor.accentSoft : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .modifier(MoveDropTarget(folder: workspace.rootURL, dropTarget: $dropTarget))
    }

    /// 폴더의 펼침 상태. 행 탭과 ">" 버튼이 같은 상태를 바꾼다.
    private func expansion(_ folder: URL) -> Binding<Bool> {
        Binding(
            get: { workspace.expandedFolders.contains(folder) },
            set: { expanded in
                if expanded {
                    workspace.expandedFolders.insert(folder)
                } else {
                    workspace.expandedFolders.remove(folder)
                }
            }
        )
    }

    private func toggle(_ folder: URL) {
        withAnimation { expansion(folder).wrappedValue.toggle() }
    }

    /// 폴더 행을 누르면 펼치거나 접고(선택은 바꾸지 않는다), 파일 선택만 탐색으로 연결한다.
    private var selection: Binding<URL?> {
        Binding(
            get: { workspace.selection },
            set: { url in
                guard let url else { return }
                if url.hasDirectoryPath {
                    toggle(url)
                } else {
                    workspace.navigate(to: url)
                }
            }
        )
    }

    private var searchResults: [FileNode] {
        workspace.files.filter { $0.name.localizedStandardContains(query) }
    }

    /// 커밋 안 된 파일 경로 → 변경 종류 (사이드바 점 표시용)
    private var changeKinds: [String: GitFileChange.Kind] {
        Dictionary(workspace.sync.status?.changes.map { ($0.path, $0.kind) } ?? [], uniquingKeysWith: { first, _ in first })
    }

    /// 행을 그릴 때 필요한, 행과 무관한 값들
    private struct RowContext {
        let changeKinds: [String: GitFileChange.Kind]
        let logURL: URL?
        let selection: URL?
        let rootPath: String
        /// 문서 제목 표시를 켰을 때만 넣는다 (스캔 때 만든 캐시, 행마다 파일을 읽지 않는다).
        var titles: [URL: String]?

        var withoutTitles: RowContext {
            var copy = self
            copy.titles = nil
            return copy
        }
    }

    private func changeColor(_ node: FileNode, _ context: RowContext) -> Color? {
        guard !node.isDirectory, !context.changeKinds.isEmpty else { return nil }
        switch context.changeKinds[VaultScanner.relativePath(of: node.url, rootPath: context.rootPath)] {
        case .added: return LeafColor.green
        case .modified, .deleted: return LeafColor.yellow
        case .conflicted: return LeafColor.red
        case nil: return nil
        }
    }

    private func row(_ node: FileNode, _ context: RowContext, showPath: Bool = false) -> some View {
        let name = displayName(node, context)
        let color = changeColor(node, context)
        let kind = node.kind
        return Label {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: LeafSpace.sm) {
                    Text(name)
                        .lineLimit(1)
                    if let color {
                        Circle().fill(color).frame(width: 6, height: 6)
                    }
                }
                if showPath {
                    Text(workspace.relativePath(of: node.url.deletingLastPathComponent()))
                        .font(.caption)
                        .foregroundStyle(LeafColor.muted)
                        .lineLimit(1)
                }
            }
        } icon: {
            Image(systemName: kind.systemImage)
                .foregroundStyle(node.isDirectory ? LeafColor.accent : LeafColor.muted)
        }
        .foregroundStyle(kind.isViewable || node.isDirectory ? LeafColor.fg : LeafColor.muted)
        .listRowBackground(node.url == context.selection || node.url == dropTarget ? LeafColor.accentSoft : Color.clear)
        .tag(node.url)
        // VoiceOver: 폴더 행은 펼침 상태를 알려 주는 버튼이다.
        .modifier(FolderAccessibility(
            isExpanded: node.isDirectory ? workspace.expandedFolders.contains(node.url) : nil,
            toggle: { toggle(node.url) }
        ))
        // 행을 끌어 폴더 행이나 볼트 이름에 놓으면 옮긴다 (iPad, iPhone은 길게 눌러 끌기).
        .draggable(node.url)
        .modifier(MoveDropTarget(folder: node.isDirectory ? node.url : nil, dropTarget: $dropTarget))
        .contextMenu {
            if node.isDirectory {
                newEntryButtons(in: node.url)
            } else {
                Button("같은 폴더에 새 문서", systemImage: "square.and.pencil") {
                    workspace.requestNewEntry(.document, in: node.url.deletingLastPathComponent())
                }
            }
            if !node.isDirectory, !ExportFormat.available(for: node.url).isEmpty {
                Menu("다른 형식으로 저장", systemImage: "square.and.arrow.down.on.square") {
                    ExportButtons(file: node.url)
                }
            }
            Divider()
            Button("이동…", systemImage: "folder") {
                workspace.moveSourceRequest = MoveSource(url: node.url, isDirectory: node.isDirectory)
            }
        }
    }

    /// 폴더 행·볼트 이름의 "새 문서", "새 폴더" 메뉴
    @ViewBuilder
    private func newEntryButtons(in folder: URL) -> some View {
        Button("새 문서", systemImage: "square.and.pencil") { workspace.requestNewEntry(.document, in: folder) }
        Button("새 폴더", systemImage: "folder.badge.plus") { workspace.requestNewEntry(.folder, in: folder) }
    }

    private func displayName(_ node: FileNode, _ context: RowContext) -> String {
        if node.url == context.logURL { return "변경 기록" }
        if node.kind == .markdown, let title = context.titles?[node.url] { return title }
        return node.kind == .markdown ? node.url.deletingPathExtension().lastPathComponent : node.name
    }

    private func pinnedRow(_ title: String, systemImage: String, url: URL) -> some View {
        Label {
            Text(title).foregroundStyle(LeafColor.fg)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(LeafColor.accent)
        }
        .listRowBackground(url == workspace.selection ? LeafColor.accentSoft : Color.clear)
        .tag(url)
    }

    private func hitRow(_ hit: SearchHit) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(hit.url.deletingPathExtension().lastPathComponent).lineLimit(1)
                Text(Self.highlighted(hit.snippet, query: query))
                    .font(.caption).foregroundStyle(LeafColor.muted).lineLimit(2)
            }
        } icon: {
            Image(systemName: "text.magnifyingglass").foregroundStyle(.secondary)
        }
        .tag(hit.url)
    }

    /// 일치 구간에 `mark` 배경을 입힌다.
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return attributed }
        var from = attributed.startIndex
        while from < attributed.endIndex,
              let range = attributed[from...].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) {
            attributed[range].backgroundColor = LeafColor.mark
            attributed[range].foregroundColor = LeafColor.fg
            from = range.upperBound
        }
        return attributed
    }
}

/// 볼트 트리. 펼침 상태를 밖에서 쥐려고 OutlineGroup 대신 DisclosureGroup을 재귀로 쓴다.
/// 접힌 폴더의 하위 행은 만들지 않는다.
private struct TreeRows<Row: View>: View {
    let nodes: [FileNode]
    let isExpanded: (URL) -> Binding<Bool>
    let row: (FileNode) -> Row

    var body: some View {
        ForEach(nodes) { node in
            if node.isDirectory {
                DisclosureGroup(isExpanded: isExpanded(node.url)) {
                    TreeRows(nodes: node.children ?? [], isExpanded: isExpanded, row: row)
                } label: {
                    row(node)
                }
            } else {
                row(node)
            }
        }
    }
}

/// 폴더 행에 버튼 특성, 펼침 상태, 누르기 동작을 준다. `isExpanded`가 nil이면(파일 행) 그대로 둔다.
private struct FolderAccessibility: ViewModifier {
    let isExpanded: Bool?
    let toggle: () -> Void

    func body(content: Content) -> some View {
        if let isExpanded {
            content
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(isExpanded ? "펼쳐짐" : "접힘")
                .accessibilityAction { toggle() }
        } else {
            content
        }
    }
}

/// 사이드바 행을 놓을 수 있는 폴더. `folder`가 nil이면(파일 행) 아무것도 하지 않는다.
private struct MoveDropTarget: ViewModifier {
    @Environment(Workspace.self) private var workspace
    let folder: URL?
    @Binding var dropTarget: URL?

    func body(content: Content) -> some View {
        if let folder {
            content.dropDestination(for: URL.self) { urls, _ in
                // 한 번에 하나만 옮긴다 (규칙: 파일 하나나 폴더 하나).
                guard let item = urls.first, item.isFileURL, urls.count == 1 else { return false }
                workspace.requestMove(item, to: folder)
                return true
            } isTargeted: { targeted in
                if targeted { dropTarget = folder } else if dropTarget == folder { dropTarget = nil }
            }
        } else {
            content
        }
    }
}

/// 사이드바 하단의 git 상태 한 줄. 누르면 동기화 시트가 열린다.
struct SyncStatusBar: View {
    @Environment(Workspace.self) private var workspace

    var body: some View {
        let sync = workspace.sync
        if sync.isRepository {
            Button {
                workspace.isSyncPresented = true
            } label: {
                HStack(spacing: LeafSpace.sm) {
                    if let busy = sync.busyLabel {
                        ProgressView().controlSize(.small)
                        Text(busy)
                    } else {
                        let (color, text) = summary(sync)
                        Circle().fill(color).frame(width: 8, height: 8)
                        Text(text)
                    }
                    Spacer()
                }
                .font(.system(size: LeafSize.fontSizeSmall))
                .foregroundStyle(LeafColor.muted)
                .padding(.horizontal, LeafSpace.lg)
                .frame(minHeight: LeafSize.rowHeight + LeafSpace.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(LeafColor.sidebar)
            .overlay(alignment: .top) { LeafColor.border.frame(height: 1) }
        }
    }

    private func summary(_ sync: SyncModel) -> (Color, String) {
        if sync.isPaused {
            return (LeafColor.red, "▲ 충돌 \(max(1, sync.problemFiles.count)) · 자동 동기화 멈춤")
        }
        if sync.lastFailed, let message = sync.lastMessage {
            return (LeafColor.red, "▲ " + message.prefix(24))
        }
        // 연결 토큰이 만료되어 다시 연결해야 하면 먼저 알린다. 누르면 동기화 화면에서 [다시 연결]이 보인다.
        if sync.needsReconnect, let c = sync.connection {
            return (LeafColor.orange, "다시 연결 필요 · \(c.service.title) \(c.login)")
        }
        // 자동 동기화가 멈춘 상태임을 함께 알린다. 누르면 동기화 화면에서 이유와 [다시 시도]가 보인다.
        if let failure = sync.autoFailure {
            return (LeafColor.orange, "\(failure.title) · \(failure.reason.prefix(16)) · 자동 멈춤")
        }
        if sync.isOffline { return (LeafColor.gray, "○ 오프라인") }
        guard let status = sync.status else { return (LeafColor.gray, "상태 확인 중") }
        if status.changes.contains(where: { $0.kind == .conflicted }) { return (LeafColor.red, "▲ 충돌") }
        if !status.changes.isEmpty { return (LeafColor.yellow, "변경 \(status.changes.count)개") }
        if sync.hasPendingReceive { return (LeafColor.accent, "↓ 받을 변경 있음") }
        if let behind = status.behind, behind > 0 { return (LeafColor.accent, "↓ \(behind) pull 가능") }
        if let ahead = status.ahead, ahead > 0 { return (LeafColor.orange, "↑ \(ahead) push 가능") }
        if let date = sync.lastSuccess {
            let ago = Date().timeIntervalSince(date)
            return (LeafColor.green, ago < 60 ? "최신 · 방금" : "최신 · \(Int(ago / 60))분 전")
        }
        return (LeafColor.green, "동기화됨")
    }
}

