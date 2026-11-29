import Foundation
import Testing
@testable import Leaf

/// 회귀: 복제 직후 status가 아직 없을 때 자동 pull이 토큰 없이 나가 "인증 필요"가 뜨던 문제.
/// git 동작은 status가 아니라 볼트의 origin 주소로 Keychain을 직접 찾아야 한다.
struct SyncCredentialTests {
    private func makeRepo(origin: String?) throws -> (base: URL, repo: URL) {
        let base = FileManager.default.temporaryDirectory.appending(path: "leafcred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let bare = base.appending(path: "remote.git")
        try LeafGit.initBare(at: bare)
        let repo = base.appending(path: "repo")
        try LeafGit.clone(url: bare.path, to: repo, credentials: nil)
        // origin 주소를 원하는 값으로 바꾸거나(https) 지운다(로컬 저장소).
        let config = repo.appending(path: ".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        if let origin {
            text = text.replacingOccurrences(of: "url = \(bare.path)", with: "url = \(origin)")
        } else if let range = text.range(of: "[remote \"origin\"]") {
            text = String(text[..<range.lowerBound])
        }
        try text.write(to: config, atomically: true, encoding: .utf8)
        return (base, repo)
    }

    @Test func remoteURLIsReadWithoutStatus() throws {
        let (base, repo) = try makeRepo(origin: "https://github.com/someone/private.git")
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(LeafGit.remoteURL(at: repo) == "https://github.com/someone/private.git")
        #expect(LeafGit.remoteURL(at: base) == nil) // 저장소가 아님
    }

    @Test func localRepoWithoutOriginHasNoRemote() throws {
        let (base, repo) = try makeRepo(origin: nil)
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(LeafGit.isRepository(at: repo))
        #expect(LeafGit.remoteURL(at: repo) == nil)
        #expect(SyncModel.credentials(for: repo) == nil)
    }

    @Test func credentialsComeFromVaultOrigin() throws {
        let host = "leaf-test-\(UUID().uuidString.prefix(8).lowercased()).invalid"
        let (base, repo) = try makeRepo(origin: "https://\(host)/someone/private.git")
        defer {
            try? FileManager.default.removeItem(at: base)
            GitKeychain.delete(host: host)
        }
        let saved = GitCredentials(username: "someone", token: "test-token")
        GitKeychain.save(saved, host: host)
        // Keychain을 쓸 수 없는 환경(호스트 앱 없음 등)이면 확인할 수 없다.
        guard GitKeychain.load(host: host) != nil else { return }
        #expect(SyncModel.credentials(for: repo) == saved)
    }

    /// attach가 이전 볼트의 status를 남기지 않아야 한다.
    @MainActor @Test func attachClearsPreviousStatus() async throws {
        let (baseA, repoA) = try makeRepo(origin: "https://leaf-test.invalid/someone/a.git")
        let (baseB, repoB) = try makeRepo(origin: nil)
        defer {
            try? FileManager.default.removeItem(at: baseA)
            try? FileManager.default.removeItem(at: baseB)
        }
        let sync = SyncModel()
        sync.attach(root: repoA)
        for _ in 0..<100 where sync.status == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sync.status?.remoteURL == "https://leaf-test.invalid/someone/a.git")

        sync.attach(root: repoB)
        #expect(sync.status == nil)
        #expect(sync.remoteHost == nil)
    }

    /// 받기 실패를 "올리지 못함"으로 보여 주던 문제: 제목은 실제로 실패한 동작을 따라야 한다.
    @Test func failureTitleFollowsAction() {
        #expect(AutoSyncFailure(action: .receive, kind: .authentication, reason: "인증 필요").title == "받지 못함")
        #expect(AutoSyncFailure(action: .sync, kind: .rejected, reason: "원격에 새 변경이 있음").title == "올리지 못함")
        #expect(AutoSyncFailure(action: .sync, kind: .authentication, reason: "인증 필요").title == "동기화 실패")
    }
}
