import SwiftUI

/// 볼트 목록: 전환, 이름 바꾸기, 지우기(목록에서 제거), 저장소 복제, 폴더 열기.
/// 사이드바 맨 위 볼트 이름을 누르면 열린다.
struct VaultListView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(ConnectionStore.self) private var connections
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [VaultEntry] = []
    @State private var isLoaded = false
    @State private var isCloneShown = false
    @State private var isImporterShown = false
    @State private var errorMessage: String?

    // 이름 바꾸기
    @State private var renaming: VaultEntry?
    @State private var renameText = ""

    // 지우기
    @State private var removing: VaultEntry?
    @State private var removingWork: VaultPendingWork?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if isLoaded && entries.isEmpty {
                        Text("아직 볼트가 없습니다. 저장소를 복제하거나 폴더를 여세요.")
                            .foregroundStyle(LeafColor.muted)
                    }
                    ForEach(entries) { entry in
                        row(entry)
                    }
                } footer: {
                    if !entries.isEmpty {
                        Text("왼쪽으로 밀거나 길게 누르면 이름 바꾸기·지우기가 나옵니다. 폴더 열기로 연 볼트는 목록에서만 빠지고 파일은 그대로 남습니다.")
                    }
                }
                Section {
                    Button {
                        isCloneShown = true
                    } label: {
                        Label("저장소 복제", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("vaults-clone")
                    Button {
                        isImporterShown = true
                    } label: {
                        Label("폴더 열기", systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("vaults-open-folder")
                }
            }
            .navigationTitle("볼트")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .task { await load() }
            .sheet(isPresented: $isCloneShown) {
                CloneView(onCloned: { dismiss() }).tint(LeafColor.accent)
            }
            .fileImporter(isPresented: $isImporterShown, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    workspace.switchVault(to: url)
                    dismiss()
                }
            }
            .alert("볼트 이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { entry in
                TextField("이름", text: $renameText)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("바꾸기") { rename(entry) }
                Button("취소", role: .cancel) {}
            } message: { _ in
                Text("볼트 폴더 이름을 바꿉니다. 원격 저장소와 문서는 그대로입니다.")
            }
            .confirmationDialog(
                removing.map(removeTitle) ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil; removingWork = nil } }),
                titleVisibility: .visible,
                presenting: removing
            ) { entry in
                Button(entry.origin == .cloned ? "지우기" : "목록에서 제거", role: .destructive) { remove(entry) }
                Button("취소", role: .cancel) {}
            } message: { entry in
                Text(removeMessage(entry))
            }
            .alert(
                "Leaf",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
                actions: { Button("확인", role: .cancel) {} },
                message: { Text(errorMessage ?? "") }
            )
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    // MARK: - 행

    private func row(_ entry: VaultEntry) -> some View {
        let isCurrent = workspace.isCurrent(entry)
        let noAccount = entry.remoteURL != nil
            && connections.connection(forRemote: entry.remoteURL!, preferred: entry.connectionID) == nil
        return Button {
            workspace.switchVault(to: entry.url)
            dismiss()
        } label: {
            HStack(spacing: LeafSpace.md) {
                Image(systemName: entry.origin == .cloned ? "leaf" : "folder")
                    .foregroundStyle(LeafColor.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(isCurrent ? .body.weight(.semibold) : .body)
                        .foregroundStyle(LeafColor.fg)
                        .lineLimit(1)
                    HStack(spacing: LeafSpace.xs) {
                        Text(entry.remoteLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if noAccount {
                            Text("· 계정 없음").foregroundStyle(LeafColor.orange)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(LeafColor.muted)
                }
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(LeafColor.accent)
                        .accessibilityLabel("현재 볼트")
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("vault-\(entry.name)")
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { askRemove(entry) } label: {
                Label(entry.origin == .cloned ? "지우기" : "목록에서 제거", systemImage: entry.origin == .cloned ? "trash" : "minus.circle")
            }
            if entry.origin == .cloned {
                Button { askRename(entry) } label: { Label("이름 바꾸기", systemImage: "pencil") }
                    .tint(LeafColor.accent)
            }
        }
        .contextMenu {
            if entry.origin == .cloned {
                Button { askRename(entry) } label: { Label("이름 바꾸기", systemImage: "pencil") }
            }
            Button(role: .destructive) { askRemove(entry) } label: {
                Label(entry.origin == .cloned ? "지우기…" : "목록에서 제거", systemImage: entry.origin == .cloned ? "trash" : "minus.circle")
            }
        }
    }

    // MARK: - 동작

    private func load() async {
        let current = workspace.rootURL
        entries = await Task.detached(priority: .userInitiated) {
            let vaults = VaultLibrary.vaultsDirectory()
            var opened = VaultLibrary.rememberedFolders()
            // 지금 열린 볼트는 기억하지 않은 폴더(개발용 실행 인자 등)라도 보인다.
            if let current, !VaultLibrary.isCloned(current, vaultsDirectory: vaults),
               !opened.contains(where: { VaultLibrary.samePath($0, current) }) {
                opened.append(current)
            }
            return VaultLibrary.entries(cloned: VaultLibrary.clonedFolders(in: vaults), opened: opened)
        }.value
        isLoaded = true
    }

    private var clonedNames: [String] {
        entries.filter { $0.origin == .cloned }.map(\.name)
    }

    private func askRename(_ entry: VaultEntry) {
        renameText = entry.name
        renaming = entry
    }

    private func rename(_ entry: VaultEntry) {
        do {
            try workspace.renameVault(entry, to: renameText, existing: clonedNames)
        } catch {
            errorMessage = (error as? GitError)?.message ?? error.localizedDescription
        }
        Task { await load() }
    }

    private func askRemove(_ entry: VaultEntry) {
        removingWork = nil
        removing = entry
        guard entry.origin == .cloned else { return }
        Task {
            let work = await Task.detached(priority: .userInitiated) { VaultLibrary.pendingWork(at: entry.url) }.value
            if removing?.id == entry.id { removingWork = work }
        }
    }

    private func removeTitle(_ entry: VaultEntry) -> String {
        entry.origin == .cloned ? "‘\(entry.name)’ 볼트를 지울까요?" : "‘\(entry.name)’을 목록에서 제거할까요?"
    }

    private func removeMessage(_ entry: VaultEntry) -> String {
        guard entry.origin == .cloned else {
            return "목록에서만 빠집니다. 폴더와 파일은 지우지 않습니다."
        }
        var text = "이 기기의 볼트 폴더를 지웁니다. 원격 저장소는 그대로입니다."
        if let removingWork {
            if let warning = removingWork.warning { text += "\n\n⚠️ " + warning }
        } else {
            text += "\n\n(커밋하지 않은 변경을 확인하는 중…)"
        }
        return text
    }

    private func remove(_ entry: VaultEntry) {
        let next = entries.first { $0.id != entry.id }?.url
        do {
            try workspace.removeVault(entry, next: next)
        } catch {
            errorMessage = (error as? GitError)?.message ?? error.localizedDescription
        }
        removing = nil
        removingWork = nil
        Task { await load() }
    }
}
