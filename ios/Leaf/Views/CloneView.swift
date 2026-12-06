import SwiftUI

/// 원격 저장소를 복제해서 볼트로 연다.
/// - 연결된 계정이 있으면 그 계정의 저장소 목록에서 고른다.
/// - 주소를 직접 넣을 수도 있다. 주소의 호스트에 맞는 연결이 있으면 그 연결로, 없으면 토큰을 입력한다("토큰으로 연결" 경로).
struct CloneView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(ConnectionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// 복제한 볼트를 연 뒤 부른다 (볼트 목록에서 열었을 때 목록도 닫으려고)
    var onCloned: (() -> Void)? = nil
    @State private var urlString = ""
    @State private var username = ""
    @State private var token = ""
    @State private var isCloning = false
    /// 진행 표시·취소 (복제 중에만 있음)
    @State private var cloneProgress: CloneProgressModel?
    /// 같은 이름의 볼트가 있을 때 새 이름을 묻는다
    @State private var isNameAlertShown = false
    @State private var newName = ""
    @State private var pendingAddress = ""
    @State private var cancelledNotice = false
    @State private var errorMessage: String?
    @State private var errorKind: GitError.Kind?
    /// 주소를 https로 바꿨을 때 알려 주는 한 줄
    @State private var notice: String?
    @State private var lastNormalized = ""
    /// 사용자 이름 칸을 주소에서 자동으로 채웠는가 (직접 고치면 더 이상 덮어쓰지 않는다)
    @State private var autoUsername: String?

    // 연결
    /// 저장소 목록을 볼 계정
    @State private var listConnectionID: String?
    /// 복제에 쓸 연결 (목록에서 고르거나 메뉴로 바꾼 경우). nil 이면 주소에 맞는 연결을 자동으로 고른다.
    @State private var chosenConnectionID: String?
    /// 연결이 있어도 토큰을 직접 입력한다
    @State private var useManualToken = false
    @State private var repos: [RemoteRepo] = []
    @State private var reposLoading = false
    @State private var reposError: ConnectError?
    @State private var repoFilter = ""
    @State private var connectStart: ConnectStart?

    private var provider: GitRemote.ProviderInfo { GitRemote.provider(for: urlString) }
    private var isGitHub: Bool { provider.kind == .github }
    private var isRecognizable: Bool { GitRemote.isRecognizable(urlString) }
    private var showsInvalid: Bool { !urlString.trimmingCharacters(in: .whitespaces).isEmpty && !isRecognizable }

    /// 저장소 목록을 지원하는 연결
    private var listableConnections: [GitConnection] { store.connections.filter { ServiceAuth.supportsRepoList($0.service) } }
    private var listConnection: GitConnection? {
        listableConnections.first { $0.id == listConnectionID } ?? listableConnections.first
    }

    /// 주소에 쓸 연결 (core `connection_for_url` 규칙, 고른 연결이 있으면 그것이 우선)
    private var matchedConnection: GitConnection? {
        guard isRecognizable else { return nil }
        return store.connection(forRemote: GitRemote.normalize(urlString), preferred: chosenConnectionID)
    }
    private var activeConnection: GitConnection? { useManualToken ? nil : matchedConnection }
    private var sameHostConnections: [GitConnection] {
        guard let host = matchedConnection?.host else { return [] }
        return store.connections.filter { $0.host == host }
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionListSection
                addressSection
                if isRecognizable {
                    if let c = activeConnection {
                        connectionAuthSection(c)
                    } else if isGitHub {
                        githubAuthSection
                    } else {
                        genericAuthSection
                    }
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red)
                        if errorKind == .authentication {
                            if let c = activeConnection {
                                Button(c.method == .oauth ? "다시 연결" : "토큰 바꾸기") { connectStart = .reconnect(c) }
                                if c.service == .github, c.method == .oauth, let url = ServiceAuth.appInstallURL(.github) {
                                    Button("Leaf Wiki 앱에 이 저장소 추가 ↗") { openURL(url) }
                                }
                            } else if isGitHub {
                                Button("GitHub 토큰 만들기 ↗") { openURL(GitRemote.githubTokenURL) }
                            }
                        }
                    }
                }
                if isCloning, let cloneProgress {
                    progressSection(cloneProgress)
                } else if cancelledNotice {
                    Section { Text("복제를 취소했습니다.").foregroundStyle(LeafColor.muted) }
                }
            }
            #if DEBUG
            // UI 테스트용: 환경변수로 사용자·토큰을 미리 채운다 (토큰을 타이핑 로그에 남기지 않기 위해).
            .onAppear {
                let env = ProcessInfo.processInfo.environment
                if let user = env["LEAF_TEST_USER"] { username = user; autoUsername = nil }
                if let token = env["LEAF_TEST_TOKEN"] { self.token = token; useManualToken = true }
            }
            #endif
            .navigationTitle("저장소 복제")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // 복제 중에는 복제를 멈춘다 (만들다 만 폴더는 지운다).
                    Button("취소") { if isCloning { cloneProgress?.cancel() } else { dismiss() } }
                        .disabled(cloneProgress?.isCancelling == true)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("복제") { clone() }.disabled(isCloning || !canClone)
                }
            }
            .alert("같은 이름의 볼트가 있습니다", isPresented: $isNameAlertShown) {
                TextField("볼트 이름", text: $newName)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("새 이름으로 복제") { startClone(address: pendingAddress, name: newName) }
                Button("취소", role: .cancel) {}
            } message: {
                Text("‘\(VaultLibrary.defaultName(forRemote: pendingAddress))’ 볼트가 이미 있습니다. 다른 이름으로 복제합니다.")
            }
            .task(id: urlString) { await normalizeAfterPause() }
            .task(id: listConnection?.id) { await loadRepos() }
            .sheet(item: $connectStart) { start in
                ConnectServiceView(start: start) { connection in
                    workspace.sync.connectionsChanged()
                    if ServiceAuth.supportsRepoList(connection.service) { listConnectionID = connection.id }
                    errorMessage = nil
                    Task { await loadRepos() }
                }
                .tint(LeafColor.accent)
            }
        }
        .interactiveDismissDisabled(isCloning)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    // MARK: - 연결된 계정의 저장소 목록

    @ViewBuilder
    private var connectionListSection: some View {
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
                    emptyRepos(c)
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
                Text("내 저장소")
            } footer: {
                if c.service == .github, c.method == .oauth, !repos.isEmpty, let url = ServiceAuth.appInstallURL(.github) {
                    Text(LocalizedStringKey("Leaf Wiki 앱을 설치한 저장소만 보입니다. 목록에 없으면 [앱에 저장소 추가](" + url.absoluteString + ")하세요."))
                }
            }
        } else {
            Section {
                Button {
                    connectStart = .chooser
                } label: {
                    Label("계정 연결하기 (GitHub·GitLab…)", systemImage: "person.crop.circle.badge.plus")
                }
            } footer: {
                Text("연결하면 저장소 목록에서 골라 복제할 수 있습니다. 연결 없이 아래에 주소를 넣어도 됩니다.")
            }
        }
    }

    @ViewBuilder
    private func emptyRepos(_ c: GitConnection) -> some View {
        if c.service == .github, c.method == .oauth, let url = ServiceAuth.appInstallURL(.github) {
            VStack(alignment: .leading, spacing: LeafSpace.sm) {
                Text("Leaf가 볼 수 있는 저장소가 없습니다.").font(.callout.weight(.semibold))
                Text("Leaf는 GitHub App(Leaf Wiki)으로 연결하므로, 앱을 설치하고 문서 저장소를 골라 줘야 목록에 보입니다. 설치한 뒤 돌아와서 새로고침하세요.")
                    .font(.footnote).foregroundStyle(LeafColor.muted)
                Button("Leaf Wiki 앱 설치하기 ↗") { openURL(url) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("install-github-app")
            }
            .padding(.vertical, LeafSpace.xs)
            Button("새로고침") { Task { await loadRepos() } }
        } else {
            Text("저장소가 없습니다. 아래에 주소를 넣으세요.").foregroundStyle(.secondary)
            Button("새로고침") { Task { await loadRepos() } }
        }
    }

    private var filteredRepos: [RemoteRepo] {
        let q = repoFilter.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return repos }
        return repos.filter { $0.fullName.localizedCaseInsensitiveContains(q) || ($0.description?.localizedCaseInsensitiveContains(q) ?? false) }
    }

    private func repoRow(_ repo: RemoteRepo, connection c: GitConnection) -> some View {
        let selected = GitRemote.normalize(urlString) == GitRemote.normalize(repo.cloneURL)
        return Button {
            urlString = repo.cloneURL
            chosenConnectionID = c.id
            useManualToken = false
            errorMessage = nil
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

    // MARK: - 주소

    private var addressSection: some View {
        Section {
            TextField("https://github.com/사용자/저장소.git", text: $urlString)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
        } header: {
            Text("저장소 주소")
        } footer: {
            if showsInvalid {
                Text("저장소 주소를 알아볼 수 없습니다. 예: https://github.com/사용자/저장소.git")
                    .foregroundStyle(LeafColor.red)
            } else if let notice {
                Text(notice)
            }
        }
    }

    // MARK: - 인증

    private func connectionAuthSection(_ c: GitConnection) -> some View {
        Section {
            HStack {
                ConnectionRow(connection: c, needsReconnect: store.needsReconnect(c.id))
                if sameHostConnections.count > 1 {
                    Menu("바꾸기") {
                        ForEach(sameHostConnections) { other in
                            Button(other.title) { chosenConnectionID = other.id }
                        }
                    }
                }
            }
            Button("토큰 직접 입력") { useManualToken = true }
                .font(.callout)
        } header: {
            Text("인증")
        } footer: {
            Text("이 연결로 복제하고 동기화합니다.")
        }
    }

    private var githubAuthSection: some View {
        Section {
            VStack(alignment: .leading, spacing: LeafSpace.sm) {
                Text("GitHub 비밀번호는 쓸 수 없고, 개인 액세스 토큰(PAT)이 필요합니다.")
                    .font(.callout)
                Button("토큰 만들기 ↗") { openURL(GitRemote.githubTokenURL) }
                    .buttonStyle(.bordered)
                Text("토큰을 만들 때 이렇게 설정하세요")
                    .font(.footnote.weight(.semibold))
                    .padding(.top, LeafSpace.xs)
                Text("· Repository access: 이 저장소 하나만 선택 (Only select repositories)\n· Permissions: Contents → Read and write\n· Expiration: 만료일 설정 (예: 90일)")
                    .font(.footnote)
                    .foregroundStyle(LeafColor.muted)
            }
            TextField("GitHub 사용자 이름", text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("Personal Access Token", text: $token)
                .textContentType(.password)
            if !store.connections.contains(where: { $0.service == .github }) {
                Button("대신 GitHub 계정 연결하기 (브라우저 승인)") { connectStart = .service(.github, host: nil) }
                    .font(.callout)
            } else if useManualToken, matchedConnection != nil {
                Button("연결된 계정 사용") { useManualToken = false }.font(.callout)
            }
        } header: {
            Text("GitHub 인증")
        } footer: {
            Text("다른 사람의 저장소라면 본인 GitHub 사용자 이름을 넣으세요.\n🔒 토큰은 Keychain에 \"토큰 연결\"로 저장되고, 문서나 git 설정에 기록되지 않습니다.")
        }
    }

    private var genericAuthSection: some View {
        Section {
            TextField("사용자 이름", text: $username)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField("토큰 또는 비밀번호", text: $token)
            if useManualToken, matchedConnection != nil {
                Button("연결된 계정 사용") { useManualToken = false }.font(.callout)
            }
        } header: {
            Text("인증 (필요한 경우)")
        } footer: {
            Text("\(provider.host) 계정의 사용자 이름과 액세스 토큰을 입력하세요.\n🔒 입력한 정보는 Keychain에 \"토큰 연결\"로 저장됩니다.")
        }
    }

    // MARK: - 동작

    /// GitHub는 연결이나 토큰이 있어야 복제할 수 있다.
    private var canClone: Bool {
        guard isRecognizable else { return false }
        if let c = activeConnection { return !store.needsReconnect(c.id) }
        guard isGitHub else { return true }
        return !username.isEmpty && !token.isEmpty
    }

    /// 입력이 멈추면 주소를 https로 정리하고, 무엇을 바꿨는지 알린다.
    private func normalizeAfterPause() async {
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = GitRemote.normalize(trimmed)
        if normalized != urlString {
            let change = GitRemote.change(from: trimmed)
            urlString = normalized
            lastNormalized = normalized
            switch change {
            case .fromSSH: notice = "SSH 주소를 https 주소로 바꿨습니다. 토큰으로 인증합니다."
            case .fromBrowser: notice = "브라우저 주소를 저장소 주소로 바꿨습니다."
            default: break
            }
        } else if normalized != lastNormalized {
            // 사용자가 새로 입력했으므로 이전 안내는 지운다.
            notice = nil
            lastNormalized = ""
        }
        fillUsernameHint()
    }

    private func fillUsernameHint() {
        guard isGitHub, let hint = provider.usernameHint else { return }
        if username.isEmpty || username == autoUsername {
            username = hint
            autoUsername = hint
        }
    }

    // MARK: - 진행 표시

    private func progressSection(_ model: CloneProgressModel) -> some View {
        Section {
            VStack(alignment: .leading, spacing: LeafSpace.sm) {
                if let fraction = model.phase.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
                Text(model.isCancelling ? "취소하는 중…" : model.phase.text)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("clone-progress")
            }
            Button("복제 취소", role: .destructive) { model.cancel() }
                .disabled(model.isCancelling)
        } header: {
            Text("복제 중")
        }
    }

    // MARK: - 복제

    /// 같은 이름의 볼트가 이미 있으면 바로 `-2`를 붙이지 않고 새 이름을 묻는다.
    private func clone() {
        let address = GitRemote.normalize(urlString)
        let name = VaultLibrary.defaultName(forRemote: address)
        let existing = VaultLibrary.clonedFolders(in: VaultLibrary.vaultsDirectory()).map(\.lastPathComponent)
        if VaultLibrary.nameProblem(name, existing: existing) != nil {
            pendingAddress = address
            newName = VaultLibrary.nextAvailableName(name, existing: existing)
            isNameAlertShown = true
            return
        }
        startClone(address: address, name: name)
    }

    private func startClone(address: String, name: String) {
        let existing = VaultLibrary.clonedFolders(in: VaultLibrary.vaultsDirectory()).map(\.lastPathComponent)
        if let problem = VaultLibrary.nameProblem(name, existing: existing) {
            errorMessage = problem
            errorKind = nil
            return
        }
        isCloning = true
        cancelledNotice = false
        errorMessage = nil
        errorKind = nil
        let progressModel = CloneProgressModel()
        cloneProgress = progressModel
        let progress: GitProgress = progressModel.progress
        let host = provider.host
        let connection = activeConnection
        let typed = GitCredentials(username: username, token: token)
        Task {
            do {
                let credentials: GitCredentials
                if let connection {
                    do {
                        credentials = ServiceAuth.credentials(connection, try await store.validTokens(for: connection.id))
                    } catch let error as ConnectError {
                        throw error.gitError
                    }
                } else {
                    credentials = typed
                }
                try Task.checkCancellation()
                if progress.isCancelled { throw GitError.cancelled }
                let folder = try await SyncModel.clone(urlString: address, name: name, credentials: credentials, progress: progress)
                // 이 저장소에 쓸 연결을 기억한다 (같은 호스트에 계정이 여럿일 때 동기화가 같은 계정을 쓰도록)
                var usedID = connection?.id
                if connection == nil, !typed.isEmpty, !host.isEmpty {
                    usedID = await saveTokenConnection(host: host, credentials: typed)
                }
                if let usedID { try? LeafGit.setRepoConnection(at: folder, id: usedID) }
                workspace.open(folder: folder)
                cloneProgress = nil
                dismiss()
                onCloned?()
            } catch {
                let gitError = error as? GitError
                cloneProgress = nil
                isCloning = false
                if gitError?.kind == .cancelled {
                    cancelledNotice = true
                    return
                }
                errorMessage = gitError?.message ?? error.localizedDescription
                errorKind = gitError?.kind
            }
        }
    }

    /// 직접 입력한 토큰을 "토큰 연결"로 저장한다. GitHub/GitLab 은 API 로 계정 이름을 확인하고, 안 되면 입력한 이름으로 만든다.
    private func saveTokenConnection(host: String, credentials: GitCredentials) async -> String {
        let service = GitService.forHost(host) ?? .other
        if service == .github || service == .gitlab,
           let result = try? await ServiceAuth.connectWithToken(http: store.http, service: service, host: host, token: credentials.token) {
            var r = result
            // 사용자가 입력한 git 사용자명이 있으면 그대로 쓴다 (전과 같은 동작)
            if !credentials.username.isEmpty { r.connection.gitUsername = credentials.username }
            return store.add(r).id
        }
        let c = ServiceAuth.offlineTokenConnection(service: service, host: host, username: credentials.username)
        return store.add(ConnectResult(connection: c, tokens: GitTokenSet(accessToken: credentials.token))).id
    }
}

/// 복제 진행 상황을 화면에 보이는 모델. libgit2 콜백(작업 스레드)은 `GitProgress`가 걸러서 넘긴다.
@MainActor
@Observable
final class CloneProgressModel {
    private(set) var phase: GitProgress.Phase = .connecting
    private(set) var isCancelling = false
    @ObservationIgnored private(set) var progress: GitProgress!

    init() {
        progress = GitProgress { [weak self] phase in
            Task { @MainActor in self?.phase = phase }
        }
    }

    func cancel() {
        isCancelling = true
        progress.cancel()
    }
}
