import SwiftUI

/// 연결 시트를 어디서부터 시작할지
enum ConnectStart: Hashable {
    /// 서비스 고르기부터
    case chooser
    /// 서비스 화면 (브라우저 승인 / 토큰 선택)
    case service(GitService, host: String?)
    /// 바로 브라우저 승인 (다시 연결)
    case device(GitService, host: String, clientID: String?)
    /// 바로 토큰 입력
    case token(GitService, host: String?, username: String?)

    /// 원격 호스트에 맞는 시작 화면 (동기화 화면의 "계정 연결")
    static func forHost(_ host: String) -> ConnectStart {
        guard let service = ServiceAuth.guessService(host: host) else { return .chooser }
        // 기본 호스트가 아니면(self-managed GitLab 등) 호스트를 넘겨 애플리케이션 ID 칸이 바로 보이게 한다
        let given: String? = ServiceAuth.isCustomHost(service, host: host.lowercased()) ? host.lowercased() : nil
        return ServiceAuth.supportsOAuth(service) ? .service(service, host: given) : .token(service, host: given, username: nil)
    }

    /// 기존 연결을 다시 연결
    static func reconnect(_ c: GitConnection) -> ConnectStart {
        c.method == .oauth
            ? .device(c.service, host: c.host, clientID: c.clientID)
            : .token(c.service, host: c.host, username: c.service == .bitbucket || c.service == .other ? c.login : nil)
    }
}

/// 설정 → 연결된 서비스 → [+ 연결] 시트.
/// GitHub·GitLab: 브라우저 승인(Device Flow) 또는 토큰. Bitbucket·기타: 토큰만.
struct ConnectServiceView: View {
    var start: ConnectStart = .chooser
    var onConnected: (GitConnection) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss

    @State private var path: [ConnectRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: ConnectRoute.self) { route in
                    switch route {
                    case .service(let s, let host): ServiceMethodView(service: s, initialHost: host, path: $path)
                    case .device(let s, let host, let clientID): DeviceFlowView(service: s, host: host, clientID: clientID, finish: finish, useToken: { pushToken(s, host) })
                    case .token(let s, let host, let user): TokenConnectView(service: s, initialHost: host, initialUsername: user, finish: finish)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    @ViewBuilder
    private var root: some View {
        switch start {
        case .chooser:
            ServiceChooserView { service in
                // Bitbucket·기타는 토큰만 되므로 바로 토큰 화면으로
                path.append(ServiceAuth.supportsOAuth(service) ? .service(service, host: nil) : .token(service, host: nil, username: nil))
            }
        case .service(let s, let host):
            ServiceMethodView(service: s, initialHost: host, path: $path)
        case .device(let s, let host, let clientID):
            DeviceFlowView(service: s, host: host, clientID: clientID, finish: finish, useToken: { pushToken(s, host) })
        case .token(let s, let host, let user):
            TokenConnectView(service: s, initialHost: host, initialUsername: user, finish: finish)
        }
    }

    private func pushToken(_ service: GitService, _ host: String?) {
        path.append(.token(service, host: host, username: nil))
    }

    private func finish(_ connection: GitConnection) {
        onConnected(connection)
        dismiss()
    }
}

/// 연결 시트 안의 화면 이동
enum ConnectRoute: Hashable {
    case service(GitService, host: String?)
    case device(GitService, host: String?, clientID: String?)
    case token(GitService, host: String?, username: String?)
}

// MARK: - 서비스 고르기

struct ServiceChooserView: View {
    var choose: (GitService) -> Void

    var body: some View {
        Form {
            Section {
                ForEach(GitService.allCases) { service in
                    Button { choose(service) } label: {
                        HStack {
                            Label(service.title, systemImage: service.systemImage)
                                .foregroundStyle(LeafColor.fg)
                            Spacer()
                            Text(subtitle(service)).font(.caption).foregroundStyle(LeafColor.muted)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(LeafColor.muted)
                        }
                    }
                    .accessibilityIdentifier("connect-\(service.rawValue)")
                }
            } footer: {
                Text("연결하면 계정의 저장소 목록에서 골라 복제하고, 그 계정으로 동기화합니다. 연결하지 않아도 폴더 열기와 공개 저장소 복제는 그대로 됩니다.")
            }
        }
        .navigationTitle("서비스 연결")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func subtitle(_ s: GitService) -> String {
        switch s {
        case .github: "브라우저 승인"
        case .gitlab: ServiceAuth.defaultClientID(.gitlab, host: "gitlab.com") == nil ? "토큰" : "브라우저 승인"
        case .bitbucket, .other: "토큰"
        }
    }
}

// MARK: - 서비스별 방법 고르기 (브라우저 / 토큰 / 고급)

struct ServiceMethodView: View {
    let service: GitService
    var initialHost: String?
    @Binding var path: [ConnectRoute]

    @Environment(ConnectionStore.self) private var store
    @State private var host = ""
    @State private var clientID = ""
    @State private var isServerShown = false

    private var effectiveHost: String { (try? ServiceAuth.normalizeHost(service, host)) ?? "" }
    /// self-managed GitLab · GitHub Enterprise 등 기본 호스트가 아닌 서버
    private var isCustomHost: Bool { ServiceAuth.isCustomHost(service, host: effectiveHost) }
    /// 입력칸을 비웠을 때 쓸 값 (같은 호스트의 기존 연결 → 기본값)
    private var fallbackClientID: String? {
        ServiceAuth.resolveClientID(service, host: effectiveHost, typed: nil, connections: store.connections)
    }
    /// 브라우저 승인에 쓸 client_id. 기본 호스트에서는 입력칸이 안 보이므로 입력값을 쓰지 않는다.
    private var resolvedClientID: String? {
        ServiceAuth.resolveClientID(service, host: effectiveHost, typed: isCustomHost ? clientID : nil, connections: store.connections)
    }
    private var canUseBrowser: Bool { ServiceAuth.supportsOAuth(service) && resolvedClientID != nil && !effectiveHost.isEmpty }

    var body: some View {
        Form {
            if ServiceAuth.supportsOAuth(service) {
                Section {
                    Button {
                        path.append(.device(service, host: effectiveHost, clientID: resolvedClientID))
                    } label: {
                        Label("브라우저로 연결", systemImage: "safari")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canUseBrowser)
                    .accessibilityIdentifier("connect-browser")
                } header: {
                    Text("권장")
                } footer: {
                    Text(browserFooter)
                }
            }
            Section {
                Button {
                    path.append(.token(service, host: isCustomHost ? effectiveHost : nil, username: nil))
                } label: {
                    Label("토큰으로 연결", systemImage: "key")
                }
                .accessibilityIdentifier("connect-token")
            } footer: {
                Text("개인 액세스 토큰(PAT)을 직접 만들어 붙여 넣습니다. 브라우저 승인이 안 되는 서버에서도 됩니다.")
            }
            if ServiceAuth.supportsOAuth(service) {
                Section {
                    DisclosureGroup(service == .github ? "다른 서버 (GitHub Enterprise)" : "다른 서버 (self-managed GitLab)", isExpanded: $isServerShown) {
                        TextField("호스트", text: $host, prompt: Text(service.defaultHost ?? ""))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .accessibilityIdentifier("connect-host")
                        if isCustomHost {
                            TextField("애플리케이션 ID (선택)", text: $clientID, prompt: Text(fallbackClientID ?? "애플리케이션 ID (선택)"))
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .accessibilityIdentifier("connect-client-id")
                        }
                    }
                } footer: {
                    if isServerShown && isCustomHost {
                        Text(clientIDHelp)
                    }
                }
            }
        }
        .navigationTitle(service.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if host.isEmpty, let initialHost, initialHost != service.defaultHost {
                host = initialHost
                isServerShown = true
            }
        }
    }

    private var browserFooter: String {
        if canUseBrowser {
            return service == .github
                ? (isCustomHost ? "\(effectiveHost)에서 앱을 승인합니다. 비밀번호나 토큰을 앱에 입력하지 않습니다."
                                : "GitHub에서 Leaf Wiki 앱을 승인합니다. 비밀번호나 토큰을 앱에 입력하지 않습니다.")
                : "\(effectiveHost)에서 Leaf를 승인합니다. GitLab 17.3 이상이 필요합니다."
        }
        if service == .gitlab, effectiveHost == "gitlab.com" {
            return "gitlab.com용 Leaf 앱이 아직 등록되지 않아 지금은 토큰으로 연결하세요. 회사 GitLab은 '다른 서버'에서 호스트와 애플리케이션 ID를 넣으면 브라우저로 연결할 수 있습니다."
        }
        return "\(effectiveHost)에 등록한 애플리케이션의 ID를 넣으면 브라우저로 연결할 수 있습니다. 없으면 토큰으로 연결하세요."
    }

    private var clientIDHelp: String {
        service == .github
            ? "GitHub Enterprise 설정 → Developer settings → GitHub Apps에서 Device Flow를 켜고 등록한 앱의 Client ID. 비우면 토큰으로 연결합니다."
            : "GitLab 설정 → 애플리케이션에서 '비공개' 해제, '장치 인증' 허용, scope read_api·read_repository·write_repository로 등록한 앱의 ID. 비우면 토큰으로 연결합니다."
    }
}

// MARK: - 브라우저 승인 (Device Flow)

struct DeviceFlowView: View {
    let service: GitService
    var host: String?
    var clientID: String?
    var finish: (GitConnection) -> Void
    var useToken: () -> Void

    @Environment(ConnectionStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var model: DeviceFlowModel?
    @State private var copied = false

    var body: some View {
        Form {
            switch model?.phase ?? .idle {
            case .idle, .requesting:
                Section { HStack { ProgressView(); Text("승인 코드를 받는 중…").foregroundStyle(.secondary) } }
            case .waiting(let code):
                waiting(code)
            case .finishing:
                Section { HStack { ProgressView(); Text("계정 정보를 읽는 중…").foregroundStyle(.secondary) } }
            case .connected(let c):
                Section { Label("\(c.title) 연결됨", systemImage: "checkmark.circle").foregroundStyle(LeafColor.green) }
            case .failed(let error):
                failed(error)
            }
        }
        .navigationTitle("\(service.title) 연결")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if model == nil {
                let m = DeviceFlowModel(store: store)
                model = m
                m.start(service: service, host: host, clientID: clientID)
            }
        }
        .onDisappear { model?.cancel() }
        .onChange(of: model?.phase) { _, phase in
            if case .connected(let c) = phase { finish(c) }
        }
    }

    private func waiting(_ code: DeviceCode) -> some View {
        Group {
            Section {
                VStack(spacing: LeafSpace.md) {
                    Text("아래 코드를 \(code.host)에 입력하세요")
                        .font(.callout)
                        .foregroundStyle(LeafColor.muted)
                    Text(code.userCode)
                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("device-user-code")
                    Button {
                        copied = true
                        if model?.copyAndOpen() != true, let url = code.browserURL { openURL(url) }
                    } label: {
                        Label("코드 복사하고 열기", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("device-copy-open")
                    if copied {
                        Text("코드를 복사했습니다. 열린 페이지의 입력 칸에 붙여 넣으세요.")
                            .font(.caption).foregroundStyle(LeafColor.muted)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, LeafSpace.sm)
            }
            Section {
                HStack(spacing: LeafSpace.sm) {
                    ProgressView()
                    Text("승인을 기다리는 중…").foregroundStyle(.secondary)
                    Spacer()
                    Text(timerInterval: Date()...Date(timeIntervalSince1970: TimeInterval(code.expiresAt)), countsDown: true)
                        .font(.caption.monospacedDigit()).foregroundStyle(LeafColor.muted)
                }
                if let url = code.browserURL {
                    Button("Safari에서 열기 ↗") {
                        UIPasteboardHelper.copy(code.userCode)
                        openURL(url)
                    }
                }
            } footer: {
                Text(service == .github
                     ? "GitHub에서 승인하면 자동으로 연결됩니다. 승인 화면에 Leaf Wiki 앱이 보입니다. 처음이면 이어서 저장소에 앱을 설치하라는 안내가 나올 수 있습니다."
                     : "승인하면 자동으로 연결됩니다.")
            }
        }
    }

    private func failed(_ error: ConnectError) -> some View {
        Section {
            Label(error.message, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red)
            Button("다시 시작") { model?.start(service: service, host: host, clientID: clientID) }
            if error.kind == .notConfigured || error.kind == .unsupported || error.kind == .api {
                Button("토큰으로 연결") { useToken() }
            }
        }
    }
}

/// 클립보드 복사 (iOS 전용 API 를 감싼다)
enum UIPasteboardHelper {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #endif
    }
}

// MARK: - 토큰으로 연결

struct TokenConnectView: View {
    let service: GitService
    var initialHost: String?
    var initialUsername: String?
    var finish: (GitConnection) -> Void

    @Environment(ConnectionStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var host = ""
    @State private var username = ""
    @State private var token = ""
    @State private var isConnecting = false
    @State private var errorMessage: String?

    private var needsHost: Bool { service == .other }
    private var needsUsername: Bool { service == .bitbucket || service == .other }
    private var resolvedHost: String { (try? ServiceAuth.normalizeHost(service, host)) ?? "" }

    var body: some View {
        Form {
            Section {
                if needsHost || (initialHost != nil && initialHost != service.defaultHost) || service == .github || service == .gitlab {
                    TextField("호스트", text: $host, prompt: Text(service.defaultHost ?? "git.example.com"))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                }
                if needsUsername {
                    TextField(service == .bitbucket ? "사용자 이름 (비우면 x-bitbucket-api-token-auth)" : "사용자 이름", text: $username)
                        .textContentType(.username)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                SecureField(service == .bitbucket ? "API token" : "Personal Access Token", text: $token)
                    .textContentType(.password)
                    .accessibilityIdentifier("token-field")
            } header: {
                Text("토큰")
            } footer: {
                Text("🔒 토큰은 Keychain에 저장됩니다. iCloud로 연결 공유가 켜져 있으면 같은 Apple ID의 기기에서도 쓸 수 있습니다. 문서나 git 설정에는 기록되지 않습니다.")
            }
            guide
            if let errorMessage {
                Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(LeafColor.red) }
            }
            Section {
                Button {
                    connect()
                } label: {
                    HStack {
                        Spacer()
                        if isConnecting { ProgressView() } else { Text("연결") }
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isConnecting || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || resolvedHost.isEmpty)
            }
        }
        .navigationTitle("토큰으로 연결")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if host.isEmpty, let initialHost, initialHost != service.defaultHost { host = initialHost }
            if username.isEmpty, let initialUsername { username = initialUsername }
        }
    }

    @ViewBuilder
    private var guide: some View {
        switch service {
        case .github:
            Section {
                VStack(alignment: .leading, spacing: LeafSpace.sm) {
                    Text("GitHub 비밀번호는 쓸 수 없고, 개인 액세스 토큰(PAT)이 필요합니다.").font(.callout)
                    if let url = ServiceAuth.tokenCreateURL(.github, host: resolvedHost.nilIfEmpty ?? "github.com") {
                        Button("토큰 만들기 ↗") { openURL(url) }.buttonStyle(.bordered)
                    }
                    Text("토큰을 만들 때 이렇게 설정하세요")
                        .font(.footnote.weight(.semibold))
                        .padding(.top, LeafSpace.xs)
                    Text("· Repository access: 필요한 저장소만 선택 (Only select repositories)\n· Permissions: Contents → Read and write\n· Expiration: 만료일 설정 (예: 90일)")
                        .font(.footnote)
                        .foregroundStyle(LeafColor.muted)
                }
            } header: { Text("GitHub 토큰 만들기") }
        case .gitlab:
            Section {
                VStack(alignment: .leading, spacing: LeafSpace.sm) {
                    Text("scope: read_api, read_repository, write_repository").font(.footnote).foregroundStyle(LeafColor.muted)
                    if let url = ServiceAuth.tokenCreateURL(.gitlab, host: resolvedHost.nilIfEmpty ?? "gitlab.com") {
                        Button("토큰 만들기 ↗") { openURL(url) }.buttonStyle(.bordered)
                    }
                }
            } header: { Text("GitLab 토큰 만들기") }
        case .bitbucket:
            Section {
                VStack(alignment: .leading, spacing: LeafSpace.sm) {
                    Text("Atlassian 계정에서 Bitbucket 범위(저장소 읽기·쓰기)의 API token을 만드세요. 사용자 이름을 비우면 Bitbucket이 안내하는 기본값을 씁니다.")
                        .font(.footnote).foregroundStyle(LeafColor.muted)
                    if let url = ServiceAuth.tokenCreateURL(.bitbucket, host: "bitbucket.org") {
                        Button("API token 만들기 ↗") { openURL(url) }.buttonStyle(.bordered)
                    }
                }
            } header: { Text("Bitbucket") } footer: { Text("Bitbucket은 저장소 목록을 지원하지 않습니다. 저장소는 주소로 추가하세요.") }
        case .other:
            Section {
                Text("git 서버 계정의 사용자 이름과 액세스 토큰(또는 비밀번호)을 넣으세요. 저장소는 주소로 추가합니다.")
                    .font(.footnote).foregroundStyle(LeafColor.muted)
            }
        }
    }

    private func connect() {
        isConnecting = true
        errorMessage = nil
        let service = service, host = resolvedHost, token = token, username = username
        Task {
            do {
                let result = try await ServiceAuth.connectWithToken(http: store.http, service: service, host: host, token: token, username: username)
                let connection = store.add(result)
                isConnecting = false
                finish(connection)
            } catch {
                errorMessage = (error as? ConnectError)?.message ?? error.localizedDescription
                isConnecting = false
            }
        }
    }
}
