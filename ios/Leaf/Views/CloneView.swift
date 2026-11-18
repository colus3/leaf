import SwiftUI

/// 원격 저장소를 복제해서 볼트로 연다. GitHub는 토큰 안내를 함께 보여준다.
struct CloneView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var urlString = ""
    @State private var username = ""
    @State private var token = ""
    @State private var isCloning = false
    @State private var errorMessage: String?
    @State private var errorKind: GitError.Kind?
    /// 주소를 https로 바꿨을 때 알려 주는 한 줄
    @State private var notice: String?
    @State private var lastNormalized = ""
    /// 사용자 이름 칸을 주소에서 자동으로 채웠는가 (직접 고치면 더 이상 덮어쓰지 않는다)
    @State private var autoUsername: String?
    @State private var useSavedToken = false
    @State private var savedHost: String?

    private var provider: GitRemote.ProviderInfo { GitRemote.provider(for: urlString) }
    private var isGitHub: Bool { provider.kind == .github }
    private var isRecognizable: Bool { GitRemote.isRecognizable(urlString) }
    private var showsInvalid: Bool { !urlString.trimmingCharacters(in: .whitespaces).isEmpty && !isRecognizable }

    var body: some View {
        NavigationStack {
            Form {
                addressSection
                if isRecognizable {
                    if isGitHub { githubAuthSection } else { genericAuthSection }
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red)
                        if errorKind == .authentication, isGitHub {
                            Button("GitHub 토큰 만들기 ↗") { openURL(GitRemote.githubTokenURL) }
                        }
                    }
                }
                if isCloning {
                    Section { HStack { ProgressView(); Text("복제 중…").foregroundStyle(.secondary) } }
                }
            }
            #if DEBUG
            // UI 테스트용: 환경변수로 사용자·토큰을 미리 채운다 (토큰을 타이핑 로그에 남기지 않기 위해).
            .onAppear {
                let env = ProcessInfo.processInfo.environment
                if let user = env["LEAF_TEST_USER"] { username = user; autoUsername = nil }
                if let token = env["LEAF_TEST_TOKEN"] { self.token = token }
            }
            #endif
            .navigationTitle("저장소 복제")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() }.disabled(isCloning) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("복제") { clone() }.disabled(isCloning || !canClone)
                }
            }
            .task(id: urlString) { await normalizeAfterPause() }
            .onChange(of: provider.host) { loadSavedToken() }
        }
        .interactiveDismissDisabled(isCloning)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    // MARK: - 섹션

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

    private var githubAuthSection: some View {
        Section {
            if useSavedToken {
                HStack {
                    Text("저장된 토큰을 사용합니다")
                    Spacer()
                    Button("바꾸기") { useSavedToken = false }
                }
            } else {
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
            }
        } header: {
            Text("GitHub 인증")
        } footer: {
            if !useSavedToken {
                Text("다른 사람의 저장소라면 본인 GitHub 사용자 이름을 넣으세요.\n🔒 토큰은 이 기기의 Keychain에만 저장되고, 문서나 git 설정에 기록되지 않습니다.")
            }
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
        } header: {
            Text("인증 (필요한 경우)")
        } footer: {
            Text("\(provider.host) 계정의 사용자 이름과 액세스 토큰을 입력하세요.\n🔒 입력한 정보는 이 기기의 Keychain에만 저장됩니다.")
        }
    }

    // MARK: - 동작

    /// GitHub는 토큰이 필수라 두 칸이 비면 복제할 수 없다. 저장된 토큰이 있으면 그것을 쓴다.
    private var canClone: Bool {
        guard isRecognizable else { return false }
        guard isGitHub else { return true }
        return useSavedToken || (!username.isEmpty && !token.isEmpty)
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

    private func loadSavedToken() {
        let host = provider.host
        guard !host.isEmpty, host != savedHost else { return }
        savedHost = host
        if let saved = GitKeychain.load(host: host), !saved.isEmpty {
            useSavedToken = true
            username = saved.username
            token = saved.token
        } else {
            useSavedToken = false
        }
    }

    private func clone() {
        isCloning = true
        errorMessage = nil
        errorKind = nil
        let credentials = GitCredentials(username: username, token: token)
        let address = GitRemote.normalize(urlString)
        let host = provider.host
        Task {
            do {
                let folder = try await SyncModel.clone(urlString: address, credentials: credentials)
                if !credentials.isEmpty, !host.isEmpty {
                    GitKeychain.save(credentials, host: host)
                }
                workspace.open(folder: folder)
                dismiss()
            } catch {
                let gitError = error as? GitError
                errorMessage = gitError?.message ?? error.localizedDescription
                errorKind = gitError?.kind
                // 인증 실패면 저장된 토큰 대신 새 토큰을 입력하게 한다.
                if gitError?.kind == .authentication { useSavedToken = false }
                isCloning = false
            }
        }
    }
}
