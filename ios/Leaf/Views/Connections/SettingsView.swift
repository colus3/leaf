import SwiftUI

/// 설정: 연결된 서비스, iCloud 공유, 표시.
struct SettingsView: View {
    @Environment(ConnectionStore.self) private var store
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var connectStart: ConnectStart?
    @AppStorage(Workspace.treeTitlesKey) private var treeTitles = false

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Form {
                Section {
                    ForEach(store.records) { record in
                        NavigationLink {
                            ConnectionDetailView(connection: record.connection)
                        } label: {
                            ConnectionRow(connection: record.connection, needsReconnect: store.needsReconnect(record.id))
                        }
                    }
                    Button {
                        connectStart = .chooser
                    } label: {
                        Label("서비스 연결", systemImage: "plus")
                    }
                    .accessibilityIdentifier("settings-add-connection")
                } header: {
                    Text("연결된 서비스")
                } footer: {
                    Text("GitHub·GitLab 계정을 연결하면 저장소 목록에서 골라 복제하고 그 계정으로 동기화합니다. 연결하지 않아도 폴더 열기와 공개 저장소 복제는 그대로 됩니다.")
                }
                Section {
                    Toggle("iCloud로 연결 공유", isOn: $store.shareViaICloud)
                } footer: {
                    Text("켜 두면 연결이 iCloud 키체인으로 같은 Apple ID의 iPhone·iPad에 옮겨 가서 한 번만 연결하면 됩니다(설정 → Apple ID → iCloud → 암호 및 키체인이 켜져 있어야 합니다). 한 기기에서 연결을 해제하면 모든 기기에서 해제됩니다. 끄면 연결이 이 기기에만 남고 다른 기기에서는 사라집니다.")
                }
                Section {
                    Picker("사이드바 트리에 표시할 이름", selection: $treeTitles) {
                        Text("파일명").tag(false)
                        Text("문서 제목").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings-tree-titles")
                } header: {
                    Text("표시")
                } footer: {
                    Text("문서 제목은 frontmatter의 title, 없으면 첫 번째 # 제목입니다. 제목이 없는 문서와 markdown이 아닌 파일은 파일명으로 보입니다.")
                }
            }
            .navigationTitle("설정")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } }
            }
            .onAppear { store.reload() }
            .sheet(item: $connectStart) { start in
                ConnectServiceView(start: start) { _ in workspace.sync.connectionsChanged() }
                    .tint(LeafColor.accent)
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }
}

extension ConnectStart: Identifiable {
    var id: Self { self }
}

/// 연결 한 줄: 서비스 아이콘, "GitHub · octocat", 방식, 상태
struct ConnectionRow: View {
    let connection: GitConnection
    var needsReconnect = false

    var body: some View {
        HStack(spacing: LeafSpace.md) {
            Image(systemName: connection.service.systemImage)
                .foregroundStyle(LeafColor.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.title).foregroundStyle(LeafColor.fg)
                HStack(spacing: LeafSpace.xs) {
                    Text(connection.method == .oauth ? "브라우저 승인" : "토큰")
                    if let name = connection.displayName { Text("· \(name)") }
                }
                .font(.caption)
                .foregroundStyle(LeafColor.muted)
            }
            Spacer()
            if needsReconnect {
                Label("다시 연결 필요", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
                    .foregroundStyle(LeafColor.orange)
            }
        }
    }
}

/// 연결 상세: 정보, 다시 연결, 앱 설치 안내(GitHub), 연결 해제
struct ConnectionDetailView: View {
    let connection: GitConnection

    @Environment(ConnectionStore.self) private var store
    @Environment(Workspace.self) private var workspace
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var connectStart: ConnectStart?
    @State private var isRemoveConfirmShown = false
    @State private var isRevokeNoticeShown = false

    private var record: ConnectionRecord? { store.record(id: connection.id) }

    /// 갱신 토큰이 있으면 "자동 갱신"(남은 시간은 작은 회색), 다시 연결해야 하면 빨간 "다시 연결 필요"
    @ViewBuilder
    private func tokenExpiryLabel(_ state: TokenExpiryState) -> some View {
        switch state {
        case .autoRefresh(let remaining):
            VStack(alignment: .trailing, spacing: 1) {
                Text("자동 갱신")
                if let remaining {
                    Text(remaining).font(.caption2).foregroundStyle(LeafColor.muted)
                }
            }
        case .expiresIn(let remaining):
            Text(remaining)
        case .reconnect(let detail):
            VStack(alignment: .trailing, spacing: 1) {
                Text("다시 연결 필요").foregroundStyle(LeafColor.red)
                if let detail {
                    Text(detail).font(.caption2).foregroundStyle(LeafColor.muted)
                }
            }
        }
    }

    var body: some View {
        let c = record?.connection ?? connection
        Form {
            Section {
                LabeledContent("서비스", value: c.service.title)
                LabeledContent("호스트", value: c.host)
                LabeledContent("계정", value: c.login)
                if let name = c.displayName { LabeledContent("이름", value: name) }
                LabeledContent("방식", value: c.method == .oauth ? "브라우저 승인" : "토큰")
                LabeledContent("git 사용자명", value: c.gitUsername)
                if let tokens = record?.tokens, tokens.expiresAt != nil || store.needsReconnect(c.id) {
                    LabeledContent("토큰 만료") {
                        // Text(style: .relative)는 기기 언어를 따라 "1 hr, 58 min"처럼 나올 수 있어 직접 한국어로 만든다.
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            tokenExpiryLabel(TokenExpiryText.state(
                                tokens: tokens,
                                canRefresh: c.clientID != nil,
                                refreshFailed: store.needsReconnect(c.id),
                                now: context.date
                            ))
                        }
                    }
                }
            }
            if store.needsReconnect(c.id) {
                Section {
                    Label("연결이 만료되었거나 취소되었습니다. 다시 연결하세요.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(LeafColor.orange)
                }
            }
            Section {
                Button(c.method == .oauth ? "다시 연결" : "토큰 바꾸기") { connectStart = .reconnect(c) }
                if c.service == .github, c.method == .oauth, let url = ServiceAuth.appInstallURL(.github) {
                    Button("Leaf Wiki 앱 설치·저장소 추가 ↗") { openURL(url) }
                }
            } footer: {
                if c.service == .github, c.method == .oauth {
                    Text("Leaf는 GitHub App(Leaf Wiki)으로 연결합니다. 앱을 설치한 계정·조직의, 고른 저장소에만 접근합니다.")
                }
            }
            Section {
                Button("연결 해제", role: .destructive) { isRemoveConfirmShown = true }
            } footer: {
                Text(store.shareViaICloud ? "이 기기와 iCloud로 공유한 모든 기기에서 해제됩니다." : "이 기기에서 해제됩니다.")
            }
        }
        .navigationTitle(c.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog("\(c.title) 연결을 해제할까요?", isPresented: $isRemoveConfirmShown, titleVisibility: .visible) {
            Button("연결 해제", role: .destructive) {
                store.remove(id: c.id)
                if ServiceAuth.revokeURL(c) != nil { isRevokeNoticeShown = true } else { dismiss() }
            }
        } message: {
            Text("이 계정으로 받던 저장소는 연결 없이 동기화하게 됩니다(비공개 저장소는 다시 연결해야 합니다).")
        }
        .alert("연결을 해제했습니다", isPresented: $isRevokeNoticeShown) {
            if let url = ServiceAuth.revokeURL(c) {
                Button("\(c.service.title)에서 승인 취소 ↗") {
                    openURL(url)
                    dismiss()
                }
            }
            Button("닫기", role: .cancel) { dismiss() }
        } message: {
            Text(c.method == .oauth
                 ? "토큰을 이 기기에서 지웠습니다. \(c.service.title)에 남은 Leaf 승인도 취소하려면 서비스 설정에서 취소하세요."
                 : "토큰을 이 기기에서 지웠습니다. 토큰 자체도 쓰지 않으려면 서비스 설정에서 삭제하세요.")
        }
        .sheet(item: $connectStart) { start in
            ConnectServiceView(start: start) { _ in workspace.sync.connectionsChanged() }
                .tint(LeafColor.accent)
        }
    }
}

/// 연결 상세의 "토큰 만료" 줄
enum TokenExpiryState: Equatable {
    /// 갱신 토큰으로 알아서 갱신한다. 값은 지금 access token 남은 시간("1시간 58분 후", 작게 보임)
    case autoRefresh(String?)
    /// 갱신할 수 없지만 아직 여유가 있다
    case expiresIn(String)
    /// 갱신이 실패했거나, 갱신할 수 없는데 만료가 가깝다. 값은 보조 설명("3시간 후 만료" 등)
    case reconnect(String?)
}

/// 토큰 만료까지 남은 시간을 한국어로: "1시간 58분 후", "3일 2시간 후", "만료됨 (5분 전)"
enum TokenExpiryText {
    /// 갱신할 수 없는 토큰이 이 시간 안에 만료되면 미리 "다시 연결 필요"로 보인다.
    static let warnWithin: TimeInterval = 3 * 86_400

    static func state(tokens: GitTokenSet, canRefresh: Bool, refreshFailed: Bool, now: Date = Date()) -> TokenExpiryState {
        let expiry = tokens.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        let remaining = expiry.map { string(until: $0, now: now) }
        if refreshFailed { return .reconnect(remaining) }
        let refreshExpired = tokens.refreshTokenExpiresAt.map { TimeInterval($0) <= now.timeIntervalSince1970 } ?? false
        if canRefresh, tokens.refreshToken != nil, !refreshExpired {
            return .autoRefresh(remaining)
        }
        guard let expiry, let remaining else { return .expiresIn("만료 없음") }
        if expiry.timeIntervalSince(now) <= warnWithin {
            return .reconnect(expiry <= now ? remaining : remaining + " 만료")
        }
        return .expiresIn(remaining)
    }

    static func string(until expiry: Date, now: Date = Date()) -> String {
        let remaining = Int(expiry.timeIntervalSince(now).rounded(.down))
        if remaining <= 0 {
            let ago = -remaining
            return ago < 60 ? "만료됨" : "만료됨 (\(span(ago)) 전)"
        }
        if remaining < 60 { return "1분 이내" }
        return "\(span(remaining)) 후"
    }

    /// 큰 단위 두 개까지만 보인다 (0인 작은 단위는 뺀다). 60초 이상에서만 부른다.
    static func span(_ seconds: Int) -> String {
        let days = seconds / 86_400
        let hours = seconds % 86_400 / 3_600
        let minutes = seconds % 3_600 / 60
        if days > 0 { return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일" }
        if hours > 0 { return minutes > 0 ? "\(hours)시간 \(minutes)분" : "\(hours)시간" }
        return "\(minutes)분"
    }
}
