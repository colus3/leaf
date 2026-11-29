import SwiftUI

struct DocumentView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.horizontalSizeClass) private var sizeClass
    let fileURL: URL

    var body: some View {
        #if DEBUG
        let _ = PerfTrace.mark("DocumentView.body")
        #endif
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
            // iPhone은 하단 탭이 떠 있으므로 웹뷰를 그 위에서 끝내 마지막 줄이 가려지지 않게 한다.
            .ignoresSafeArea(edges: sizeClass == .compact ? [] : .bottom)
        }
    }
}
