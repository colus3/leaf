import SwiftUI

struct ContentView: View {
    @Environment(Workspace.self) private var workspace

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
                    }
                } else {
                    SidebarView()
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 260)
            .toolbar {
                ToolbarItem {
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
                    Button("새로고침", systemImage: "arrow.clockwise") { workspace.reload() }
                        .disabled(workspace.rootURL == nil)
                }
            }
        }
        .tint(.leafGreen)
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

extension Color {
    static let leafGreen = Color(red: 0.18, green: 0.49, blue: 0.29)
}
