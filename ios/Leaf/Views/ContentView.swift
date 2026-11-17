import SwiftUI

struct ContentView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.scenePhase) private var scenePhase
    @State private var isCloneShown = false
    @State private var isBacklinksShown = false

    var body: some View {
        @Bindable var workspace = workspace

        NavigationSplitView {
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
                    }
                } else {
                    SidebarView()
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 260)
            .toolbar {
                ToolbarItemGroup {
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
                ToolbarItemGroup(placement: .navigation) {
                    Button("뒤로", systemImage: "chevron.backward") { workspace.goBack() }
                        .disabled(!workspace.canGoBack)
                    Button("앞으로", systemImage: "chevron.forward") { workspace.goForward() }
                        .disabled(!workspace.canGoForward)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if workspace.canEditSelection {
                        Button(
                            workspace.isEditing ? "읽기" : "편집",
                            systemImage: workspace.isEditing ? "book" : "square.and.pencil"
                        ) { workspace.toggleEditing() }
                        .help(workspace.isEditing ? "읽기 모드로 전환 (⌘E)" : "편집 모드로 전환 (⌘E)")
                    }
                    if workspace.selection != nil {
                        Button("백링크", systemImage: "link") { isBacklinksShown = true }
                    }
                    if workspace.sync.isRepository {
                        Button(action: { workspace.isSyncPresented = true }) {
                            Label("동기화", systemImage: syncIcon)
                        }
                    }
                    Button("새로고침", systemImage: "arrow.clockwise") { workspace.reload() }
                        .disabled(workspace.rootURL == nil)
                }
            }
        }
        .tint(LeafColor.accent)
        .sheet(isPresented: $isCloneShown) { CloneView() }
        .sheet(isPresented: $workspace.isSyncPresented) { SyncView() }
        // 넓은 화면(iPad, Mac)에서는 오른쪽 패널, 좁은 화면(iPhone)에서는 시트로 보인다.
        .inspector(isPresented: $isBacklinksShown) {
            BacklinksView()
                .inspectorColumnWidth(min: 260, ideal: 320, max: 440)
        }
        // 앱으로 돌아올 때 외부에서 바뀐 파일(다른 앱, Files 등)을 다시 읽는다.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, workspace.rootURL != nil, !workspace.isEditing { workspace.rescan() }
        }
        .fileImporter(isPresented: $workspace.isImporterPresented, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                workspace.open(folder: url)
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
