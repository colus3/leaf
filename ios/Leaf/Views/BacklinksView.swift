import SwiftUI

/// 현재 문서를 링크한 문서 목록.
struct BacklinksView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if links.isEmpty {
                    ContentUnavailableView("백링크 없음", systemImage: "link", description: Text("이 문서를 링크한 문서가 없습니다."))
                }
                ForEach(links) { link in
                    Button {
                        workspace.navigate(to: link.source)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.source.deletingPathExtension().lastPathComponent).font(.headline).foregroundStyle(LeafColor.fg)
                            Text(workspace.relativePath(of: link.source)).font(.caption).foregroundStyle(LeafColor.muted)
                            Text(link.context).font(.callout).foregroundStyle(LeafColor.muted).lineLimit(2)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .scrollContentBackground(.hidden)
            .background(LeafColor.bg)
            .navigationTitle("백링크 (\(links.count))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 360)
        #endif
    }

    private var links: [Backlink] {
        guard let url = workspace.selection else { return [] }
        return workspace.backlinks[url.standardizedFileURL] ?? workspace.backlinks[url] ?? []
    }
}
