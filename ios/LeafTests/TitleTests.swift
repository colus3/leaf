import Foundation
import Testing
@testable import Leaf

/// 문서 제목 추출: core `core/src/title.rs`와 같은 규칙인지 확인한다.
struct TitleTests {
    @Test func frontmatterTitleWins() {
        #expect(VaultScanner.title(in: "---\ntitle: \"문서 제목\"\ntags: [a]\n---\n# H1\n") == "문서 제목")
        #expect(VaultScanner.title(in: "---\r\ntitle: 'CRLF'\r\n---\r\n# H1\r\n") == "CRLF")
        #expect(VaultScanner.title(in: "\u{FEFF}---\ntitle: BOM\n---\n") == "BOM")
    }

    @Test func fallsBackToFirstH1() {
        #expect(VaultScanner.title(in: "---\ntags: [a]\n---\n\n본문\n# 첫 제목 #\n# 둘째\n") == "첫 제목")
        #expect(VaultScanner.title(in: "---\ntitle:   \n---\n# 빈 title\n") == "빈 title")
        #expect(VaultScanner.title(in: "## 소제목\n#태그\n# 진짜\n") == "진짜")
    }

    @Test func ignoresCodeBlocks() {
        #expect(VaultScanner.title(in: "```sh\n# 주석\n```\n# 제목\n") == "제목")
        #expect(VaultScanner.title(in: "~~~\n# 주석\n~~~\n") == nil)
        #expect(VaultScanner.title(in: "    # 들여쓴 코드\n") == nil)
    }

    @Test func noTitle() {
        #expect(VaultScanner.title(in: "") == nil)
        #expect(VaultScanner.title(in: "본문만 있다\n## 소제목\n") == nil)
        #expect(VaultScanner.title(in: "#\n") == nil)
    }

    @Test func scanCachesTitles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leaftitle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "---\ntitle: 에이\n---\n".write(to: root.appending(path: "a.md"), atomically: true, encoding: .utf8)
        try "본문\n".write(to: root.appending(path: "b.md"), atomically: true, encoding: .utf8)
        try "# 텍스트\n".write(to: root.appending(path: "c.txt"), atomically: true, encoding: .utf8)
        let snapshot = VaultScanner.scan(root: root.resolvingSymlinksInPath())
        let byName = Dictionary(uniqueKeysWithValues: snapshot.titles.map { ($0.key.lastPathComponent, $0.value) })
        #expect(byName == ["a.md": "에이"])
    }
}
