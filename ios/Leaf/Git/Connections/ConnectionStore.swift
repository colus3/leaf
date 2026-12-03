import Foundation
import Observation

/// 연결된 git 서비스 계정 목록과 토큰을 관리한다.
/// - 연결은 선택 사항이다. 하나도 없어도 폴더 열기·공개 저장소 복제는 전과 같다.
/// - 저장: 연결 정보+토큰을 Keychain 항목 하나로 (`ConnectionKeychain.swift` 설명). "iCloud로 연결 공유"가 켜져 있으면 동기화 항목.
/// - 기존 호스트 단위 PAT(`GitKeychain`)는 처음 읽을 때 토큰 연결로 옮긴다.
@MainActor
@Observable
final class ConnectionStore {
    static let shared = ConnectionStore()

    /// 연결한 순서 (오래된 것 먼저)
    private(set) var records: [ConnectionRecord] = []
    /// 토큰 갱신이 거절되었거나 API 가 401 을 돌려줘서 다시 연결해야 하는 연결 id
    private(set) var reconnectRequired: Set<String> = []

    /// iCloud 키체인으로 연결을 공유할지 (기본 켬). 바꾸면 저장된 연결을 모두 다시 저장한다.
    var shareViaICloud: Bool {
        didSet {
            guard shareViaICloud != oldValue else { return }
            defaults.set(shareViaICloud, forKey: Self.shareKey)
            for r in records { secrets.save(r, synchronizable: shareViaICloud) }
        }
    }

    var connections: [GitConnection] { records.map(\.connection) }

    @ObservationIgnored let http: HTTPClient
    @ObservationIgnored private let secrets: ConnectionSecrets
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Int64
    /// 같은 연결을 동시에 두 번 갱신하지 않게 한다 (GitLab 은 갱신하면 이전 refresh token 이 무효가 된다)
    @ObservationIgnored private var refreshTasks: [String: Task<GitTokenSet, Error>] = [:]

    static let shareKey = "connections.shareViaICloud"

    init(
        secrets: ConnectionSecrets = KeychainConnectionSecrets(),
        http: HTTPClient = URLSessionHTTPClient.shared,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Int64 = { ServiceAuth.nowUnix() }
    ) {
        self.secrets = secrets
        self.http = http
        self.defaults = defaults
        self.now = now
        shareViaICloud = defaults.object(forKey: Self.shareKey) as? Bool ?? true
        reload()
    }

    // MARK: - 목록

    /// Keychain 에서 다시 읽는다. 다른 기기에서 iCloud 로 추가·해제된 연결을 반영하려고 앱이 활성화될 때마다 부른다.
    func reload() {
        migrateLegacy()
        let loaded = secrets.loadAll().sorted { ($0.connectedAt, $0.id) < ($1.connectedAt, $1.id) }
        // 토큰이 바뀌었으면(다른 기기에서 다시 연결) 다시 연결 필요 표시를 푼다
        for r in loaded where reconnectRequired.contains(r.id) {
            if let old = records.first(where: { $0.id == r.id }), old.tokens != r.tokens { reconnectRequired.remove(r.id) }
        }
        reconnectRequired = reconnectRequired.intersection(loaded.map(\.id))
        if loaded != records { records = loaded }
    }

    /// 기존 호스트 단위 PAT 를 토큰 연결로 옮긴다. 이미 같은 id 의 연결이 있으면 그것을 두고 옛 항목만 지운다.
    func migrateLegacy() {
        for (host, credentials) in secrets.loadLegacy() {
            let normalized = host.lowercased()
            if credentials.isEmpty || normalized.isEmpty {
                secrets.deleteLegacy(host: host)
                continue
            }
            let record = Self.migratedRecord(host: normalized, credentials: credentials)
            if secrets.load(id: record.id) != nil || secrets.save(record, synchronizable: shareViaICloud) {
                secrets.deleteLegacy(host: host)
            }
        }
    }

    /// 옛 항목 하나 → 토큰 연결. 사용자 이름이 그대로 git 사용자명·계정 이름이 된다 (비면 core 기본값).
    nonisolated static func migratedRecord(host: String, credentials: GitCredentials) -> ConnectionRecord {
        let service = GitService.forHost(host) ?? .other
        let connection = ServiceAuth.offlineTokenConnection(service: service, host: host, username: credentials.username)
        // 기존 사용자가 먼저 쓰던 계정이 같은 호스트의 "첫 번째 후보"가 되도록 가장 오래된 시각으로 둔다
        return ConnectionRecord(connection: connection, tokens: GitTokenSet(accessToken: credentials.token), connectedAt: 0)
    }

    func record(id: String) -> ConnectionRecord? { records.first { $0.id == id } }

    /// 새 연결을 저장한다. 같은 id(같은 호스트·계정)면 덮어쓴다 (다시 연결).
    @discardableResult
    func add(_ result: ConnectResult) -> GitConnection {
        let connectedAt = record(id: result.connection.id)?.connectedAt ?? now()
        let r = ConnectionRecord(connection: result.connection, tokens: result.tokens, connectedAt: connectedAt)
        secrets.save(r, synchronizable: shareViaICloud)
        reconnectRequired.remove(r.id)
        refreshTasks[r.id]?.cancel()
        refreshTasks[r.id] = nil
        reload()
        if record(id: r.id) == nil { // Keychain 을 쓸 수 없는 환경에서도 이번 실행 동안은 쓰게 한다
            records.append(r)
        }
        return result.connection
    }

    /// 연결 해제: 이 기기(그리고 iCloud 로 공유 중이면 모든 기기)의 Keychain 에서 지운다.
    /// 서비스 쪽 승인 취소는 `ServiceAuth.revokeURL` 로 사용자에게 안내한다 (client secret 이 없어 API 로 폐기할 수 없다).
    func remove(id: String) {
        secrets.delete(id: id)
        reconnectRequired.remove(id)
        records.removeAll { $0.id == id }
    }

    // MARK: - 상태

    /// 다시 연결해야 하는가: 갱신이 거절됐거나, 만료됐는데 갱신할 방법이 없음
    func needsReconnect(_ id: String) -> Bool {
        if reconnectRequired.contains(id) { return true }
        guard let r = record(id: id), let exp = r.tokens.expiresAt, exp <= now() else { return false }
        if r.tokens.refreshToken == nil || r.connection.clientID == nil { return true }
        if let rexp = r.tokens.refreshTokenExpiresAt, rexp <= now() { return true }
        return false
    }

    var anyNeedsReconnect: Bool { records.contains { needsReconnect($0.id) } }

    func markReconnectRequired(_ id: String) { reconnectRequired.insert(id) }

    /// 원격 주소에 쓸 연결 (core `connection_for_url` 규칙)
    func connection(forRemote url: String, preferred: String?) -> GitConnection? {
        ServiceAuth.connectionForURL(url, connections: connections, preferred: preferred)
    }

    // MARK: - 토큰

    /// 쓸 수 있는 토큰. 만료가 가까우면 갱신해서 저장한 뒤 돌려준다.
    /// 갱신이 거절되면 `reconnectRequired` 로 표시하고 `ConnectError(.reconnectRequired)`.
    func validTokens(for id: String) async throws -> GitTokenSet {
        if let running = refreshTasks[id] { return try await running.value }
        guard let current = record(id: id) else { throw ConnectError(.reconnectRequired, "연결을 찾을 수 없습니다. 다시 연결하세요.") }
        guard current.tokens.expiresAt.map({ now() + 60 >= $0 }) ?? false else { return current.tokens }

        // 다른 기기가 이미 갱신해서 iCloud 로 받은 토큰이 있으면 그것을 쓴다
        if let latest = secrets.load(id: id), latest.tokens != current.tokens,
           latest.tokens.expiresAt.map({ now() + 60 < $0 }) ?? true {
            replaceTokens(id: id, tokens: latest.tokens, save: false)
            return latest.tokens
        }

        let http = self.http
        let now = self.now()
        let task = Task { () throws -> GitTokenSet in
            try await ServiceAuth.refreshIfNeeded(http: http, connection: current.connection, tokens: current.tokens, now: now) ?? current.tokens
        }
        refreshTasks[id] = task
        defer { refreshTasks[id] = nil }
        do {
            let tokens = try await task.value
            replaceTokens(id: id, tokens: tokens, save: true)
            return tokens
        } catch let error as ConnectError where error.kind == .reconnectRequired {
            // 그 사이 다른 기기가 갱신했을 수 있다 (같은 refresh token 은 한 번만 쓸 수 있다)
            if let latest = secrets.load(id: id), latest.tokens != current.tokens {
                replaceTokens(id: id, tokens: latest.tokens, save: false)
                return latest.tokens
            }
            reconnectRequired.insert(id)
            throw error
        }
    }

    private func replaceTokens(id: String, tokens: GitTokenSet, save: Bool) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].tokens = tokens
        if save { secrets.save(records[i], synchronizable: shareViaICloud) }
        reconnectRequired.remove(id)
    }

    /// 원격 주소에 맞는 연결의 자격 증명. 맞는 연결이 없으면 nil (공개 저장소는 자격 증명 없이 된다).
    func credentials(forRemote url: String, preferred: String?) async throws -> (GitConnection, GitCredentials)? {
        guard let c = connection(forRemote: url, preferred: preferred) else { return nil }
        let tokens = try await validTokens(for: c.id)
        return (c, ServiceAuth.credentials(c, tokens))
    }

    /// 볼트의 origin 과 `.git/config` 의 `leaf.connection` 으로 자격 증명을 찾는다.
    /// `status` 에 기대지 않고 그 시점 볼트에서 직접 읽는다 (복제 직후 자동 pull 이 토큰 없이 나가던 문제 방지).
    func credentials(for root: URL) async throws -> GitCredentials? {
        reload()
        let (remote, preferred) = await Task.detached(priority: .userInitiated) {
            (LeafGit.remoteURL(at: root), LeafGit.repoConnection(at: root))
        }.value
        guard let remote else { return nil }
        return try await credentials(forRemote: remote, preferred: preferred)?.1
    }

    /// 계정의 저장소 목록. OAuth 연결이 401 이면 다시 연결 필요로 표시한다.
    func repositories(for id: String) async throws -> [RemoteRepo] {
        guard let c = record(id: id)?.connection else { return [] }
        let tokens = try await validTokens(for: id)
        do {
            return try await ServiceAuth.listRepositories(http: http, connection: c, tokens: tokens)
        } catch let error as ConnectError where error.kind == .reconnectRequired {
            reconnectRequired.insert(id)
            throw error
        }
    }
}

extension ConnectError {
    /// git 작업 화면에 보일 오류로 바꾼다
    var gitError: GitError {
        switch kind {
        case .network: GitError(message, kind: .network)
        default: GitError(message, kind: .authentication)
        }
    }
}
