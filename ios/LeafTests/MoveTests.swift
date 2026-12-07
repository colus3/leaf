import Foundation
import Testing
@testable import Leaf

/// 문서 이동 규칙(VaultMover) 테스트. 규칙은 core/README.md의 이동 규칙과 같다.
struct MoveTests {
    /// 임시 볼트: 경로 → 내용. 폴더만 만들려면 "dir/"처럼 끝에 /를 붙인다.
    final class Vault {
        let root: URL
        init(_ files: [String: String]) throws {
            let base = FileManager.default.temporaryDirectory.appending(path: "leafmove-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            root = base.resolvingSymlinksInPath().standardizedFileURL
            for (path, content) in files {
                let url = root.appending(path: path)
                if path.hasSuffix("/") {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    continue
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        func read(_ path: String) -> String? { try? String(contentsOf: root.appending(path: path), encoding: .utf8) }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appending(path: path).path) }
        @discardableResult
        func move(_ source: String, to folder: String, updateLinks: Bool = true) throws -> VaultMover.Plan {
            try VaultMover.move(root: root, source: source, toFolder: folder, updateLinks: updateLinks)
        }
    }

    // MARK: - markdown 상대 링크

    @Test func relativeLinksFromOtherDocuments() throws {
        let v = try Vault([
            "b.md": "# B\n",
            "notes/a.md": "[B](../b.md#h) 그리고 [확장자 없음](../b) ![](../b.md \"제목\")\n",
            "c.md": "[B](b.md) [절대](/b.md) [./](./b.md)\n",
            "notes/": "",
        ])
        try v.move("b.md", to: "notes")
        #expect(v.exists("notes/b.md"))
        #expect(v.read("notes/a.md") == "[B](b.md#h) 그리고 [확장자 없음](b) ![](b.md \"제목\")\n")
        #expect(v.read("c.md") == "[B](notes/b.md) [절대](/notes/b.md) [./](./notes/b.md)\n")
    }

    @Test func relativeLinksInsideMovedDocument() throws {
        let v = try Vault([
            "b.md": "[A](notes/a.md) ![그림](img/p.png) [밖](https://example.com/x.md) [헤딩](#h)\n",
            "notes/a.md": "# A\n",
            "img/p.png": "png",
        ])
        let plan = try v.move("b.md", to: "notes")
        #expect(v.read("notes/b.md") == "[A](a.md) ![그림](../img/p.png) [밖](https://example.com/x.md) [헤딩](#h)\n")
        #expect(plan.documentCount == 1)
        #expect(plan.linkCount == 2)
    }

    @Test func percentEncodedAndSpacedPaths() throws {
        let v = try Vault([
            "my doc.md": "# x\n",
            "a/x.md": "[인코딩](../my%20doc.md) [꺾쇠](<../my doc.md>)\n",
            "dest/": "",
        ])
        try v.move("my doc.md", to: "dest")
        #expect(v.read("a/x.md") == "[인코딩](../dest/my%20doc.md) [꺾쇠](<../dest/my%20doc.md>)\n")
    }

    // MARK: - 위키링크

    @Test func pathWikilinks() throws {
        let v = try Vault([
            "dir/name.md": "# N\n",
            "dir/pic.png": "png",
            "other/": "",
            "a.md": "[[dir/name]] [[dir/name|별칭]] [[dir/name#헤딩]] [[dir/name.md]] ![[dir/pic.png]] [[name]]\n",
        ])
        try v.move("dir/name.md", to: "other")
        // 이름만 쓴 [[name]]은 계속 같은 문서로 해석되므로 그대로 둔다.
        #expect(v.read("a.md") == "[[other/name]] [[other/name|별칭]] [[other/name#헤딩]] [[other/name.md]] ![[dir/pic.png]] [[name]]\n")
    }

    @Test func nameWikilinkTieMovesToMinimalSuffix() throws {
        // [[note]]는 같은 깊이에서 사전순으로 a/note.md. a/note.md를 더 깊이 옮기면 b/note.md가 이기므로 고친다.
        let v = try Vault([
            "a/note.md": "# A\n",
            "b/note.md": "# B\n",
            "a/deep/": "",
            "x.md": "[[note]] [[note|별칭]] [[b/note]]\n",
        ])
        let preview = try VaultMover.plan(root: v.root, source: "a/note.md", toFolder: "a/deep")
        #expect(preview.linkCount == 2)
        try v.move("a/note.md", to: "a/deep")
        #expect(v.read("x.md") == "[[deep/note]] [[deep/note|별칭]] [[b/note]]\n")
    }

    @Test func nameWikilinkToUnmovedDocumentStolenByTie() throws {
        // [[note]]는 p/note.md. q/r/note.md를 루트로 옮기면 루트 쪽이 이기므로 p/note로 고친다.
        let v = try Vault([
            "p/note.md": "# P\n",
            "q/r/note.md": "# R\n",
            "x.md": "[[note]]\n",
        ])
        try v.move("q/r/note.md", to: "")
        #expect(v.exists("note.md"))
        #expect(v.read("x.md") == "[[p/note]]\n")
    }

    @Test func aliasWikilinkUntouched() throws {
        let v = try Vault([
            "dir/doc.md": "---\naliases: [별명]\n---\n# D\n",
            "dest/": "",
            "x.md": "[[별명]]\n",
        ])
        let plan = try v.move("dir/doc.md", to: "dest")
        #expect(plan.linkCount == 0)
        #expect(v.read("x.md") == "[[별명]]\n")
    }

    // MARK: - 폴더 이동

    @Test func movingFolder() throws {
        let v = try Vault([
            "p/dir/a.md": "[B](b.md) [[b]] [루트](../../top.md) [[dir/b]] [[p/dir/b]]\n",
            "p/dir/b.md": "# B\n",
            "p/dir/sub/c.md": "[A](../a.md)\n",
            "top.md": "[A](p/dir/a.md) [[p/dir/sub/c]] [[dir/sub/c]] [[c]]\n",
            "archive/": "",
        ])
        let plan = try v.move("p/dir", to: "archive")
        #expect(plan.isDirectory)
        #expect(plan.destination == "archive/dir")
        #expect(!v.exists("p/dir"))
        // 폴더 안끼리의 상대 링크와, 경로 접미사(dir/b)·이름으로 계속 같은 문서를 가리키는 위키링크는 그대로 둔다.
        #expect(v.read("archive/dir/a.md") == "[B](b.md) [[b]] [루트](../../top.md) [[dir/b]] [[archive/dir/b]]\n")
        #expect(v.read("archive/dir/sub/c.md") == "[A](../a.md)\n")
        #expect(v.read("top.md") == "[A](archive/dir/a.md) [[archive/dir/sub/c]] [[dir/sub/c]] [[c]]\n")
    }

    // MARK: - 코드와 외부 URL

    @Test func codeIsUntouched() throws {
        let v = try Vault([
            "b.md": "# B\n",
            "dest/": "",
            "x.md": "`[[b]]` `[B](b.md)`\n```\n[B](b.md)\n[[dir/b]]\n```\n[B](b.md) [웹](http://b.md)\n",
        ])
        try v.move("b.md", to: "dest")
        #expect(v.read("x.md") == "`[[b]]` `[B](b.md)`\n```\n[B](b.md)\n[[dir/b]]\n```\n[B](dest/b.md) [웹](http://b.md)\n")
    }

    // MARK: - 미리 보기, 링크 그대로

    @Test func previewDoesNotMove() throws {
        let v = try Vault([
            "b.md": "# B\n",
            "dest/": "",
            "x.md": "[B](b.md) [[b]]\n",
            "y.md": "[B](./b.md)\n",
        ])
        let plan = try VaultMover.plan(root: v.root, source: "b.md", toFolder: "dest")
        #expect(plan.documentCount == 2)
        #expect(plan.linkCount == 2)
        #expect(plan.destination == "dest/b.md")
        #expect(v.exists("b.md"))
        #expect(v.read("x.md") == "[B](b.md) [[b]]\n")
    }

    @Test func moveWithoutUpdatingLinks() throws {
        let v = try Vault(["b.md": "# B\n", "dest/": "", "x.md": "[B](b.md)\n"])
        try v.move("b.md", to: "dest", updateLinks: false)
        #expect(v.exists("dest/b.md"))
        #expect(v.read("x.md") == "[B](b.md)\n")
    }

    // MARK: - 거절

    @Test func rejections() throws {
        let v = try Vault([
            "a.md": "# A\n",
            "dest/a.md": "# 다른 A\n",
            "dir/sub/c.md": "# C\n",
            ".git/config": "x",
        ])
        func rejects(_ source: String, _ folder: String) -> Bool {
            (try? VaultMover.plan(root: v.root, source: source, toFolder: folder)) == nil
        }
        #expect(rejects("a.md", "dest"))            // 같은 이름이 있음
        #expect(rejects("a.md", ""))                // 같은 폴더 (자기 자신과 같은 이름)
        #expect(rejects("dir", "dir"))              // 자기 자신으로
        #expect(rejects("dir", "dir/sub"))          // 자기 하위로
        #expect(rejects("a.md", "../"))             // 볼트 밖
        #expect(rejects("../a.md", "dest"))         // 볼트 밖 원본
        #expect(rejects(".git", "dest"))            // .git
        #expect(rejects("a.md", ".git"))            // .git 안으로
        #expect(rejects("missing.md", "dest"))      // 없는 원본
        #expect(rejects("a.md", "nowhere"))         // 없는 대상 폴더
        #expect(rejects("a.md", "dir/sub/c.md"))    // 대상이 파일
        #expect(rejects("", "dest"))                // 볼트 루트
        #expect(!rejects("dir/sub", ""))            // 하위 폴더를 루트로는 된다
    }

    @Test func rejectsCaseInsensitiveDuplicate() throws {
        let v = try Vault(["Note.md": "# A\n", "dest/note.md": "# B\n"])
        #expect((try? VaultMover.plan(root: v.root, source: "Note.md", toFolder: "dest")) == nil)
    }

    // MARK: - 보조 함수

    @Test func relativePathHelper() {
        let root = "/v"
        func rel(_ folder: String, _ file: String) -> String {
            VaultMover.relativePath(from: URL(filePath: root + folder, directoryHint: .isDirectory), to: URL(filePath: root + "/" + file), rootPath: root)
        }
        #expect(rel("", "a/b.md") == "a/b.md")
        #expect(rel("/a", "a/b.md") == "b.md")
        #expect(rel("/a/c", "a/b.md") == "../b.md")
        #expect(rel("/x/y", "a/b.md") == "../../a/b.md")
    }

    @Test func encoding() {
        #expect(VaultMover.encode("a b(1).md", likeOriginal: "x") == "a%20b%281%29.md")
        #expect(VaultMover.encode("한 글.md", likeOriginal: "%20") == "%ED%95%9C%20%EA%B8%80.md")
    }
}
