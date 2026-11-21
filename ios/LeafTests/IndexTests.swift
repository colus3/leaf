import Foundation
import Testing
@testable import Leaf

struct IndexTests {
    @Test func backlinksAndSearch() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafidx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "# A\n[[B]] 와 [[sub/c#헤딩|별칭]]\n".write(to: root.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try "# B\n[A](a.md) 링크, 검색어 Needle\n".write(to: root.appending(path: "b.md"), atomically: true, encoding: .utf8)
        try "# C\n".write(to: root.appending(path: "sub/c.md"), atomically: true, encoding: .utf8)

        let resolved = root.resolvingSymlinksInPath()
        let snapshot = VaultScanner.scan(root: resolved)
        let b = snapshot.files.first { $0.name == "b.md" }!.url.standardizedFileURL
        let a = snapshot.files.first { $0.name == "a.md" }!.url.standardizedFileURL
        let c = snapshot.files.first { $0.name == "c.md" }!.url.standardizedFileURL
        #expect(snapshot.backlinks[b]?.map(\.source.lastPathComponent) == ["a.md"])
        #expect(snapshot.backlinks[c]?.count == 1)
        #expect(snapshot.backlinks[a]?.map(\.source.lastPathComponent) == ["b.md"])
        // 접미사 키: 경로 일부로도 해석, 코드 안 링크는 무시
        #expect(VaultScanner.resolveWikilink("./Sub/C", in: snapshot.linkIndex)?.lastPathComponent == "c.md")
        try "`[[A]]`\n```\n[[A]]\n```\n".write(to: root.appending(path: "code.md"), atomically: true, encoding: .utf8)
        let again = VaultScanner.scan(root: resolved)
        #expect(again.backlinks[a]?.map(\.source.lastPathComponent) == ["b.md"])
        #expect(VaultScanner.search("needle", texts: snapshot.texts).map(\.url.lastPathComponent) == ["b.md"])
    }

    /// macOS는 파일명을 NFD로 저장한다. NFC로 쓴 위키링크도 찾아야 한다.
    @Test func nfdFilenameResolvesFromNFCLink() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafnfd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nfd = "한글문서".decomposedStringWithCanonicalMapping
        let nfc = "한글문서".precomposedStringWithCanonicalMapping
        try "# x\n".write(to: root.appending(path: nfd + ".md"), atomically: true, encoding: .utf8)
        let snapshot = VaultScanner.scan(root: root.resolvingSymlinksInPath())
        #expect(VaultScanner.resolveWikilink(nfc, in: snapshot.linkIndex) != nil)
        #expect(VaultScanner.resolveWikilink(nfd, in: snapshot.linkIndex) != nil)
    }
}

/// 저장소의 샘플 볼트(shared/samples/llm-wiki)로 백링크가 잡히는지 확인한다.
struct SampleVaultTests {
    @Test func sampleBacklinks() throws {
        // 이 파일 위치(ios/LeafTests)에서 저장소 루트를 찾는다. 없으면(번들만 실행하는 환경) 건너뛴다.
        let repoRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = repoRoot.appending(path: "shared/samples/llm-wiki", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let snapshot = VaultScanner.scan(root: root.resolvingSymlinksInPath())
        let transformer = try #require(snapshot.files.first { $0.name == "Transformer.md" }).url
        #expect(!(snapshot.backlinks[transformer.standardizedFileURL] ?? []).isEmpty)
    }
}

struct AliasTests {
    @Test func parsesAllForms() {
        #expect(VaultScanner.aliases(in: "---\naliases: [A, \"B b\"]\n---\n") == ["A", "B b"])
        #expect(VaultScanner.aliases(in: "---\nalias: x, y\n---\n") == ["x", "y"])
        #expect(VaultScanner.aliases(in: "---\naliases: single\n---\n") == ["single"])
        #expect(VaultScanner.aliases(in: "---\ntitle: t\naliases:\n  - 가\n  - '나'\nother: 1\n---\n본문") == ["가", "나"])
        #expect(VaultScanner.aliases(in: "aliases: nope\n") == []) // frontmatter 밖은 무시
        #expect(VaultScanner.aliases(in: "---\nx: 1\n---\naliases: [z]\n") == [])
    }

    @Test func aliasResolutionAndPriority() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafalias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "deep/er"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "---\naliases: [트랜스포머, Bar]\n---\n# Transformer\n".write(to: root.appending(path: "Transformer.md"), atomically: true, encoding: .utf8)
        try "# Bar\n".write(to: root.appending(path: "Bar.md"), atomically: true, encoding: .utf8)
        try "---\naliases: [공유]\n---\n".write(to: root.appending(path: "deep/er/z.md"), atomically: true, encoding: .utf8)
        try "---\naliases: [공유]\n---\n".write(to: root.appending(path: "deep/a.md"), atomically: true, encoding: .utf8)
        try "[[트랜스포머]] [[concepts/트랜스포머]]\n".write(to: root.appending(path: "ref.md"), atomically: true, encoding: .utf8)

        let snapshot = VaultScanner.scan(root: root.resolvingSymlinksInPath())
        let t = snapshot.files.first { $0.name == "Transformer.md" }!.url
        // 별칭으로 해석, 경로 접미사 변형은 없음
        #expect(VaultScanner.resolveWikilink("트랜스포머", in: snapshot.linkIndex) == t)
        #expect(VaultScanner.resolveWikilink("concepts/트랜스포머", in: snapshot.linkIndex) == nil)
        // 파일 이름 키가 별칭보다 우선: [[Bar]]는 Bar.md
        #expect(VaultScanner.resolveWikilink("Bar", in: snapshot.linkIndex)?.lastPathComponent == "Bar.md")
        // 별칭끼리는 얕은 경로 우선
        #expect(VaultScanner.resolveWikilink("공유", in: snapshot.linkIndex)?.lastPathComponent == "a.md")
        // 백링크에 반영
        #expect(snapshot.backlinks[t]?.map(\.source.lastPathComponent) == ["ref.md"])
        #expect(snapshot.aliasNames.contains("트랜스포머"))
    }
}
