import SwiftUI

/// iPhone 하단 탭의 검색: 입력창에 자동 포커스가 가고 파일 이름·본문 결과를 보여준다.
struct SearchView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var contentHits: [SearchHit] = []
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                if !nameResults.isEmpty {
                    Section("파일 이름") {
                        ForEach(nameResults) { node in
                            resultRow(
                                url: node.url,
                                title: node.kind == .markdown ? node.url.deletingPathExtension().lastPathComponent : node.name,
                                subtitle: workspace.relativePath(of: node.url.deletingLastPathComponent()),
                                systemImage: node.kind.systemImage
                            )
                        }
                    }
                }
                if !contentHits.isEmpty {
                    Section("본문") {
                        ForEach(contentHits) { hit in
                            resultRow(
                                url: hit.url,
                                title: hit.url.deletingPathExtension().lastPathComponent,
                                subtitle: nil,
                                snippet: hit.snippet,
                                systemImage: "text.magnifyingglass"
                            )
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(LeafColor.bg)
            .overlay {
                if !query.isEmpty, nameResults.isEmpty, contentHits.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("검색")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "파일 이름·본문 검색")
            .searchFocused($isFocused)
            .onAppear { isFocused = true }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .task(id: query) {
                guard !query.isEmpty else { contentHits = []; return }
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                let texts = workspace.texts
                let needle = query
                contentHits = await Task.detached(priority: .userInitiated) {
                    VaultScanner.search(needle, texts: texts)
                }.value
            }
        }
    }

    private var nameResults: [FileNode] {
        guard !query.isEmpty else { return [] }
        return workspace.files.filter { $0.name.localizedStandardContains(query) }
    }

    private func resultRow(url: URL, title: String, subtitle: String?, snippet: String? = nil, systemImage: String) -> some View {
        Button {
            workspace.navigate(to: url)
            dismiss()
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(LeafColor.fg)
                    if let snippet {
                        Text(SidebarView.highlighted(snippet, query: query))
                            .font(.caption).foregroundStyle(LeafColor.muted).lineLimit(2)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(LeafColor.muted)
                    }
                }
            } icon: {
                Image(systemName: systemImage).foregroundStyle(LeafColor.muted)
            }
        }
    }
}
