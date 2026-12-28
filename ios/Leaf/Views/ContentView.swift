import SwiftUI

struct ContentView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.scenePhase) private var scenePhase
    @State private var isCloneShown = false
    @State private var isSettingsShown = false
    @Environment(ConnectionStore.self) private var connections
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var isSearchSheetShown = false
    /// 백그라운드에 다녀왔는지 (활성화될 때 다시 스캔할지 판단)
    @State private var wasInBackground = false

    var body: some View {
        #if DEBUG
        let _ = PerfTrace.mark("ContentView.body")
        #endif
        @Bindable var workspace = workspace

        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            Group {
                if workspace.rootURL == nil {
                    ContentUnavailableView {
                        Label("열린 폴더 없음", systemImage: "leaf")
                    } description: {
                        Text("markdown 문서가 있는 폴더를 열어 주세요.")
                    } actions: {
                        Button("폴더 열기") { workspace.isImporterPresented = true }
                            .buttonStyle(.borderedProminent)
                        Button("저장소 복제") { isCloneShown = true }
                        Button("볼트 목록") { workspace.isVaultListPresented = true }
                            .accessibilityIdentifier("empty-vault-list")
                    }
                } else {
                    SidebarView()
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 260)
            .toolbar {
                ToolbarItemGroup {
                    // 볼트가 없으면 숨긴다. ⌘N은 앱 메뉴(LeafApp)에 있다.
                    if workspace.rootURL != nil {
                        Button("새 문서", systemImage: "square.and.pencil") { workspace.requestNewEntry(.document) }
                            .accessibilityIdentifier("new-document")
                    }
                    Button("설정", systemImage: connections.anyNeedsReconnect ? "gearshape.fill" : "gearshape") { isSettingsShown = true }
                        .accessibilityIdentifier("settings")
                    Button("저장소 복제", systemImage: "square.and.arrow.down") { isCloneShown = true }
                    Button("폴더 열기", systemImage: "folder.badge.plus") {
                        workspace.isImporterPresented = true
                    }
                }
            }
        } detail: {
            Group {
                if let url = workspace.selection {
                    DocumentView(fileURL: url)
                } else {
                    ContentUnavailableView("문서를 선택하세요", systemImage: "leaf")
                }
            }
            .toolbar {
                // iPhone은 툴바가 좁아 [편집/읽기]가 "더 보기" 메뉴로 밀리므로 이력 이동 버튼은 넓은 화면에서만 둔다.
                if sizeClass != .compact {
                    ToolbarItemGroup(placement: .navigation) {
                        Button("뒤로", systemImage: "chevron.backward") { workspace.goBack() }
                            .disabled(!workspace.canGoBack)
                        Button("앞으로", systemImage: "chevron.forward") { workspace.goForward() }
                            .disabled(!workspace.canGoForward)
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if workspace.canEditSelection {
                        Button(
                            workspace.isEditing ? "읽기" : "편집",
                            systemImage: workspace.isEditing ? "book" : "square.and.pencil"
                        ) { workspace.toggleEditing() }
                        .help(workspace.isEditing ? "읽기 모드로 전환 (⌘E)" : "편집 모드로 전환 (⌘E)")
                    }
                    if let file = workspace.selection, !ExportFormat.available(for: file).isEmpty {
                        ExportMenu(file: file)
                    }
                    if sizeClass != .compact {
                        if workspace.selection != nil {
                            Button("백링크", systemImage: "link") { workspace.isBacklinksPresented.toggle() }
                        }
                        if workspace.sync.isRepository {
                            Button(action: { workspace.isSyncPresented = true }) {
                                Label("동기화", systemImage: syncIcon)
                            }
                        }
                    }
                    Button("새로고침", systemImage: "arrow.clockwise") { workspace.reload() }
                        .disabled(workspace.rootURL == nil)
                }
                // iPhone 하단 탭: 홈 · 검색 · 백링크 · 동기화
                if sizeClass == .compact, workspace.rootURL != nil, !workspace.isEditing {
                    ToolbarItemGroup(placement: .bottomBar) {
                        tabButton("홈", systemImage: "house") {
                            if let home = workspace.homeURL { workspace.navigate(to: home) }
                            compactColumn = .detail
                        }
                        Spacer()
                        tabButton("검색", systemImage: "magnifyingglass") {
                            isSearchSheetShown = true
                        }
                        Spacer()
                        tabButton("백링크", systemImage: "link") { workspace.isBacklinksPresented.toggle() }
                        if workspace.sync.isRepository {
                            Spacer()
                            tabButton("동기화", systemImage: syncIcon, badge: workspace.sync.status?.changes.count ?? 0) { workspace.isSyncPresented = true }
                        }
                    }
                }
            }
        }
        .tint(LeafColor.accent)
        .overlay(alignment: .bottom) {
            if let toast = workspace.sync.toast {
                HStack(spacing: LeafSpace.md) {
                    Text(toast.message).font(.callout).foregroundStyle(LeafColor.fg)
                    Button("보기") {
                        workspace.sync.toast = nil
                        workspace.isSyncPresented = true
                    }
                }
                .padding(.horizontal, LeafSpace.lg)
                .padding(.vertical, LeafSpace.md)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 90)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toast.id) {
                    try? await Task.sleep(for: .seconds(6))
                    if workspace.sync.toast?.id == toast.id { workspace.sync.toast = nil }
                }
            }
        }
        .animation(.default, value: workspace.sync.toast)
        // 문서 이동 같은 짧은 알림
        .overlay(alignment: .bottom) {
            if let notice = workspace.notice, workspace.sync.toast == nil {
                Text(notice.message)
                    .font(.callout)
                    .foregroundStyle(LeafColor.fg)
                    .padding(.horizontal, LeafSpace.lg)
                    .padding(.vertical, LeafSpace.md)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 90)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: notice.id) {
                        try? await Task.sleep(for: .seconds(3))
                        if workspace.notice?.id == notice.id { workspace.notice = nil }
                    }
            }
        }
        .animation(.default, value: workspace.notice)
        // 내보내는 중 (렌더링·PDF 만들기에 1~2초 걸린다)
        .overlay {
            if let format = workspace.exportingFormat {
                ProgressView("\(format.shareTitle) 파일 만드는 중…")
                    .padding(LeafSpace.lg)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("export-progress")
            }
        }
        .sheet(item: $workspace.moveSourceRequest) { source in
            MoveFolderSheet(source: source).tint(LeafColor.accent)
        }
        .alert(
            "링크를 고칠까요?",
            isPresented: Binding(get: { workspace.pendingMove != nil }, set: { if !$0 { workspace.pendingMove = nil } }),
            presenting: workspace.pendingMove
        ) { plan in
            Button("옮기기") { workspace.performMove(plan, updateLinks: true) }
            Button("링크는 그대로") { workspace.performMove(plan, updateLinks: false) }
            Button("취소", role: .cancel) {}
        } message: { plan in
            Text("\(plan.documentCount)개 문서의 \(plan.linkCount)개 링크를 새 위치로 고칩니다.")
        }
        .sheet(item: $workspace.newEntryRequest) { request in
            NewEntrySheet(request: request).tint(LeafColor.accent)
        }
        .sheet(isPresented: $isCloneShown) { CloneView().tint(LeafColor.accent) }
        .sheet(isPresented: $workspace.isVaultListPresented) { VaultListView().tint(LeafColor.accent) }
        .sheet(isPresented: $isSettingsShown) { SettingsView().tint(LeafColor.accent) }
        .sheet(isPresented: $isSearchSheetShown) { SearchView().tint(LeafColor.accent) }
        .sheet(isPresented: $workspace.isSyncPresented) { SyncView().tint(LeafColor.accent) }
        // 넓은 화면(iPad, Mac)에서는 오른쪽 패널, 좁은 화면(iPhone)에서는 시트로 보인다.
        .inspector(isPresented: $workspace.isBacklinksPresented) {
            BacklinksView()
                .tint(LeafColor.accent)
                .inspectorColumnWidth(min: 260, ideal: 320, max: 440)
        }
        .onAppear { if workspace.selection != nil { compactColumn = .detail } }
        .onChange(of: workspace.selection) { _, new in
            if new != nil { compactColumn = .detail }
        }
        .alert(
            "새 문서를 만들까요?",
            isPresented: Binding(get: { workspace.newDocumentRequest != nil }, set: { if !$0 { workspace.newDocumentRequest = nil } }),
            presenting: workspace.newDocumentRequest
        ) { request in
            Button("만들기") { workspace.createDocument(request) }
            Button("취소", role: .cancel) {}
        } message: { request in
            Text("‘\(request.name)’ 문서가 아직 없습니다. 현재 문서와 같은 폴더에 만들고 편집기로 엽니다.")
        }
        // 백그라운드에서 돌아올 때 외부에서 바뀐 파일(다른 앱, Files 등)을 다시 읽고 받는다.
        // 실행 직후의 첫 활성화는 건너뛴다: 볼트를 열면서 이미 스캔·자동 받기를 시작했으므로 두 번 돌게 된다.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { wasInBackground = true }
            // 다른 기기에서 iCloud 키체인으로 추가·해제된 연결을 반영한다
            if phase == .active { connections.reload() }
            guard workspace.rootURL != nil else { return }
            if phase == .active, wasInBackground {
                wasInBackground = false
                if !workspace.isEditing { workspace.rescan() }
                workspace.sync.autoPull(reason: .activation)
            } else if phase == .background {
                workspace.sync.syncBeforeBackground()
            }
        }
        .fileImporter(isPresented: $workspace.isImporterPresented, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                workspace.switchVault(to: url)
            }
        }
        .alert(
            "Leaf",
            isPresented: Binding(get: { workspace.errorMessage != nil }, set: { if !$0 { workspace.errorMessage = nil } }),
            actions: { Button("확인", role: .cancel) {} },
            message: { Text(workspace.errorMessage ?? "") }
        )
    }
}

extension ContentView {
    fileprivate func tabButton(_ title: String, systemImage: String, badge: Int = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text(badge > 99 ? "99+" : "\(badge)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(LeafColor.onAccent)
                                .padding(.horizontal, 4)
                                .background(LeafColor.accent, in: Capsule())
                                .offset(x: 10, y: -6)
                        }
                    }
                Text(title).font(.system(size: 10))
            }
            .frame(minWidth: LeafSize.tapTarget, minHeight: LeafSize.tapTarget - 8)
        }
    }

    /// 변경사항이 있으면 채워진 아이콘으로 표시한다.
    fileprivate var syncIcon: String {
        let status = workspace.sync.status
        if status?.isClean == false { return "arrow.triangle.2.circlepath.circle.fill" }
        return "arrow.triangle.2.circlepath"
    }
}

extension Color {
    static let leafGreen = LeafColor.accent
}

/// 문서 보기 툴바의 "다른 형식으로 저장" 메뉴 (PDF · HTML · Markdown, 맨 아래 "공유…")
struct ExportMenu: View {
    @Environment(Workspace.self) private var workspace
    let file: URL

    var body: some View {
        Menu {
            ExportButtons(file: file)
        } label: {
            Label("다른 형식으로 저장", systemImage: "square.and.arrow.down.on.square")
        }
        .disabled(workspace.exportingFormat != nil)
        .accessibilityIdentifier("export-menu")
        .help("이 문서를 PDF · HTML · Markdown 파일로 저장")
    }
}

/// 저장 형식 버튼들과 "공유…" (툴바 메뉴와 사이드바 길게 누르기 메뉴가 함께 쓴다)
struct ExportButtons: View {
    @Environment(Workspace.self) private var workspace
    let file: URL

    var body: some View {
        let formats = ExportFormat.available(for: file)
        ForEach(formats) { format in
            Button(format.title, systemImage: format.systemImage) {
                workspace.export(file, as: format)
            }
            .accessibilityIdentifier("export-\(format.rawValue)")
        }
        Divider()
        Menu("공유…", systemImage: "square.and.arrow.up") {
            ForEach(formats) { format in
                Button(format.shareTitle, systemImage: format.systemImage) {
                    workspace.export(file, as: format, to: .share)
                }
                .accessibilityIdentifier("share-\(format.rawValue)")
            }
        }
        .accessibilityIdentifier("export-share")
    }
}
