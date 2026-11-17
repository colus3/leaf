import SwiftUI

struct DocumentView: View {
    @Environment(Workspace.self) private var workspace
    let fileURL: URL

    var body: some View {
        content
            .navigationTitle(fileURL.deletingPathExtension().lastPathComponent)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(macOS)
            .navigationSubtitle(workspace.relativePath(of: fileURL.deletingLastPathComponent()))
            #endif
    }

    @ViewBuilder
    private var content: some View {
        let kind = DocumentKind(url: fileURL)
        if workspace.isEditing, DocumentKind.isEditable(kind) {
            TextEditorView(fileURL: fileURL)
                .id(fileURL)
        } else {
            viewer(kind)
        }
    }

    @ViewBuilder
    private func viewer(_ kind: DocumentKind) -> some View {
        switch kind {
        case .pdf:
            PDFKitView(url: fileURL)
                .id(workspace.reloadToken)
        case .folder, .unsupported:
            ContentUnavailableView(
                "미리 볼 수 없는 파일",
                systemImage: kind.systemImage,
                description: Text(fileURL.lastPathComponent)
            )
        default:
            LeafWebView(
                workspace: workspace,
                url: workspace.webURL(for: fileURL, fragment: workspace.fragment),
                reloadToken: workspace.reloadToken
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }
}
