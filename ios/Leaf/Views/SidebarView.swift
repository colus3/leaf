import SwiftUI

struct SidebarView: View {
    @Environment(Workspace.self) private var workspace
    @State private var query = ""

    var body: some View {
        List(selection: selection) {
            if query.isEmpty {
                OutlineGroup(workspace.tree, children: \.children) { node in
                    row(node)
                }
            } else {
                ForEach(searchResults) { node in
                    row(node, showPath: true)
                }
            }
        }
        .searchable(text: $query, placement: .sidebar, prompt: "파일 이름 검색")
        .navigationTitle(workspace.rootURL?.lastPathComponent ?? "Leaf")
        .overlay {
            if !query.isEmpty, searchResults.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    /// 폴더 선택은 무시하고, 파일 선택만 탐색으로 연결한다.
    private var selection: Binding<URL?> {
        Binding(
            get: { workspace.selection },
            set: { url in
                guard let url, !url.hasDirectoryPath else { return }
                workspace.navigate(to: url)
            }
        )
    }

    private var searchResults: [FileNode] {
        workspace.files.filter { $0.name.localizedStandardContains(query) }
    }

    private func row(_ node: FileNode, showPath: Bool = false) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(node.kind == .markdown ? node.url.deletingPathExtension().lastPathComponent : node.name)
                    .lineLimit(1)
                if showPath {
                    Text(workspace.relativePath(of: node.url.deletingLastPathComponent()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } icon: {
            Image(systemName: node.kind.systemImage)
                .foregroundStyle(node.isDirectory ? Color.accentColor : .secondary)
        }
        .foregroundStyle(node.kind.isViewable || node.isDirectory ? .primary : .secondary)
        .tag(node.url)
    }
}
