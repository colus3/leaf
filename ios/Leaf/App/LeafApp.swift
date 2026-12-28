import SwiftUI

@main
struct LeafApp: App {
    @State private var workspace = Workspace()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(workspace)
                .environment(ConnectionStore.shared)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("새 문서") { workspace.requestNewEntry(.document) }
                    .keyboardShortcut("n")
                    .disabled(workspace.rootURL == nil)
                Button("폴더 열기…") { workspace.isImporterPresented = true }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("저장") { workspace.requestSave() }
                    .keyboardShortcut("s")
                    .disabled(!workspace.isEditing)
            }
            CommandGroup(after: .textEditing) {
                Button(workspace.isEditing ? "읽기 모드" : "편집 모드") { workspace.toggleEditing() }
                    .keyboardShortcut("e")
                    .disabled(!workspace.canEditSelection)
                Button("미리보기 전환") { workspace.requestPreviewToggle() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(!workspace.canPreviewSelection)
            }
            CommandMenu("이동") {
                Button("뒤로") { workspace.goBack() }
                    .keyboardShortcut("[")
                    .disabled(!workspace.canGoBack)
                Button("앞으로") { workspace.goForward() }
                    .keyboardShortcut("]")
                    .disabled(!workspace.canGoForward)
                Divider()
                Button("새로고침") { workspace.reload() }
                    .keyboardShortcut("r")
            }
        }
    }
}
