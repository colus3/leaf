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

        #expect(try LeafGit.pull(at: b, credentials: nil) == .fastForwarded)
        #expect(try String(contentsOf: b.appending(path: "index.md"), encoding: .utf8) == "# hi 2\n")
        #expect(try LeafGit.pull(at: b, credentials: nil) == .upToDate)

        // 갈라진 경우: b와 a가 각각 커밋
        try "b\n".write(to: b.appending(path: "b.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: b, message: "b", identity: identity)
        try "a\n".write(to: a.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: a, message: "a", identity: identity)
        try LeafGit.push(at: a, credentials: nil)
        #expect(throws: GitError.self) { try LeafGit.pull(at: b, credentials: nil) }
    }
}
