import Foundation
import Testing
@testable import Leaf

/// 실제 GitHub(HTTPS + PAT) 검증. 환경변수 LEAF_TEST_TOKEN이 있을 때만 실행한다 (토큰은 코드·로그에 남기지 않는다).
///   TEST_RUNNER_LEAF_TEST_TOKEN=$(gh auth token) xcodebuild test -only-testing:LeafTests/RemoteGitTests ...
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LEAF_TEST_TOKEN"] != nil))
struct RemoteGitTests {
    static let url = "https://github.com/colus3/leaf-test-vault.git"
    let identity = GitIdentity(name: "Leaf Test", email: "leaf-test@example.invalid")

    private var credentials: GitCredentials {
        GitCredentials(username: "colus3", token: ProcessInfo.processInfo.environment["LEAF_TEST_TOKEN"] ?? "")
    }

    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "leafremote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func cloneCommitPushAndVerify() throws {
        let base = try temp()
        defer { try? FileManager.default.removeItem(at: base) }
        let a = base.appending(path: "a")
        let b = base.appending(path: "b")

        try LeafGit.clone(url: Self.url, to: a, credentials: credentials)
        let status = try LeafGit.status(at: a)
        #expect(status.branch == "main")
        #expect(status.isClean)

        let name = "ios-test-\(UUID().uuidString.prefix(8)).md"
        try "# iOS test\n\(Date())\n".write(to: a.appending(path: name), atomically: true, encoding: .utf8)
        #expect(try LeafGit.status(at: a).changes.map(\.path) == [name])
        try LeafGit.commitAll(at: a, message: "Add \(name)", identity: identity)
        try pushWithRetry(a)

        try LeafGit.clone(url: Self.url, to: b, credentials: credentials)
        #expect(FileManager.default.fileExists(atPath: b.appending(path: name).path))
    }

    /// 원격이 앞서 있어 push가 거절되면 pull(병합) 후 다시 push하는 흐름
    private func pushWithRetry(_ dir: URL) throws {
        do {
            try LeafGit.push(at: dir, credentials: credentials)
        } catch let error as GitError {
            // non-fast-forward 등: pull 후 한 번 더 시도
            _ = try LeafGit.pull(at: dir, credentials: credentials, identity: identity)
            try LeafGit.push(at: dir, credentials: credentials)
            print("push 재시도 성공 (첫 시도 오류 종류: \(error.kind))")
        }
    }

    @Test func wrongTokenIsAuthError() throws {
        let base = try temp()
        defer { try? FileManager.default.removeItem(at: base) }
        let a = base.appending(path: "a")
        try LeafGit.clone(url: Self.url, to: a, credentials: credentials)
        let bad = GitCredentials(username: "colus3", token: "ghp_invalid0000000000000000000000000000")
        do {
            _ = try LeafGit.pull(at: a, credentials: bad, identity: identity)
            Issue.record("인증 오류가 나야 한다")
        } catch let error as GitError {
            #expect(error.kind == .authentication)
        }
    }

    @Test func unknownHostIsNetworkError() throws {
        let base = try temp()
        defer { try? FileManager.default.removeItem(at: base) }
        do {
            try LeafGit.clone(url: "https://no-such-host.leaf-test.invalid/x/y.git", to: base.appending(path: "x"), credentials: nil)
            Issue.record("네트워크 오류가 나야 한다")
        } catch let error as GitError {
            #expect(error.kind == .network, "kind=\(error.kind) message=\(error.message)")
        }
    }
}
