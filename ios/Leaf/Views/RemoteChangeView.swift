import SwiftUI

/// 동기화 화면 → 원격 주소 바꾸기.
/// 주소를 넣거나 연결된 계정의 저장소 목록에서 고른다. 바꾸기 전에 새 주소에서 받아 보고(origin 은 그대로),
/// 지금 기록과 공통 조상이 없으면 경고한다. 바꾸면 origin 주소와 `leaf.connection` 을 갱신하고 받아서 확인한다.
struct RemoteChangeView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(ConnectionStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var urlString = ""
    @State private var didLoadCurrent = false
    /// 저장소 목록에서 고른 경우 그 계정
    @State private var chosenConnectionID: String?
    @State private var listConnectionID: String?
    @State private var repos: [RemoteRepo] = []
    @State private var reposLoading = false
    @State private var reposError: ConnectError?
    @State private var repoFilter = ""

    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var errorKind: GitError.Kind?
    /// 주소는 바꿨는데 그 뒤 받기가 실패했는가
    @State private var appliedButFailed = false
    @State private var isUnrelatedAlertShown = false
    @State private var connectStart: ConnectStart?

    private var current: String? { workspace.sync.status?.remoteURL }
    private var address: String { GitRemote.normalize(urlString) }
    private var isRecognizable: Bool { GitRemote.isRecognizable(urlString) }
    private var isSame: Bool { current.map { GitRemote.normalize($0) == address } ?? false }
    private var matched: GitConnection? {
        guard isRecognizable else { return nil }
        return workspace.sync.connectionForNewRemote(address, preferred: chosenConnectionID)
    }
    private var listableConnections: [GitConnection] { store.connections.filter { ServiceAuth.supportsRepoList($0.service) } }
    private var listConnection: GitConnection? {
        listableConnections.first { $0.id == listConnectionID } ?? listableConnections.first
    }

    var body: some View {
        Form {
            Section {
                if let current {
                    LabeledContent("지금") {
                        Text(current).font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                }
                TextField("https://gitlab.example.com/그룹/저장소.git", text: $urlString)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onChange(of: urlString) { errorMessage = nil }
                    .accessibilityIdentifier("remote-url")
            } header: {
                Text("새 원격 주소")
            } footer: {
                if !urlString.trimmingCharacters(in: .whitespaces).isEmpty && !isRecognizable {
                    Text("저장소 주소를 알아볼 수 없습니다.").foregroundStyle(LeafColor.red)
                } else if isRecognizable {
                    if let matched {
                        Text("이 주소는 \(matched.title) 연결로 받습니다.")
                    } else {
                        Text("이 주소(\(GitRemote.provider(for: address).host))에 맞는 계정이 없습니다. 공개 저장소만 받을 수 있습니다.")
                    }
                }
            }

            repoListSection

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red)
                    if errorKind == .authentication {
                        let host = GitRemote.provider(for: address).host
                        if let c = matched {
                            Button(c.method == .oauth ? "다시 연결" : "토큰 바꾸기") { connectStart = .reconnect(c) }
                        } else if !host.isEmpty {
                            Button("계정 연결") { connectStart = .forHost(host) }
                            Button("토큰으로 연결") { connectStart = .token(ServiceAuth.guessService(host: host) ?? .other, host: host, username: nil) }
                        }
                    }
                } footer: {
                    Text(appliedButFailed ? "원격 주소는 바꿨습니다. 문제를 고친 뒤 동기화하세요." : "원격 주소는 바뀌지 않았습니다.")
                }
            }
            if isWorking, let busy = workspace.sync.busyLabel {
                Section { HStack { ProgressView(); Text(busy).foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("원격 주소 바꾸기")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("바꾸기") { Task { await check() } }
                    .disabled(isWorking || !isRecognizable || isSame || workspace.sync.isBusy)
                    .accessibilityIdentifier("remote-apply")
            }
        }
        .onAppear {
            guard !didLoadCurrent else { return }
            didLoadCurrent = true
            urlString = current ?? ""
        }
        .task(id: listConnection?.id) { await loadRepos() }
        .alert("기록이 이어지지 않는 저장소입니다", isPresented: $isUnrelatedAlertShown) {
            Button("그래도 바꾸기", role: .destructive) { Task { await apply() } }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이 볼트의 기록과 새 원격의 기록에 공통 조상이 없습니다. 다른 저장소일 수 있습니다. 바꾸면 다음 동기화에서 받지 못하거나 두 기록이 통째로 합쳐질 수 있습니다.")
        }
        .sheet(item: $connectStart) { start in
            ConnectServiceView(start: start) { _ in
                workspace.sync.connectionsChanged()
                errorMessage = nil
            }
            .tint(LeafColor.accent)
        }
    }

    // MARK: - 연결된 계정의 저장소 목록

    @ViewBuilder
    private var repoListSection: some View {
        if let c = listConnection {
            Section {
                if listableConnections.count > 1 {
                    Picker("계정", selection: Binding(get: { c.id }, set: { listConnectionID = $0 })) {
                        ForEach(listableConnections) { Text($0.title).tag($0.id) }
                    }
                }
                if store.needsReconnect(c.id) || reposError?.kind == .reconnectRequired {
                    Label("\(c.title) 연결이 만료되었습니다.", systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.orange)
                    Button("다시 연결") { connectStart = .reconnect(c) }
                } else if reposLoading && repos.isEmpty {
                    HStack { ProgressView(); Text("저장소 목록을 읽는 중…").foregroundStyle(.secondary) }
                } else if let reposError {
                    Label(reposError.message, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red)
                    Button("다시 시도") { Task { await loadRepos() } }
                } else if repos.isEmpty {
                    Text("저장소가 없습니다. 위에 주소를 넣으세요.").foregroundStyle(.secondary)
                } else {
                    if repos.count > 8 {
                        TextField("저장소 검색", text: $repoFilter)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    let shown = filteredRepos
                    ForEach(shown.prefix(100)) { repo in repoRow(repo, connection: c) }
                    if shown.count > 100 {
                        Text("\(shown.count - 100)개 더 있습니다. 검색으로 찾으세요.").font(.caption).foregroundStyle(LeafColor.muted)
                    }
                }
            } header: {
                Text("내 저장소에서 고르기")
            }
        }
    }

    private var filteredRepos: [RemoteRepo] {
        let q = repoFilter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return repos }
        return repos.filter { $0.fullName.localizedCaseInsensitiveContains(q) || ($0.description?.localizedCaseInsensitiveContains(q) ?? false) }
    }

    private func repoRow(_ repo: RemoteRepo, connection c: GitConnection) -> some View {
        let selected = address == GitRemote.normalize(repo.cloneURL)
        return Button {
            urlString = repo.cloneURL
            chosenConnectionID = c.id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: LeafSpace.xs) {
                        Text(repo.fullName).foregroundStyle(LeafColor.fg).lineLimit(1)
                        if repo.isPrivate { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(LeafColor.muted) }
                    }
                    if let d = repo.description {
                        Text(d).font(.caption).foregroundStyle(LeafColor.muted).lineLimit(1)
                    }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(LeafColor.accent) }
            }
        }
    }

    private func loadRepos() async {
        guard let c = listConnection, !store.needsReconnect(c.id) else {
            repos = []
            return
        }
        reposLoading = true
        reposError = nil
        do {
            repos = try await store.repositories(for: c.id)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            reposError = (error as? ConnectError) ?? ConnectError(.network, error.localizedDescription)
            repos = []
        }
        reposLoading = false
    }

    // MARK: - 바꾸기

    /// 새 주소에서 받아 보고, 공통 조상이 없으면 묻고, 있으면 바로 바꾼다.
    private func check() async {
        isWorking = true
        errorMessage = nil
        errorKind = nil
        appliedButFailed = false
        do {
            let probe = try await workspace.sync.probeRemote(address, preferred: chosenConnectionID)
            if probe.sharesHistory == false {
                isWorking = false
                isUnrelatedAlertShown = true
                return
            }
            await apply()
        } catch {
            fail(error, applied: false)
        }
    }

    private func apply() async {
        isWorking = true
        do {
            try await workspace.sync.applyRemote(address, preferred: chosenConnectionID)
            isWorking = false
            dismiss()
        } catch {
            fail(error, applied: true)
        }
    }

    private func fail(_ error: Error, applied: Bool) {
        isWorking = false
        appliedButFailed = applied
        let gitError = error as? GitError
        errorMessage = gitError?.message ?? error.localizedDescription
        errorKind = gitError?.kind
    }
}
