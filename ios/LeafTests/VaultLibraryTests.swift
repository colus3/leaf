import Foundation
import Testing
@testable import Leaf

/// 볼트 목록·관리, 복제 진행·취소, 원격 주소 바꾸기, 토큰 만료 표시
struct VaultLibraryTests {
    private let identity = GitIdentity(name: "T", email: "t@t")

    private func temp(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// bare 원격을 만들고 커밋 하나를 올린다.
    private func remoteWithCommit(_ base: URL, name: String, file: String = "index.md") throws -> URL {
        let bare = base.appending(path: "\(name).git")
        try LeafGit.initBare(at: bare)
        let work = base.appending(path: "\(name)-seed")
        try LeafGit.clone(url: bare.path, to: work, credentials: nil)
        try "# \(name)\n".write(to: work.appending(path: file), atomically: true, encoding: .utf8)
        _ = try LeafGit.sync(at: work, credentials: nil, identity: identity, message: "seed \(name)")
        return bare
    }

    // MARK: - 이름

    @Test func nextAvailableNameAddsNumber() {
        #expect(VaultLibrary.nextAvailableName("llm-wiki", existing: []) == "llm-wiki")
        #expect(VaultLibrary.nextAvailableName("llm-wiki", existing: ["llm-wiki"]) == "llm-wiki-2")
        #expect(VaultLibrary.nextAvailableName("llm-wiki", existing: ["LLM-Wiki", "llm-wiki-2"]) == "llm-wiki-3")
    }

    @Test func nameProblems() {
        #expect(VaultLibrary.nameProblem("", existing: []) != nil)
        #expect(VaultLibrary.nameProblem("  ", existing: []) != nil)
        #expect(VaultLibrary.nameProblem(".hidden", existing: []) != nil)
        #expect(VaultLibrary.nameProblem("a/b", existing: []) != nil)
        #expect(VaultLibrary.nameProblem("wiki", existing: ["Wiki"]) != nil)
        #expect(VaultLibrary.nameProblem("회사 위키", existing: ["wiki"]) == nil)
    }

    @Test func remoteLabels() {
        #expect(VaultLibrary.remoteLabel(nil) == "로컬 폴더")
        #expect(VaultLibrary.remoteLabel("https://gitlab.chemtopia.net/donghwan.lee/llm-wiki.git") == "gitlab.chemtopia.net/donghwan.lee/llm-wiki")
        #expect(VaultLibrary.remoteLabel("https://github.com/colus3/llm-wiki.git") == "github.com/colus3/llm-wiki")
        #expect(VaultLibrary.remoteLabel("https://gitlab.com/a/b/c") == "gitlab.com/a/b/c")
        #expect(VaultLibrary.defaultName(forRemote: "https://gitlab.com/a/llm-wiki.git") == "llm-wiki")
    }

    // MARK: - 목록

    @Test func entriesReadRemoteAndDeduplicate() throws {
        let base = try temp("leafvaults")
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = try remoteWithCommit(base, name: "remote")
        let vaults = base.appending(path: "Vaults")
        try FileManager.default.createDirectory(at: vaults, withIntermediateDirectories: true)
        let cloned = vaults.appending(path: "llm-wiki")
        try LeafGit.clone(url: bare.path, to: cloned, credentials: nil)
        let local = base.appending(path: "local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)

        let folders = VaultLibrary.clonedFolders(in: vaults)
        #expect(folders.map(\.lastPathComponent) == ["llm-wiki"])
        #expect(VaultLibrary.isCloned(cloned, vaultsDirectory: vaults))
        #expect(!VaultLibrary.isCloned(local, vaultsDirectory: vaults))

        let entries = VaultLibrary.entries(cloned: folders, opened: [local, cloned])
        #expect(entries.count == 2)
        #expect(entries[0].origin == .cloned && entries[0].remoteURL == bare.path)
        #expect(entries[1].origin == .opened && entries[1].remoteLabel == "로컬 폴더")
    }

    @Test func rememberAndForgetFolders() throws {
        let base = try temp("leafremember")
        defer { try? FileManager.default.removeItem(at: base) }
        let defaults = UserDefaults(suiteName: "leaf-test-\(UUID())")!
        let a = base.appending(path: "a"), b = base.appending(path: "b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        VaultLibrary.remember(a, defaults: defaults)
        VaultLibrary.remember(b, defaults: defaults)
        VaultLibrary.remember(a, defaults: defaults) // 같은 폴더는 한 번만
        #expect(VaultLibrary.rememberedFolders(defaults: defaults).map(\.lastPathComponent) == ["b", "a"])
        VaultLibrary.forget(b, defaults: defaults)
        #expect(VaultLibrary.rememberedFolders(defaults: defaults).map(\.lastPathComponent) == ["a"])
    }

    @Test func pendingWorkCountsChangesAndUnpushedCommits() throws {
        let base = try temp("leafpending")
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = try remoteWithCommit(base, name: "remote")
        let repo = base.appending(path: "repo")
        try LeafGit.clone(url: bare.path, to: repo, credentials: nil)
        #expect(VaultLibrary.pendingWork(at: repo).isEmpty)

        try "a\n".write(to: repo.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: repo, message: "a", identity: identity)
        try "b\n".write(to: repo.appending(path: "b.md"), atomically: true, encoding: .utf8)
        try "c\n".write(to: repo.appending(path: "c.md"), atomically: true, encoding: .utf8)
        let work = VaultLibrary.pendingWork(at: repo)
        #expect(work == VaultPendingWork(changes: 2, unpushed: 1))
        #expect(work.warning == "커밋하지 않은 변경 2개, push하지 않은 커밋 1개가 함께 사라집니다.")
        #expect(VaultLibrary.pendingWork(at: base).isEmpty) // git 저장소가 아님
    }

    // MARK: - 복제 진행·취소

    @Test func progressIsThrottled() {
        let counter = Counter()
        let progress = GitProgress(interval: 10) { _ in counter.add() }
        progress.report(.receiving(received: 1, total: 100, bytes: 10)) // 첫 단계 → 알림
        for i in 2..<99 { progress.report(.receiving(received: i, total: 100, bytes: i * 10)) } // 버림
        progress.report(.receiving(received: 100, total: 100, bytes: 1000)) // 끝 → 알림
        progress.report(.checkingOut(done: 1, total: 5)) // 단계 바뀜 → 알림
        progress.report(.checkingOut(done: 2, total: 5)) // 버림
        #expect(counter.value == 3)
    }

    @Test func progressText() {
        #expect(GitProgress.Phase.receiving(received: 1234, total: 12963, bytes: 5_452_595).text == "객체 받는 중 1234/12963 (5.2MB)")
        #expect(GitProgress.Phase.checkingOut(done: 300, total: 765).text == "파일 풀어 놓는 중 300/765")
        #expect(GitProgress.bytes(512 * 1024) == "512KB")
    }

    @Test func cloneReportsCheckoutProgress() throws {
        let base = try temp("leafprogress")
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = try remoteWithCommit(base, name: "remote")
        let phases = PhaseLog()
        let progress = GitProgress(interval: 0) { phases.add($0) }
        try LeafGit.clone(url: bare.path, to: base.appending(path: "x"), credentials: nil, progress: progress)
        #expect(phases.values.first == .connecting)
        #expect(phases.values.contains { if case .checkingOut = $0 { true } else { false } })
    }

    @Test func cancelledCloneThrowsAndFolderCanBeRemoved() throws {
        let base = try temp("leafcancel")
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = try remoteWithCommit(base, name: "remote")
        let progress = GitProgress { _ in }
        progress.cancel()
        let target = base.appending(path: "x")
        do {
            try LeafGit.clone(url: bare.path, to: target, credentials: nil, progress: progress)
            Issue.record("취소되어야 한다")
        } catch let error as GitError {
            #expect(error.kind == .cancelled)
        }
    }

    // MARK: - 원격 주소 바꾸기

    @Test func probeDetectsUnrelatedHistoryAndSetURLSwitchesOrigin() throws {
        let base = try temp("leafprobe")
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try remoteWithCommit(base, name: "original")
        let other = try remoteWithCommit(base, name: "other", file: "other.md")
        let repo = base.appending(path: "repo")
        try LeafGit.clone(url: original.path, to: repo, credentials: nil)

        // 같은 기록을 가진 새 원격 (원래 원격을 복사한 것처럼): 원래 원격 자체로 확인
        let same = try LeafGit.probeRemote(at: repo, url: original.path, credentials: nil)
        #expect(same.sharesHistory == true)
        #expect(same.branchCount == 1)

        let unrelated = try LeafGit.probeRemote(at: repo, url: other.path, credentials: nil)
        #expect(unrelated.sharesHistory == false)
        // 확인만 했으므로 origin 과 추적 브랜치는 그대로다
        #expect(LeafGit.remoteURL(at: repo) == original.path)
        #expect(try LeafGit.status(at: repo).ahead == 0)

        let empty = base.appending(path: "empty.git")
        try LeafGit.initBare(at: empty)
        #expect(try LeafGit.probeRemote(at: repo, url: empty.path, credentials: nil).sharesHistory == nil)

        // 바꾸면 origin 이 바뀌고, prune fetch 로 추적 브랜치가 새 원격을 따른다
        try LeafGit.setRemoteURL(at: repo, url: other.path)
        try LeafGit.setRepoConnection(at: repo, id: "gitlab.example.com/me")
        try LeafGit.fetch(at: repo, credentials: nil, prune: true)
        #expect(LeafGit.remoteURL(at: repo) == other.path)
        #expect(LeafGit.repoConnection(at: repo) == "gitlab.example.com/me")
        #expect(try LeafGit.status(at: repo).behind == 1)
    }

    // MARK: - 토큰 만료 줄

    @Test func tokenExpiryStates() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let soon = Int64(now.timeIntervalSince1970) + 2 * 3_600
        let far = Int64(now.timeIntervalSince1970) + 30 * 86_400

        let refreshable = GitTokenSet(accessToken: "a", refreshToken: "r", expiresAt: soon)
        #expect(TokenExpiryText.state(tokens: refreshable, canRefresh: true, refreshFailed: false, now: now) == .autoRefresh("2시간 후"))
        // 갱신이 실패하면 갱신 토큰이 있어도 다시 연결
        #expect(TokenExpiryText.state(tokens: refreshable, canRefresh: true, refreshFailed: true, now: now) == .reconnect("2시간 후"))
        // 갱신 토큰이 없고 만료가 가까우면 다시 연결
        let plain = GitTokenSet(accessToken: "a", expiresAt: soon)
        #expect(TokenExpiryText.state(tokens: plain, canRefresh: false, refreshFailed: false, now: now) == .reconnect("2시간 후 만료"))
        // 갱신 토큰이 없어도 여유가 있으면 남은 시간만
        let longLived = GitTokenSet(accessToken: "a", expiresAt: far)
        #expect(TokenExpiryText.state(tokens: longLived, canRefresh: false, refreshFailed: false, now: now) == .expiresIn("30일 후"))
        // 갱신 토큰 자체가 만료되었으면 자동 갱신이 아니다
        let deadRefresh = GitTokenSet(accessToken: "a", refreshToken: "r", expiresAt: soon, refreshTokenExpiresAt: Int64(now.timeIntervalSince1970) - 1)
        #expect(TokenExpiryText.state(tokens: deadRefresh, canRefresh: true, refreshFailed: false, now: now) == .reconnect("2시간 후 만료"))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [GitProgress.Phase] = []
    func add(_ phase: GitProgress.Phase) { lock.withLock { phases.append(phase) } }
    var values: [GitProgress.Phase] { lock.withLock { phases } }
}
