import SwiftUI

/// 볼트의 git 상태 확인, pull, commit + push, 인증 설정 화면.
struct SyncView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var token = ""
    @State private var loadedHost: String?
    @FocusState private var isTokenFocused: Bool

    var body: some View {
        let sync = workspace.sync
        NavigationStack {
            Form {
                if !sync.isRepository {
                    ContentUnavailableView(
                        "git 저장소가 아닙니다",
                        systemImage: "arrow.triangle.2.circlepath",
                        description: Text("원격 저장소를 복제해서 열면 동기화할 수 있습니다.")
                    )
                } else if let status = sync.status {
                    statusSection(status)
                    problemSection(sync)
                    changesSection(status)
                    commitSection(sync)
                    authSection(sync)
                    identitySection(sync)
                }
            }
            .navigationTitle("동기화")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .onAppear { sync.refresh() }
            .onChange(of: sync.remoteHost) { loadCredentials() }
            .onAppear { loadCredentials() }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    // MARK: - 섹션

    private func statusSection(_ status: GitStatus) -> some View {
        let sync = workspace.sync
        return Section("상태") {
            LabeledContent("브랜치", value: status.branch)
            if let remote = status.remoteURL {
                LabeledContent("원격") { Text(remote).font(.caption).lineLimit(1).truncationMode(.middle) }
            }
            if let ahead = status.ahead, let behind = status.behind {
                LabeledContent("원격과 비교", value: "↑\(ahead)  ↓\(behind)")
            }
            Button {
                sync.pull()
            } label: {
                Label("Pull (원격 변경 가져오기)", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
            .disabled(sync.isBusy)
            if let busy = sync.busyLabel {
                HStack { ProgressView(); Text(busy).foregroundStyle(.secondary) }
            }
            if let message = sync.lastMessage {
                Label(message, systemImage: sync.lastFailed ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(sync.lastFailed ? LeafColor.red : LeafColor.green)
                    .font(.callout)
                if sync.lastFailed, sync.problemKind == .authentication {
                    Button("토큰 다시 입력") { isTokenFocused = true }
                        .buttonStyle(.bordered)
                } else if sync.lastFailed, sync.problemKind == .network {
                    Button("다시 시도") { sync.pull() }
                        .buttonStyle(.bordered)
                        .disabled(sync.isBusy)
                }
            }
        }
    }

    @ViewBuilder
    private func problemSection(_ sync: SyncModel) -> some View {
        if !sync.problemFiles.isEmpty {
            let isConflict = sync.problemKind == .conflict
            Section {
                ForEach(sync.problemFiles, id: \.self) { path in
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(isConflict ? LeafColor.red : LeafColor.orange)
                        Text(path).font(.callout).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if let url = workspace.fileURL(forVaultPath: path) {
                            Button("열기") {
                                workspace.navigate(to: url)
                                dismiss()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text(isConflict ? "충돌 \(sync.problemFiles.count)개: 직접 해결해야 합니다." : "겹치는 파일 \(sync.problemFiles.count)개")
                    .foregroundStyle(isConflict ? LeafColor.red : LeafColor.orange)
            }
        }
    }

    private func changesSection(_ status: GitStatus) -> some View {
        Section("변경된 파일 (\(status.changes.count))") {
            if status.changes.isEmpty {
                Text("변경사항 없음").foregroundStyle(.secondary)
            }
            ForEach(status.changes) { change in
                HStack {
                    Text(change.kind.label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(color(change.kind).opacity(0.15), in: Capsule())
                        .foregroundStyle(color(change.kind))
                    Text(change.path).font(.callout).lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }

    private func commitSection(_ sync: SyncModel) -> some View {
        @Bindable var sync = sync
        return Section("커밋") {
            TextField(sync.defaultCommitMessage, text: $sync.commitMessage, axis: .vertical)
                .lineLimit(1...4)
            Button {
                sync.commitAndPush()
            } label: {
                Label("Commit + Push", systemImage: "arrow.up.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(sync.isBusy || ((sync.status?.isClean ?? true) && (sync.status?.ahead ?? 0) == 0))
            Button("Commit만") { sync.commitOnly() }
                .buttonStyle(.bordered)
                .disabled(sync.isBusy || (sync.status?.isClean ?? true))
        }
    }

    private func authSection(_ sync: SyncModel) -> some View {
        Section {
            TextField("사용자 이름", text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("Personal Access Token", text: $token)
                .focused($isTokenFocused)
                .textContentType(.password)
            Button("Keychain에 저장") {
                sync.saveCredentials(GitCredentials(username: username, token: token))
            }
            .disabled(sync.remoteHost == nil)
        } header: {
            Text("인증 (\(sync.remoteHost ?? "원격 없음"))")
        } footer: {
            Text("HTTPS + PAT 방식입니다. 토큰은 기기의 Keychain에만 저장됩니다.")
        }
    }

    private func identitySection(_ sync: SyncModel) -> some View {
        @Bindable var sync = sync
        return Section("커밋 작성자") {
            TextField("이름", text: $sync.authorName)
            TextField("이메일", text: $sync.authorEmail)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                #endif
        }
    }

    private func color(_ kind: GitFileChange.Kind) -> Color {
        switch kind {
        case .added: LeafColor.green
        case .modified: LeafColor.yellow
        case .deleted: LeafColor.orange
        case .conflicted: LeafColor.red
        }
    }

    private func loadCredentials() {
        let host = workspace.sync.remoteHost
        guard host != loadedHost else { return }
        loadedHost = host
        let saved = workspace.sync.credentials
        username = saved?.username ?? ""
        token = saved?.token ?? ""
    }
}
