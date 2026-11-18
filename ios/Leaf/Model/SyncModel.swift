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
    private(set) var autoFailure: String?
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

    init() {
        authorName = UserDefaults.standard.string(forKey: "gitAuthorName") ?? "Leaf"
        authorEmail = UserDefaults.standard.string(forKey: "gitAuthorEmail") ?? "leaf@localhost"
    }

    var remoteHost: String? {
        guard let url = status?.remoteURL else { return nil }
        return Self.host(of: url)
    }

    static func host(of remote: String) -> String? {
        URL(string: remote)?.host()
    }

    var credentials: GitCredentials? { remoteHost.flatMap { GitKeychain.load(host: $0) } }

    func saveCredentials(_ credentials: GitCredentials) {
        guard let host = remoteHost else { return }
        if credentials.isEmpty {
            GitKeychain.delete(host: host)
        } else {
            GitKeychain.save(credentials, host: host)
        }
    }

    // MARK: - 상태

    /// 볼트가 바뀌거나 파일이 바뀌었을 때 상태를 다시 읽는다.
    func attach(root: URL?) {
        self.root = root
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
            let result = await Task.detached(priority: .utility) { () -> GitStatus? in
                guard LeafGit.isRepository(at: root) else { return nil }
                return try? LeafGit.status(at: root)
            }.value
            guard root == self.root else { return }
            isRepository = result != nil
            status = result
        }
    }

    // MARK: - 동작

    func pull() {
        guard let root, !isBusy else { return }
        let credentials = credentials
        let identity = GitIdentity(name: authorName, email: authorEmail)
        run("pull 중…") {
            switch try LeafGit.pull(at: root, credentials: credentials, identity: identity) {
            case .upToDate: return "이미 최신입니다."
            case .fastForwarded(let n): return "\(n)개 파일을 가져왔습니다."
            case .merged(let n): return "원격 변경을 병합했습니다. (\(n)개 파일)"
            }
        }
    }

    func commitAndPush() {
        guard let root, !isBusy else { return }
        let credentials = credentials
        let identity = GitIdentity(name: authorName, email: authorEmail)
        let typed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = typed.isEmpty ? defaultCommitMessage : typed
        let hasChanges = !(status?.isClean ?? true)
        run("commit · push 중…") {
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
        run("commit 중…") {
            try LeafGit.commitAll(at: root, message: message, identity: identity)
            return "commit했습니다."
        } onSuccess: { [self] in commitMessage = "" }
    }

    private func run(
        _ label: String,
        work: @escaping @Sendable () throws -> String,
        onSuccess: (() -> Void)? = nil
    ) {
        busyLabel = label
        lastMessage = nil
        problemFiles = []
        problemKind = nil
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<String, GitError> in
                do { return .success(try work()) }
                catch let error as GitError { return .failure(error) }
                catch { return .failure(GitError(error.localizedDescription)) }
            }.value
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

    enum AutoReason { case activation, periodic }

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
        guard let root, isRepository || LeafGit.isRepository(at: root) else { return }
        switch reason {
        case .activation: guard auto.pullOnActive else { return }
        case .periodic: guard auto.periodicPull else { return }
        }
        guard !isPaused, autoFailure == nil, !isBusy, !isAutoRunning else { return }
        // origin이 없는 로컬 저장소는 동기화 대상이 아니다.
        if let status, status.remoteURL == nil { return }
        let credentials = credentials
        let identity = GitIdentity(name: authorName, email: authorEmail)
        isAutoRunning = true
        Task {
            let outcome = await Task.detached(priority: .utility) { () -> Result<Int, GitError> in
                do {
                    switch try LeafGit.pull(at: root, credentials: credentials, identity: identity) {
                    case .upToDate: return .success(0)
                    case .fastForwarded(let n), .merged(let n): return .success(n)
                    }
                } catch let error as GitError { return .failure(error) }
                catch { return .failure(GitError(error.localizedDescription)) }
            }.value
            finishAuto(outcome, root: root)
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
        let credentials = credentials
        let identity = GitIdentity(name: authorName, email: authorEmail)
        isAutoRunning = true
        let outcome = await Task.detached(priority: .utility) { () -> Result<Int, GitError> in
            do {
                let result = try LeafGit.sync(at: root, credentials: credentials, identity: identity, message: nil)
                return .success(result.receivedFiles)
            } catch let error as GitError { return .failure(error) }
            catch { return .failure(GitError(error.localizedDescription)) }
        }.value
        finishAuto(outcome, root: root)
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

    private func finishAuto(_ outcome: Result<Int, GitError>, root: URL) {
        isAutoRunning = false
        guard root == self.root else { return }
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
                autoFailure = error.kind == .authentication ? "인증 필요" : "원격에 새 변경이 있음"
                if !didToastFailure {
                    didToastFailure = true
                    toast = SyncToast(message: "자동 동기화에 실패했습니다. 상태를 확인하세요.")
                }
            default:
                autoFailure = error.message
            }
        }
        refresh()
    }

    /// [지금 동기화]: commit → pull → push. 멈춘 자동 동기화도 이때 다시 시작한다.
    func syncNow() {
        guard let root, !isBusy else { return }
        let credentials = credentials
        let identity = GitIdentity(name: authorName, email: authorEmail)
        let typed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        run("동기화 중…") {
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

    // MARK: - clone

    /// 문서 보관 폴더(Documents/Vaults) 아래에 저장소를 복제하고 폴더 URL을 돌려준다.
    nonisolated static func clone(urlString: String, credentials: GitCredentials?) async throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "https" || url.scheme == "http" else {
            throw GitError("https:// 로 시작하는 저장소 주소를 입력하세요.")
        }
        var name = url.deletingPathExtension().lastPathComponent
        if name.isEmpty { name = "vault" }

        let vaults = try FileManager.default
            .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Vaults", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: vaults, withIntermediateDirectories: true)

        var destination = vaults.appending(path: name, directoryHint: .isDirectory)
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = vaults.appending(path: "\(name)-\(suffix)", directoryHint: .isDirectory)
            suffix += 1
        }

        let target = destination
        try await Task.detached(priority: .userInitiated) {
            do {
                try LeafGit.clone(url: trimmed, to: target, credentials: credentials)
            } catch {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
        }.value
        return destination
    }
}
