import SwiftUI

/// "이동…"을 눌렀을 때 대상 폴더를 고르는 시트. 볼트 루트와 모든 폴더를 들여쓰기로 보여 준다.
/// 지금 들어 있는 폴더와 (폴더를 옮길 때) 자기 자신·하위 폴더는 고를 수 없다.
struct MoveFolderSheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let source: MoveSource

    private struct Folder: Identifiable {
        let url: URL
        let name: String
        let depth: Int
        var id: URL { url }
    }

    var body: some View {
        NavigationStack {
            List {
                if let root = workspace.rootURL {
                    folderRow(Folder(url: root, name: root.lastPathComponent, depth: 0), isRoot: true)
                    ForEach(folders(in: workspace.tree, depth: 1)) { folder in
                        folderRow(folder, isRoot: false)
                    }
                }
            }
            .navigationTitle("‘\(source.url.lastPathComponent)’ 이동")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
            }
        }
    }

    private func folders(in nodes: [FileNode], depth: Int) -> [Folder] {
        nodes.flatMap { node -> [Folder] in
            guard node.isDirectory else { return [] }
            return [Folder(url: node.url, name: node.name, depth: depth)] + folders(in: node.children ?? [], depth: depth + 1)
        }
    }

    private func isDisabled(_ folder: URL) -> Bool {
        let path = folder.standardizedFileURL.path
        let src = source.url.standardizedFileURL.path
        if path == source.url.deletingLastPathComponent().standardizedFileURL.path { return true }
        if source.isDirectory, path == src || path.hasPrefix(src + "/") { return true }
        return false
    }

    private func folderRow(_ folder: Folder, isRoot: Bool) -> some View {
        let disabled = isDisabled(folder.url)
        return Button {
            dismiss()
            workspace.requestMove(source.url, to: folder.url)
        } label: {
            Label {
                Text(isRoot ? "\(folder.name) (볼트 루트)" : folder.name).lineLimit(1)
            } icon: {
                Image(systemName: isRoot ? "tray.full" : "folder")
                    .foregroundStyle(disabled ? LeafColor.muted : LeafColor.accent)
            }
            .padding(.leading, CGFloat(folder.depth) * LeafSpace.lg)
            .foregroundStyle(disabled ? LeafColor.muted : LeafColor.fg)
        }
        .disabled(disabled)
    }
}
