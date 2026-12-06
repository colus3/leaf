import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// 볼트별 자동 동기화 설정
struct AutoSyncSettings: Codable, Equatable, Sendable {
    /// 앱을 열 때와 돌아올 때 받기
    var pullOnActive = true
    /// 저장 후 조용한 시간이 지나면 commit + push
    var pushAfterSave = false
    var pushDelaySeconds = 30
    /// 앱이 켜져 있는 동안 주기적으로 받기
    var periodicPull = true
    var periodicMinutes = 5
}

/// 사용자가 해결해야 해서 자동 동기화를 멈추게 한 오류
struct AutoSyncFailure: Equatable, Sendable {
    /// 실패한 자동 동작: 받기(pull)인지, 저장 후 동기화(commit → pull → push)인지
    enum Action: Sendable { case receive, sync }

    let action: Action
    let kind: GitError.Kind
    /// 짧은 이유 ("인증 필요" 등) 또는 오류 메시지
    let reason: String

    /// 실제 동작에 맞는 제목. 동기화는 받기·올리기 중 어디서 실패했는지 알 수 있을 때만 구분한다.
    var title: String {
        switch (action, kind) {
        case (.receive, _): "받지 못함"
        case (.sync, .rejected): "올리지 못함"
        case (.sync, _): "동기화 실패"
        }
    }
}

/// 자동 동작이 알리는 짧은 메시지 (첫 실패, 충돌 때만)
struct SyncToast: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

/// 볼트의 git 동기화 상태와 동작(pull, commit+push, clone)을 관리한다.
@MainActor
@Observable
final class SyncModel {
    private(set) var isRepository = false
    private(set) var status: GitStatus?
    private(set) var busyLabel: String?
    /// 마지막 동작의 결과 메시지 (성공/실패 표시용)
    private(set) var lastMessage: String?
    private(set) var lastFailed = false
    /// 마지막 pull에서 충돌했거나 로컬 변경과 겹친 파일
    private(set) var problemFiles: [String] = []
    private(set) var problemKind: GitError.Kind?

    var commitMessage = ""
    var authorName: String { didSet { UserDefaults.standard.set(authorName, forKey: "gitAuthorName") } }
    var authorEmail: String { didSet { UserDefaults.standard.set(authorEmail, forKey: "gitAuthorEmail") } }

    /// 볼트 파일이 git 작업으로 바뀌었을 때(pull 등) 호출 — 트리와 문서를 다시 읽는다.
    @ObservationIgnored var onFilesChanged: (() -> Void)?

    private var root: URL?

    // MARK: 자동 동기화 상태
    var auto = AutoSyncSettings() {
        didSet {
            guard auto != oldValue, let key = settingsKey, let data = try? JSONEncoder().encode(auto) else { return }
            UserDefaults.standard.set(data, forKey: key)
            startPeriodic()
        }
    }
    /// 충돌로 자동 동작이 멈춘 상태 (수동 동기화가 성공하면 풀린다)
    private(set) var isPaused = false
    private(set) var isOffline = false
    /// 인증 실패·push 거부처럼 사용자가 해결해야 하는 자동 동기화 오류 (해결 전까지 자동 재시도하지 않는다)
    private(set) var autoFailure: AutoSyncFailure?
    /// 로컬 변경과 겹쳐 받지 못한 경우
    private(set) var hasPendingReceive = false
    private(set) var lastSuccess: Date?
    private(set) var isAutoRunning = false
    var toast: SyncToast?

    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var didToastFailure = false

    private var settingsKey: String? { root.map { "autoSync:" + $0.path } }

    /// 메시지를 비워 두면 쓰는 기본값: "Update <파일명>" 또는 "Update N files"
    var defaultCommitMessage: String {
        guard let changes = status?.changes, !changes.isEmpty else { return "Update" }
        if changes.count == 1 { return "Update " + (changes[0].path as NSString).lastPathComponent }
        return "Update \(changes.count) files"
    }

    var isBusy: Bool { busyLabel != nil }

    init(connections: ConnectionStore = .shared) {
        self.connections = connections
        authorName = UserDefaults.standard.string(forKey: "gitAuthorName") ?? "Leaf"
        authorEmail = UserDefaults.standard.string(forKey: "gitAuthorEmail") ?? "leaf@localhost"
    }

    var remoteHost: String? {
        guard let url = status?.remoteURL else { return nil }
        let host = GitRemote.provider(for: url).host
        return host.isEmpty ? nil : host
    }

    nonisolated static func host(of remote: String) -> String? {
        URL(string: remote)?.host()
    }

    // MARK: - 연결

    @ObservationIgnored let connections: ConnectionStore
    /// 이 저장소에 기억해 둔 연결 id (`.git/config` 의 `leaf.connection`). refresh 때 읽는다.
    private(set) var preferredConnectionID: String?

    /// 화면 표시용: 이 볼트의 원격에 쓰는 연결. git 동작은 `ConnectionStore.credentials(for:)`로 그 시점에 다시 찾는다.
    var connection: GitConnection? {
        guard let remote = status?.remoteURL else { return nil }
        return connections.connection(forRemote: remote, preferred: preferredConnectionID)
    }

    /// 이 볼트의 연결을 다시 연결해야 하는가 (사이드바·동기화 화면 표시용)
    var needsReconnect: Bool { connection.map { connections.needsReconnect($0.id) } ?? false }

    /// 이 저장소에 쓸 연결을 고른다 (nil 이면 기억을 지우고 자동 규칙으로).
    func useConnection(_ id: String?) {
        guard let root else { return }
        try? LeafGit.setRepoConnection(at: root, id: id)
        preferredConnectionID = id
        connectionsChanged()
    }

    /// 연결을 추가·다시 연결했을 때: 인증 실패로 멈춘 자동 동기화를 바로 다시 시도한다.
    func connectionsChanged() {
        if autoFailure?.kind == .authentication { retryAuto() }
        if lastFailed, problemKind == .authentication {
            lastMessage = nil
            lastFailed = false
            problemKind = nil
        }
    }

    /// 볼트의 원격에 맞는 자격 증명. 다시 연결이 필요하면 인증 오류로 던진다.
    private func resolveCredentials(_ root: URL) async throws(GitError) -> GitCredentials? {
        do {
            return try await connections.credentials(for: root)
        } catch let error as ConnectError {
            throw error.gitError
        } catch {
            throw GitError(error.localizedDescription, kind: .network)
        }
    }

    /// git 인증 실패를 지금의 연결 모델에 맞는 문구로 바꾼다.
    /// - 원격 호스트에 맞는 연결이 없으면: 계정을 연결하라고 안내한다.
    /// - 연결은 있는데 실패하면: 그 연결 이름과 함께 다시 연결(토큰 연결은 토큰 바꾸기)을 안내한다.
    nonisolated static func authFailureMessage(remote: String?, connection: GitConnection?) -> String {
        guard let c = connection else {
            let host = remote.map { GitRemote.provider(for: $0).host } ?? ""
            let target = host.isEmpty ? "이 저장소" : "이 저장소(\(host))"
            return "\(target)에 연결된 계정이 없습니다. 계정을 연결하세요."
        }
        switch (c.method, c.service) {
        case (.token, _):
            return "\(c.title) 인증 실패 — 토큰을 바꾸세요."
        case (.oauth, .github):
            // GitHub App 연결은 앱에 저장소를 추가하지 않아도 같은 인증 오류가 난다.
            return "\(c.title) 인증 실패 — 다시 연결하거나 Leaf Wiki 앱에 이 저장소를 추가하세요."
        case (.oauth, _):
            return "\(c.title) 인증 실패 — 다시 연결하세요."
        }
    }

    /// git 작업의 인증 오류에 이 볼트의 원격·연결을 반영한다. 다른 오류는 그대로 둔다.
    private func describingAuth(_ error: GitError, root: URL) async -> GitError {
        guard error.kind == .authentication else { return error }
        let (remote, preferred) = await Task.detached(priority: .userInitiated) {
            (LeafGit.remoteURL(at: root), LeafGit.repoConnection(at: root))
        }.value
        let connection = remote.flatMap { connections.connection(forRemote: $0, preferred: preferred) }
        return GitError(Self.authFailureMessage(remote: remote, connection: connection), kind: .authentication, files: error.files)
    }

    // MARK: - 상태

    /// 볼트가 바뀌거나 파일이 바뀌었을 때 상태를 다시 읽는다.
    func attach(root: URL?) {
        self.root = root
        // 이전 볼트의 상태가 남아 있으면 원격 판단·자격 증명 조회가 어긋난다. 새로 읽을 때까지 비운다.
        status = nil
        isRepository = false
        preferredConnectionID = nil
        problemFiles = []
        problemKind = nil
        lastMessage = nil
        isPaused = false
        isOffline = false
        autoFailure = nil
        hasPendingReceive = false
        didToastFailure = false
        toast = nil
        pushTask?.cancel()
        if let key = settingsKey, let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(AutoSyncSettings.self, from: data) {
            auto = saved
        } else {
            auto = AutoSyncSettings()
        }
        refresh()
        startPeriodic()
        autoPull(reason: .activation)
    }

    func refresh() {
        guard let root else {
            isRepository = false
            status = nil
            return
        }
        Task {
            let (result, preferred) = await Task.detached(priority: .utility) { () -> (GitStatus?, String?) in
                guard LeafGit.isRepository(at: root) else { return (nil, nil) }
                return (try? LeafGit.status(at: root), LeafGit.repoConnection(at: root))
            }.value
            guard root == self.root else { return }
            isRepository = result != nil
            status = result
            preferredConnectionID = preferred
        }
    }

    // MARK: - 동작

    func pull() {
        guard let root, !isBusy else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        run("pull 중…") { credentials in
            switch try LeafGit.pull(at: root, credentials: credentials, identity: identity) {
            case .upToDate: return "이미 최신입니다."
            case .fastForwarded(let n): return "\(n)개 파일을 가져왔습니다."
            case .merged(let n): return "원격 변경을 병합했습니다. (\(n)개 파일)"
            }
        } onSuccess: { [self] in
            // 수동 받기가 성공하면 받기 실패로 멈춘 자동 동기화도 다시 시작한다.
            if autoFailure?.action == .receive {
                autoFailure = nil
                didToastFailure = false
                isOffline = false
                lastSuccess = Date()
            }
        }
    }

    func commitAndPush() {
        guard let root, !isBusy else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        let typed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = typed.isEmpty ? defaultCommitMessage : typed
        run("commit · push 중…") { credentials in
            // status가 아직 안 읽혔을 수 있으므로 변경 여부도 그 자리에서 확인한다.
            let hasChanges = !(try LeafGit.status(at: root).isClean)
            if hasChanges {
                try LeafGit.commitAll(at: root, message: message, identity: identity)
            }
            try LeafGit.push(at: root, credentials: credentials)
            return hasChanges ? "commit하고 push했습니다." : "push했습니다."
        } onSuccess: { [self] in commitMessage = "" }
    }

    func commitOnly() {
        guard let root, !isBusy else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        let typed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = typed.isEmpty ? defaultCommitMessage : typed
        run("commit 중…", needsCredentials: false) { _ in
            try LeafGit.commitAll(at: root, message: message, identity: identity)
            return "commit했습니다."
        } onSuccess: { [self] in commitMessage = "" }
    }

    private func run(
        _ label: String,
        needsCredentials: Bool = true,
        work: @escaping @Sendable (GitCredentials?) throws -> String,
        onSuccess: (() -> Void)? = nil
    ) {
        guard let root else { return }
        busyLabel = label
        lastMessage = nil
        problemFiles = []
        problemKind = nil
        Task {
            let outcome: Result<String, GitError>
            do throws(GitError) {
                // 연결 토큰이 만료가 가까우면 여기서 갱신한다 (네트워크). 실패하면 git 작업 없이 끝낸다.
                let credentials = needsCredentials ? try await resolveCredentials(root) : nil
                let result = await Task.detached(priority: .userInitiated) { () -> Result<String, GitError> in
                    do { return .success(try work(credentials)) }
                    catch let error as GitError { return .failure(error) }
                    catch { return .failure(GitError(error.localizedDescription)) }
                }.value
                switch result {
                case .success: outcome = result
                case .failure(let error): outcome = .failure(await describingAuth(error, root: root))
                }
            } catch {
                outcome = .failure(error)
            }
            busyLabel = nil
            switch outcome {
            case .success(let message):
                lastMessage = message
                lastFailed = false
                onSuccess?()
            case .failure(let error):
                lastMessage = error.message
                lastFailed = true
                problemFiles = error.files
                problemKind = error.kind
            }
            refresh()
            onFilesChanged?()
        }
    }

    // MARK: - 자동 동기화

    /// retry: 사용자가 [다시 시도]를 눌렀거나 토큰을 바꿨을 때 — 자동 받기 설정과 무관하게 한 번 받는다.
    enum AutoReason { case activation, periodic, retry }

    /// 멈춘 자동 동기화(인증 실패 등)를 풀고 바로 한 번 받는다. 충돌로 멈춘 경우는 [지금 동기화]로만 푼다.
    func retryAuto() {
        guard !isPaused else { return }
        autoFailure = nil
        didToastFailure = false
        autoPull(reason: .retry)
    }

    private func startPeriodic() {
        periodicTask?.cancel()
        guard root != nil, auto.periodicPull else { return }
        let seconds = Double(max(1, auto.periodicMinutes)) * 60
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                self?.autoPull(reason: .periodic)
            }
        }
    }

    /// 앱을 열거나 돌아올 때, 그리고 주기적으로 조용히 받는다. 사용자가 해결해야 하는 오류가 남아 있으면 하지 않는다.
    func autoPull(reason: AutoReason) {
        guard let root else { return }
        switch reason {
        case .activation: guard auto.pullOnActive else { return }
        case .periodic: guard auto.periodicPull else { return }
        case .retry: break
        }
        guard !isPaused, autoFailure == nil, !isBusy, !isAutoRunning else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        isAutoRunning = true
        Task {
            // 저장소 여부·원격·자격 증명은 `status`(비동기로 채워짐)에 기대지 않고 이 볼트에서 직접 읽는다.
            let credentials: GitCredentials?
            do throws(GitError) { credentials = try await resolveCredentials(root) } catch {
                finishAuto(.failure(error), root: root, action: .receive)
                return
            }
            let outcome = await Task.detached(priority: .utility) { () -> Result<Int, GitError>? in
                // git 저장소가 아니거나 origin이 없는 로컬 저장소는 동기화 대상이 아니다.
                guard LeafGit.remoteURL(at: root) != nil else { return nil }
                do {
                    switch try LeafGit.pull(at: root, credentials: credentials, identity: identity) {
                    case .upToDate: return .success(0)
                    case .fastForwarded(let n), .merged(let n): return .success(n)
                    }
                } catch let error as GitError { return .failure(error) }
                catch { return .failure(GitError(error.localizedDescription)) }
            }.value
            finishAuto(outcome, root: root, action: .receive)
        }
    }

    /// 저장할 때마다 호출한다. 조용한 시간이 지나면 commit → pull → push.
    func scheduleAutoPush() {
        pushTask?.cancel()
        guard auto.pushAfterSave, isRepository, !isPaused, autoFailure == nil, status?.remoteURL != nil else { return }
        let delay = Double(max(1, auto.pushDelaySeconds))
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.performAutoSync()
        }
    }

    private func performAutoSync() async {
        guard let root, !isBusy, !isAutoRunning, !isPaused, autoFailure == nil else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        isAutoRunning = true
        let credentials: GitCredentials?
        do throws(GitError) { credentials = try await resolveCredentials(root) } catch {
            finishAuto(.failure(error), root: root, action: .sync)
            return
        }
        let outcome = await Task.detached(priority: .utility) { () -> Result<Int, GitError>? in
            guard LeafGit.remoteURL(at: root) != nil else { return nil }
            do {
                let result = try LeafGit.sync(at: root, credentials: credentials, identity: identity, message: nil)
                return .success(result.receivedFiles)
            } catch let error as GitError { return .failure(error) }
            catch { return .failure(GitError(error.localizedDescription)) }
        }.value
        finishAuto(outcome, root: root, action: .sync)
    }

    /// 앱이 백그라운드로 가기 직전에 짧게 한 번 동기화한다 (켜 둔 경우만).
    func syncBeforeBackground() {
        #if os(iOS)
        guard auto.pushAfterSave, isRepository, !isPaused, autoFailure == nil, !isBusy, !isAutoRunning else { return }
        guard let status, !status.isClean || (status.ahead ?? 0) > 0 else { return }
        pushTask?.cancel()
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "leaf-sync") {
            UIApplication.shared.endBackgroundTask(identifier)
        }
        Task {
            await performAutoSync()
            UIApplication.shared.endBackgroundTask(identifier)
        }
        #endif
    }

    /// outcome이 nil이면 동기화 대상이 아니라서 건너뛴 것이다 (git 저장소 아님, origin 없음).
    private func finishAuto(_ outcome: Result<Int, GitError>?, root: URL, action: AutoSyncFailure.Action) {
        isAutoRunning = false
        guard root == self.root else { return }
        guard let outcome else {
            refresh()
            return
        }
        switch outcome {
        case .success(let received):
            lastSuccess = Date()
            isOffline = false
            hasPendingReceive = false
            autoFailure = nil
            didToastFailure = false
            if received > 0 { onFilesChanged?() }
        case .failure(let error):
            switch error.kind {
            case .network:
                isOffline = true // 조용히 상태만 바꾼다. 다음 주기나 앱 복귀 때 다시 시도.
            case .conflict:
                isPaused = true
                problemFiles = error.files
                problemKind = .conflict
                toast = SyncToast(message: "충돌이 발생해 자동 동기화를 멈췄습니다.")
            case .localChanges:
                hasPendingReceive = true
            case .noUpstream:
                break // 빈 원격: 첫 push 전이라 받을 것이 없다
            case .authentication, .rejected:
                let reason = error.kind == .authentication
                    ? (status?.remoteURL != nil && connection == nil ? "계정 연결 필요" : needsReconnect ? "다시 연결 필요" : "인증 필요")
                    : "원격에 새 변경이 있음"
                autoFailure = AutoSyncFailure(action: action, kind: error.kind, reason: reason)
                if !didToastFailure {
                    didToastFailure = true
                    toast = SyncToast(message: "자동 동기화에 실패했습니다. 상태를 확인하세요.")
                }
            default:
                autoFailure = AutoSyncFailure(action: action, kind: error.kind, reason: error.message)
            }
        }
        refresh()
    }

    /// [지금 동기화]: commit → pull → push. 멈춘 자동 동기화도 이때 다시 시작한다.
    func syncNow() {
        guard let root, !isBusy else { return }
        let identity = GitIdentity(name: authorName, email: authorEmail)
        let typed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        run("동기화 중…") { credentials in
            let r = try LeafGit.sync(at: root, credentials: credentials, identity: identity, message: typed.isEmpty ? nil : typed)
            var parts: [String] = []
            if r.committed { parts.append("commit") }
            if r.receivedFiles > 0 { parts.append("\(r.receivedFiles)개 파일 받음") }
            if r.pushedCommits > 0 { parts.append("커밋 \(r.pushedCommits)개 올림") }
            return parts.isEmpty ? "이미 최신입니다." : parts.joined(separator: ", ") + "."
        } onSuccess: { [self] in
            commitMessage = ""
            isPaused = false
            autoFailure = nil
            isOffline = false
            hasPendingReceive = false
            didToastFailure = false
            lastSuccess = Date()
        }
    }

    // MARK: - 원격 주소 바꾸기

    /// 새 원격 주소에 쓸 연결: 고른 연결(저장소 목록에서 고른 경우)이 그 주소에 맞으면 그것, 아니면 자동 규칙.
    func connectionForNewRemote(_ url: String, preferred: String?) -> GitConnection? {
        connections.connection(forRemote: url, preferred: preferred)
    }

    /// 1단계: 새 주소에서 받아 보고(origin 은 그대로) 지금 기록과 공통 조상이 있는지 본다.
    func probeRemote(_ url: String, preferred: String?) async throws -> RemoteProbe {
        guard let root, !isBusy else { throw GitError("다른 git 작업이 끝난 뒤 다시 시도하세요.") }
        busyLabel = "새 원격 확인 중…"
        defer { busyLabel = nil }
        let credentials: GitCredentials?
        do {
            credentials = try await connections.credentials(forRemote: url, preferred: preferred)?.1
        } catch let error as ConnectError {
            throw error.gitError
        }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<RemoteProbe, GitError> in
            do { return .success(try LeafGit.probeRemote(at: root, url: url, credentials: credentials)) }
            catch let error as GitError { return .failure(error) }
            catch { return .failure(GitError(error.localizedDescription)) }
        }.value
        switch result {
        case .success(let probe): return probe
        case .failure(let error):
            guard error.kind == .authentication else { throw error }
            let c = connections.connection(forRemote: url, preferred: preferred)
            throw GitError(Self.authFailureMessage(remote: url, connection: c), kind: .authentication)
        }
    }

    /// 2단계: origin 주소와 `leaf.connection` 을 바꾸고 새 원격에서 받아 원격 추적 브랜치를 맞춘다.
    func applyRemote(_ url: String, preferred: String?) async throws {
        guard let root, !isBusy else { throw GitError("다른 git 작업이 끝난 뒤 다시 시도하세요.") }
        busyLabel = "원격 바꾸는 중…"
        defer { busyLabel = nil }
        let connectionID = connections.connection(forRemote: url, preferred: preferred)?.id
        let credentials: GitCredentials?
        do {
            credentials = try await connections.credentials(forRemote: url, preferred: preferred)?.1
        } catch let error as ConnectError {
            throw error.gitError
        }
        let result = await Task.detached(priority: .userInitiated) { () -> GitError? in
            do {
                try LeafGit.setRemoteURL(at: root, url: url)
                try LeafGit.setRepoConnection(at: root, id: connectionID)
                // 옛 원격의 추적 브랜치가 남지 않게 지우면서 받는다.
                try LeafGit.fetch(at: root, credentials: credentials, prune: true)
                return nil
            } catch let error as GitError { return error }
            catch { return GitError(error.localizedDescription) }
        }.value
        preferredConnectionID = connectionID
        // 옛 원격 기준의 오류·멈춤 상태는 새 원격과 상관없다.
        autoFailure = nil
        didToastFailure = false
        isOffline = false
        hasPendingReceive = false
        lastFailed = false
        lastMessage = result == nil ? "원격 주소를 바꿨습니다." : nil
        problemFiles = []
        problemKind = nil
        refresh()
        if let result { throw result }
    }

    /// 볼트 폴더를 옮기거나 지울 때 볼트별 자동 동기화 설정도 옮기거나 지운다.
    nonisolated static func moveSettings(from old: URL, to new: URL?) {
        let defaults = UserDefaults.standard
        let oldKey = "autoSync:" + old.path
        if let new, let data = defaults.data(forKey: oldKey) {
            defaults.set(data, forKey: "autoSync:" + new.path)
        }
        defaults.removeObject(forKey: oldKey)
    }

    // MARK: - clone

    /// 문서 보관 폴더(Documents/Vaults) 아래 `name` 폴더에 저장소를 복제하고 폴더 URL을 돌려준다.
    /// 같은 이름이 있으면 덮어쓰지 않고 오류를 낸다(이름은 화면에서 먼저 묻는다).
    /// 실패하거나 취소하면(`progress.cancel()`) 만들다 만 폴더를 지운다.
    nonisolated static func clone(
        urlString: String,
        name: String,
        credentials: GitCredentials?,
        progress: GitProgress? = nil
    ) async throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https" || url.scheme == "http" else {
            throw GitError("https:// 로 시작하는 저장소 주소를 입력하세요.")
        }
        guard let vaults = VaultLibrary.vaultsDirectory(create: true) else {
            throw GitError("문서 폴더를 찾지 못했습니다.")
        }
        let existing = VaultLibrary.clonedFolders(in: vaults).map(\.lastPathComponent)
        if let problem = VaultLibrary.nameProblem(name, existing: existing) { throw GitError(problem) }
        let destination = vaults.appending(path: name.trimmingCharacters(in: .whitespacesAndNewlines), directoryHint: .isDirectory)

        let target = destination
        try await Task.detached(priority: .userInitiated) {
            do {
                try LeafGit.clone(url: trimmed, to: target, credentials: credentials, progress: progress)
            } catch {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
        }.value
        return destination
    }
}
