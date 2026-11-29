import SwiftUI

/// 볼트의 git 상태 확인, pull, commit + push, 인증 설정 화면.
struct SyncView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var username = ""
    @State private var token = ""
    @State private var loadedHost: String?
    @FocusState private var isTokenFocused: Bool
    @State private var isAutoPushConfirmShown = false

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
                    autoSection(sync)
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
                sync.syncNow()
            } label: {
                Label("지금 동기화", systemImage: "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(sync.isBusy)
            Button {
                sync.pull()
            } label: {
                Label("Pull (원격 변경 가져오기)", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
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
                    if sync.remoteHost == "github.com" {
                        Button("GitHub 토큰 만들기 ↗") { openURL(GitRemote.githubTokenURL) }
                            .buttonStyle(.bordered)
                    }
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
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sync.isBusy || ((sync.status?.isClean ?? true) && (sync.status?.ahead ?? 0) == 0))
            Button { sync.commitOnly() } label: {
                Text("Commit만").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
                .disabled(sync.isBusy || (sync.status?.isClean ?? true))
        }
    }

    private func autoSection(_ sync: SyncModel) -> some View {
        @Bindable var sync = sync
        let pushBinding = Binding(
            get: { sync.auto.pushAfterSave },
            set: { newValue in
                if newValue { isAutoPushConfirmShown = true } else { sync.auto.pushAfterSave = false }
            }
        )
        return Section {
            Toggle(isOn: $sync.auto.pullOnActive) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("열 때와 돌아올 때 자동으로 받기")
                    Text("앱을 열거나 다시 돌아올 때 원격의 새 문서를 가져옵니다.").font(.caption).foregroundStyle(LeafColor.muted)
                }
            }
            Toggle(isOn: pushBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("저장 후 자동으로 올리기")
                    Text("저장하고 \(sync.auto.pushDelaySeconds)초 동안 더 수정하지 않으면 커밋하고 원격에 올립니다. 커밋 메시지는 자동으로 `Update …` 형식으로 만들어집니다.")
                        .font(.caption).foregroundStyle(LeafColor.muted)
                }
            }
            if sync.auto.pushAfterSave {
                Picker("올리기까지 대기", selection: $sync.auto.pushDelaySeconds) {
                    Text("10초").tag(10); Text("30초").tag(30); Text("1분").tag(60); Text("5분").tag(300)
                }
            }
            Toggle(isOn: $sync.auto.periodicPull) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("주기적으로 받기")
                    Text("앱이 켜져 있는 동안 \(sync.auto.periodicMinutes)분마다 새 문서를 가져옵니다.").font(.caption).foregroundStyle(LeafColor.muted)
                }
            }
            if sync.auto.periodicPull {
                Picker("간격", selection: $sync.auto.periodicMinutes) {
                    Text("5분").tag(5); Text("15분").tag(15); Text("30분").tag(30)
                }
            }
            if sync.isPaused {
                Label("충돌로 자동 동기화가 멈췄습니다. [지금 동기화]로 다시 시도하세요.", systemImage: "pause.circle")
                    .font(.callout).foregroundStyle(LeafColor.red)
            } else if let failure = sync.autoFailure {
                Label("자동 동기화를 멈췄습니다 — \(failure.title): \(failure.reason)", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(LeafColor.orange)
                if failure.kind == .authentication {
                    Text("아래 인증에 토큰(PAT)을 다시 저장하면 자동 동기화가 다시 시작됩니다.")
                        .font(.caption).foregroundStyle(LeafColor.muted)
                    Button("토큰 다시 입력") { isTokenFocused = true }
                        .buttonStyle(.bordered)
                }
                Button("다시 시도") { sync.retryAuto() }
                    .buttonStyle(.bordered)
                    .disabled(sync.isBusy || sync.isAutoRunning)
            } else if sync.isOffline {
                Label("오프라인입니다. 연결되면 다시 시도합니다.", systemImage: "wifi.slash")
                    .font(.callout).foregroundStyle(LeafColor.muted)
            }
        } header: {
            Text("자동 동기화")
        } footer: {
            Text("iOS는 앱이 닫혀 있을 때 동기화하지 않습니다. 앱을 열거나 돌아올 때와 앱이 켜져 있는 동안 동작합니다.")
        }
        .alert("저장 후 자동으로 올릴까요?", isPresented: $isAutoPushConfirmShown) {
            Button("취소", role: .cancel) {}
            Button("켜기") { sync.auto.pushAfterSave = true }
        } message: {
            Text("수정한 내용이 곧바로 원격 저장소에 올라갑니다. 문서를 쓰는 사람이 여럿이면 충돌이 생길 수 있습니다.")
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
