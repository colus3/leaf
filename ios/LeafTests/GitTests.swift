import Foundation
import Testing
@testable import Leaf

/// 로컬 bare 저장소를 원격으로 삼아 clone → commit → push → pull(fast-forward)을 확인한다.
struct GitTests {
    @Test func cloneCommitPushPull() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "leafgit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let bare = base.appending(path: "remote.git")
        try LeafGit.initBare(at: bare)

        let a = base.appending(path: "a")
        let b = base.appending(path: "b")
        let identity = GitIdentity(name: "T", email: "t@t")

        try LeafGit.clone(url: bare.path, to: a, credentials: nil)
        try "# hi [[x]]\n".write(to: a.appending(path: "index.md"), atomically: true, encoding: .utf8)
        var status = try LeafGit.status(at: a)
        #expect(status.changes.map(\.path) == ["index.md"])
        try LeafGit.commitAll(at: a, message: "first", identity: identity)
        #expect(throws: GitError.self) { try LeafGit.commitAll(at: a, message: "again", identity: identity) }
        try LeafGit.push(at: a, credentials: nil)
        status = try LeafGit.status(at: a)
        #expect(status.isClean)
        #expect(status.ahead == 0 && status.behind == 0)

        try LeafGit.clone(url: bare.path, to: b, credentials: nil)
        #expect(FileManager.default.fileExists(atPath: b.appending(path: "index.md").path))

        try "# hi 2\n".write(to: a.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "second", identity: identity)
        try LeafGit.push(at: a, credentials: nil)

        #expect(try LeafGit.pull(at: b, credentials: nil, identity: identity) == .fastForwarded(files: 1))
        #expect(try String(contentsOf: b.appending(path: "index.md"), encoding: .utf8) == "# hi 2\n")
        #expect(try LeafGit.pull(at: b, credentials: nil, identity: identity) == .upToDate)

        // 갈라진 경우: b와 a가 각각 커밋
        try "b\n".write(to: b.appending(path: "b.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: b, message: "b", identity: identity)
        try "a\n".write(to: a.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "a", identity: identity)
        try LeafGit.push(at: a, credentials: nil)
        // 서로 다른 파일을 바꿨으므로 병합 커밋이 만들어진다.
        #expect(try LeafGit.pull(at: b, credentials: nil, identity: identity) == .merged(files: 1))
        #expect(FileManager.default.fileExists(atPath: b.appending(path: "a.md").path))
        try LeafGit.push(at: b, credentials: nil)

        // 같은 파일의 같은 줄을 바꾸면 충돌: 작업 트리는 그대로, 충돌 파일 목록이 에러에 담긴다.
        _ = try LeafGit.pull(at: a, credentials: nil, identity: identity)
        try "from a\n".write(to: a.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "a2", identity: identity)
        try "from b\n".write(to: b.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: b, message: "b2", identity: identity)
        try LeafGit.push(at: a, credentials: nil)
        do {
            _ = try LeafGit.pull(at: b, credentials: nil, identity: identity)
            Issue.record("충돌이 나야 한다")
        } catch let error as GitError {
            #expect(error.kind == .conflict)
            #expect(error.files == ["index.md"])
        }
        #expect(try String(contentsOf: b.appending(path: "index.md"), encoding: .utf8) == "from b\n")

        // 커밋 안 된 로컬 변경이 겹치면 local_changes
        let c = base.appending(path: "c")
        try LeafGit.clone(url: bare.path, to: c, credentials: nil)
        try "a edit\n".write(to: a.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "a3", identity: identity)
        try LeafGit.push(at: a, credentials: nil)
        try "c local\n".write(to: c.appending(path: "a.md"), atomically: true, encoding: .utf8)
        do {
            _ = try LeafGit.pull(at: c, credentials: nil, identity: identity)
            Issue.record("local_changes가 나야 한다")
        } catch let error as GitError {
            #expect(error.kind == .localChanges)
            #expect(error.files == ["a.md"])
        }
        #expect(try String(contentsOf: c.appending(path: "a.md"), encoding: .utf8) == "c local\n")

    }

    /// sync: 로컬 변경 commit → 갈라진 원격과 병합 → push. 거절된 push는 `.rejected`.
    @Test func syncMergesAndPushes() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "leafsync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = base.appending(path: "remote.git")
        try LeafGit.initBare(at: bare)
        let a = base.appending(path: "a"), b = base.appending(path: "b")
        let id = GitIdentity(name: "T", email: "t@t")

        try LeafGit.clone(url: bare.path, to: a, credentials: nil)
        try "base\n".write(to: a.appending(path: "base.md"), atomically: true, encoding: .utf8)
        let first = try LeafGit.sync(at: a, credentials: nil, identity: id, message: "first")
        #expect(first.committed && first.pushedCommits == 1)
        try LeafGit.clone(url: bare.path, to: b, credentials: nil)

        // 아무것도 없으면 전부 0
        #expect(try LeafGit.sync(at: a, credentials: nil, identity: id, message: nil) == GitSyncOutcome())

        // a가 먼저 올리고, b는 다른 파일을 바꿔 sync → 병합 후 push
        try "a\n".write(to: a.appending(path: "a.md"), atomically: true, encoding: .utf8)
        _ = try LeafGit.sync(at: a, credentials: nil, identity: id, message: nil)
        try "b\n".write(to: b.appending(path: "b.md"), atomically: true, encoding: .utf8)
        let outcome = try LeafGit.sync(at: b, credentials: nil, identity: id, message: nil)
        #expect(outcome.committed && outcome.merged && outcome.receivedFiles == 1 && outcome.pushedCommits == 2)
        #expect(outcome.commitMessage == "Update b.md")

        // pull 없이 직접 push하면 원격이 앞서 있어 rejected
        try "a2\n".write(to: a.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "a2", identity: id)
        do {
            try LeafGit.push(at: a, credentials: nil)
            Issue.record("원격이 앞서 있으니 거절되어야 한다")
        } catch let error as GitError {
            #expect(error.kind == .rejected)
        }
    }
}
