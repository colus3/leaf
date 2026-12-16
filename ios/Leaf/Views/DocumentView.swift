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
        case .office(let app):
            if QuickLookView.canPreview(fileURL) {
                QuickLookView(url: fileURL)
                    .id(workspace.reloadToken)
                    .safeAreaInset(edge: .top, spacing: 0) { openInBar(app.openTitle) }
            } else {
                unavailable(kind, openTitle: app.openTitle)
            }
        case .unsupported:
            unavailable(kind, openTitle: "다른 앱에서 열기")
        case .folder:
            unavailable(kind, openTitle: nil)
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

    /// 미리보기 위의 "Excel에서 열기" 줄
    private func openInBar(_ title: String) -> some View {
        HStack(spacing: LeafSpace.md) {
            OpenInAppButton(url: fileURL, title: title)
                .fixedSize()
            OpenInAppNote(compact: true)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, LeafSpace.lg)
        .padding(.vertical, LeafSpace.sm)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// 미리 볼 수 없는 파일: 이름과 (있으면) "다른 앱에서 열기" 버튼만 보여 준다.
    private func unavailable(_ kind: DocumentKind, openTitle: String?) -> some View {
        ContentUnavailableView {
            Label("미리 볼 수 없는 파일", systemImage: kind.systemImage)
        } description: {
            Text(fileURL.lastPathComponent)
        } actions: {
            if let openTitle {
                OpenInAppButton(url: fileURL, title: openTitle, prominent: true)
                OpenInAppNote()
                    .multilineTextAlignment(.center)
            }
        }
    }
}
