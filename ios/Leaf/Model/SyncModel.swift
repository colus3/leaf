import Foundation
import Observation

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
        refresh()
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
