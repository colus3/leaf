import Foundation
import Testing
import libgit2
@testable import Leaf

/// OS·Office 부산물 파일 규칙: 사이드바·검색에서 숨기고, git에 새로 올리지 않는다.
struct JunkFilesTests {
    @Test func rules() {
        // 사이드바·검색에서 숨김
        for name in ["~$표.xlsx", "~$report.docx", "Thumbs.db", "thumbs.db", "desktop.ini", "Desktop.ini", ".DS_Store", ".~lock.표.xlsx#", ".hidden"] {
            #expect(JunkFiles.isHiddenInVault(name: name), "\(name)")
        }
        for name in ["표.xlsx", "index.md", "a~$b.md", "Thumbs.db.md"] {
            #expect(!JunkFiles.isHiddenInVault(name: name), "\(name)")
        }

        // git에 새로 올리지 않음 (경로의 마지막 이름으로 판단)
        for path in ["~$표.xlsx", "docs/~$표.pptx", ".~lock.표.xlsx#", "a/b/.~lock.x.docx#", ".DS_Store", "sub/.DS_Store", "Thumbs.db", "sub/THUMBS.DB", "desktop.ini"] {
            #expect(JunkFiles.isUnstageable(path: path), "\(path)")
        }
        for path in ["표.xlsx", "~/note.md", ".~lock.x.docx", "lock#", ".gitignore", "~$dir/real.md"] {
            #expect(!JunkFiles.isUnstageable(path: path), "\(path)")
        }
    }

    @Test func scannerHidesJunk() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafjunk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["index.md", "표.xlsx", "~$표.xlsx", "Thumbs.db", "desktop.ini", ".DS_Store", "sub/~$note.md", "sub/c.md"] {
            try "x\n".write(to: root.appending(path: name), atomically: true, encoding: .utf8)
        }
        let snapshot = VaultScanner.scan(root: root.resolvingSymlinksInPath())
        #expect(snapshot.pagePaths.sorted() == ["index.md", "sub/c.md", "표.xlsx"])
        #expect(snapshot.texts.keys.allSatisfy { !$0.lastPathComponent.hasPrefix("~$") })
    }

    @Test func commitAllSkipsUntrackedJunk() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "leafjunkgit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bare = base.appending(path: "remote.git")
        try LeafGit.initBare(at: bare)
        let repo = base.appending(path: "a")
        try LeafGit.clone(url: bare.path, to: repo, credentials: nil)
        let identity = GitIdentity(name: "T", email: "t@t")

        // untracked 부산물은 변경으로 세지 않는다.
        try "old\n".write(to: repo.appending(path: "Thumbs.db"), atomically: true, encoding: .utf8)
        #expect(try LeafGit.status(at: repo).isClean)
        // 예전에 다른 도구로 커밋된 부산물을 흉내 낸다: libgit2로 직접 인덱스에 넣는다.
        try forceAdd("Thumbs.db", in: repo)
        try "# hi\n".write(to: repo.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try LeafGit.commitAll(at: repo, message: "first", identity: identity)
        #expect(try LeafGit.status(at: repo).isClean)

        // 부산물만 새로 생기면 변경이 없다.
        try FileManager.default.createDirectory(at: repo.appending(path: "docs"), withIntermediateDirectories: true)
        for name in ["~$표.xlsx", "docs/~$발표.pptx", ".~lock.표.xlsx#", ".DS_Store", "docs/Thumbs.db"] {
            try "lock\n".write(to: repo.appending(path: name), atomically: true, encoding: .utf8)
        }
        #expect(try LeafGit.status(at: repo).isClean)
        #expect(throws: GitError.self) { try LeafGit.commitAll(at: repo, message: "junk only", identity: identity) }

        // 진짜 문서와 같이 있으면 문서만 커밋된다.
        try "x\n".write(to: repo.appending(path: "docs/표.md"), atomically: true, encoding: .utf8)
        #expect(try LeafGit.status(at: repo).changes.map(\.path) == ["docs/표.md"])
        try LeafGit.commitAll(at: repo, message: "doc", identity: identity)
        #expect(try LeafGit.status(at: repo).isClean)

        // 추적 중인 Thumbs.db를 고치면 변경으로 잡히고 커밋된다.
        try "new\n".write(to: repo.appending(path: "Thumbs.db"), atomically: true, encoding: .utf8)
        #expect(try LeafGit.status(at: repo).changes.map(\.path) == ["Thumbs.db"])
        try LeafGit.commitAll(at: repo, message: "thumbs", identity: identity)
        #expect(try LeafGit.status(at: repo).isClean)
    }

    private func forceAdd(_ path: String, in directory: URL) throws {
        var repo: OpaquePointer?
        #expect(git_repository_open(&repo, directory.path) == 0)
        defer { git_repository_free(repo) }
        var index: OpaquePointer?
        #expect(git_repository_index(&index, repo) == 0)
        defer { git_index_free(index) }
        #expect(git_index_add_bypath(index, path) == 0)
        #expect(git_index_write(index) == 0)
    }
}
