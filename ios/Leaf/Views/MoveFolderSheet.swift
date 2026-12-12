import SwiftUI

/// 폴더를 고르는 시트. 볼트 루트와 모든 폴더를 들여쓰기로 보여 준다.
///  - "이동…": 지금 들어 있는 폴더와 (폴더를 옮길 때) 자기 자신·하위 폴더는 고를 수 없다.
///  - 새 문서 위치 고르기: `init(title:current:onPick:)`. 지금 위치에 체크 표시를 한다.
struct MoveFolderSheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    private let title: String
    private let source: MoveSource?
    private let current: URL?
    private let onPick: ((URL) -> Void)?

    init(source: MoveSource) {
        self.title = "‘\(source.url.lastPathComponent)’ 이동"
        self.source = source
        self.current = nil
        self.onPick = nil
    }

    init(title: String, current: URL?, onPick: @escaping (URL) -> Void) {
        self.title = title
        self.source = nil
        self.current = current
        self.onPick = onPick
    }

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
            .navigationTitle(title)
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
        guard let source else { return false }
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
            if let onPick {
                onPick(folder.url)
            } else if let source {
                workspace.requestMove(source.url, to: folder.url)
            }
        } label: {
            Label {
                HStack {
                    Text(isRoot ? "\(folder.name) (볼트 루트)" : folder.name).lineLimit(1)
                    if let current, current.standardizedFileURL.path == folder.url.standardizedFileURL.path {
                        Spacer()
                        Image(systemName: "checkmark").foregroundStyle(LeafColor.accent)
                    }
                }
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
