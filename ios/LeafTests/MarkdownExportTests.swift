import Foundation
import Testing
@testable import Leaf

/// "Markdown으로 저장" 변환 규칙(MarkdownExporter) 테스트. 규칙은 core/README.md "md 로 내보내기"와 같고,
/// 입력·기대값은 core/tests/export.rs를 그대로 옮겼다 (같은 입력이면 core와 같은 출력이어야 한다).
struct MarkdownExportTests {
    // MARK: - 도우미

    /// 파일들로 임시 볼트를 만들고 `doc`을 변환한다.
    private final class Vault {
        let root: URL
        let snapshot: VaultSnapshot

        init(_ files: [(String, String)]) throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "leaf-export-\(UUID().uuidString)", directoryHint: .isDirectory).standardizedFileURL
            for (path, content) in files {
                let url = root.appending(path: path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(content.utf8).write(to: url)
            }
            snapshot = VaultScanner.scan(root: root)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func url(_ path: String) -> URL { root.appending(path: path).standardizedFileURL }

        func export(_ doc: String, stem: String? = nil) throws -> MarkdownExporter.Result {
            let document = url(doc)
            let source = try String(contentsOf: document, encoding: .utf8)
            return MarkdownExporter.export(source: source, document: document, root: root, stem: stem) {
                VaultScanner.resolveWikilink($0, in: self.snapshot.linkIndex)
            }
        }

        /// core 테스트의 `asset(source, target)`과 같은 모양 (볼트 상대경로, `_files/이름`)
        func assets(_ result: MarkdownExporter.Result, stem: String) -> [[String]] {
            result.assets.map { [VaultScanner.relativePath(of: $0.source, rootPath: root.path), "\(stem)_files/\($0.name)"] }
        }
    }

    private func export(_ files: [(String, String)], _ doc: String) throws -> (MarkdownExporter.Result, Vault) {
        let vault = try Vault(files)
        return (try vault.export(doc), vault)
    }

    // MARK: - slug (core slug_는_렌더러와_같다 + leaf.js를 node로 돌린 값)

    @Test(arguments: [
        ("Hello World", "hello-world"),
        ("  셀프 어텐션 (Self-Attention)  ", "셀프-어텐션-self-attention"),
        ("1. 개요: 왜?", "1-개요-왜"),
        ("a  \t b_c", "a-b_c"),
        ("C++ & Rust!", "c--rust"),
        ("ΣΑΣ", "σας"),
        ("İstanbul", "istanbul"),
        ("नमस्ते", "नमसत"),
        ("Ünïcödé Ⅻ ²", "ünïcödé-ⅻ-²"),
        ("이모지 🍃 끝", "이모지--끝"),
        ("\u{FEFF}전각\u{3000}공백", "전각-공백"),
        ("한글 헤딩 제목", "한글-헤딩-제목"),
        ("2026년 12월 회고", "2026년-12월-회고"),
        ("Q&A: 자주 묻는 질문?", "qa-자주-묻는-질문"),
        ("ＡＢＣ 전각", "ａｂｃ-전각"),
        ("a\u{00A0}b", "a-b"),
    ])
    func slugMatchesRenderer(input: String, expected: String) {
        #expect(MarkdownExporter.slugify(input) == expected)
    }

    // MARK: - core/tests/export.rs

    @Test func wikilinkRules() throws {
        let (out, _) = try export([
            ("wiki/a.md", "[[b]] [[b|비]] [[b#셀프 어텐션]] [[b#셀프 어텐션|라벨]] [[#위 헤딩]] [[#위 헤딩|여기]] [[없는 문서]] [[없음|라벨]] [[없음#헤딩]]\n"),
            ("wiki/concepts/b.md", "# b\n"),
            ("index.md", "x"),
        ], "wiki/a.md")
        #expect(out.text == "[b](<concepts/b.md>) [비](<concepts/b.md>) [b › 셀프 어텐션](<concepts/b.md#셀프-어텐션>) [라벨](<concepts/b.md#셀프-어텐션>) "
            + "[위 헤딩](#위-헤딩) [여기](#위-헤딩) 없는 문서 라벨 없음 › 헤딩\n")
        #expect(out.assets.isEmpty)
    }

    @Test func parentFoldersSpacesAndSpecialCharacters() throws {
        let (out, _) = try export([
            ("wiki/deep/a.md", "[[index]] [[My Note]] [[100% 완료]] [[a#자기]] [[a]]\n"),
            ("index.md", ""), ("notes/My Note.md", ""), ("100% 완료.md", ""),
        ], "wiki/deep/a.md")
        #expect(out.text == "[index](<../../index.md>) [My Note](<../../notes/My Note.md>) [100% 완료](<../../100%25 완료.md>) [a › 자기](#자기) [a](<a.md>)\n")
    }

    @Test func imageEmbeds() throws {
        let (out, vault) = try export([
            ("doc.md", "![[cat.png]] ![[cat.png|고양이]] ![[cat.png|80]] ![[cat.png|80x60]] ![[img/dog 1.jpg]] ![[없음.png]] ![[없음.png|80]]\n"),
            ("assets/cat.png", "png"),
            ("img/dog 1.jpg", "jpg"),
        ], "doc.md")
        #expect(out.text == #"![cat.png](<doc_files/cat.png>) ![고양이](<doc_files/cat.png>) <img src="doc_files/cat.png" width="80"> "#
            + #"<img src="doc_files/cat.png" width="80" height="60"> ![img/dog 1.jpg](<doc_files/dog 1.jpg>) 없음.png 없음.png"# + "\n")
        #expect(vault.assets(out, stem: "doc") == [["assets/cat.png", "doc_files/cat.png"], ["img/dog 1.jpg", "doc_files/dog 1.jpg"]])
    }

    @Test func otherFileAndDocumentEmbeds() throws {
        let (out, _) = try export([
            ("doc.md", "![[paper.pdf]] ![[paper.pdf|논문]] ![[report.html]] ![[other]] ![[other#요약]]\n"),
            ("files/paper.pdf", "%PDF"), ("report.html", "<p>"), ("other.md", ""),
        ], "doc.md")
        #expect(out.text == "[paper.pdf](<doc_files/paper.pdf>) [논문](<doc_files/paper.pdf>) [report.html](<doc_files/report.html>) [other](<other.md>) [other › 요약](<other.md#요약>)\n")
        #expect(out.assets.count == 2)
    }

    @Test func plainImagesAndImgTags() throws {
        let (out, vault) = try export([
            ("notes/doc.md",
             "![a](../img/p.png) ![b](<../img/my pic.png> \"제목\") ![c](https://x.com/p.png) ![d](/img/p.png)\n"
             + "<img src=\"../img/p.png\" width=\"100\"> <IMG alt='x' SRC='../img/my%20pic.png'> <img src=\"https://x.com/a.png\">\n"
             + "![없음](nothing.png) [링크](../img/p.png)\n"),
            ("img/p.png", "p"),
            ("img/my pic.png", "q"),
        ], "notes/doc.md")
        #expect(out.text ==
            "![a](<doc_files/p.png>) ![b](<doc_files/my pic.png> \"제목\") ![c](https://x.com/p.png) ![d](<doc_files/p.png>)\n"
            + "<img src=\"doc_files/p.png\" width=\"100\"> <IMG alt='x' SRC='doc_files/my%20pic.png'> <img src=\"https://x.com/a.png\">\n"
            + "![없음](nothing.png) [링크](../img/p.png)\n")
        #expect(vault.assets(out, stem: "doc") == [["img/p.png", "doc_files/p.png"], ["img/my pic.png", "doc_files/my pic.png"]])
    }

    @Test func nameCollisionsGetNumbers() throws {
        let (out, _) = try export([
            ("doc.md", "![[a/img.png]] ![[b/img.png]] ![[c/IMG.png]] ![[a/img.png]] ![](b/img.png)\n"),
            ("a/img.png", "1"), ("b/img.png", "2"), ("c/IMG.png", "3"),
        ], "doc.md")
        #expect(out.text == "![a/img.png](<doc_files/img.png>) ![b/img.png](<doc_files/img-2.png>) ![c/IMG.png](<doc_files/IMG-3.png>) ![a/img.png](<doc_files/img.png>) ![](<doc_files/img-2.png>)\n")
        #expect(out.assets.count == 3)
    }

    @Test func codeAndFrontmatterStay() throws {
        let src = "---\ntitle: \"[[b]]\"\nimg: ![[p.png]]\n---\n# 제목\n`[[b]]` 와 `![](p.png)`\n```\n[[b]] ![[p.png]] <img src=\"p.png\">\n```\n~~~md\n[[b]]\n~~~\n> [!note] 콜아웃\n> [[b]]\n"
        let (out, _) = try export([("doc.md", src), ("b.md", ""), ("p.png", "")], "doc.md")
        #expect(out.text == src.replacingOccurrences(of: "> [[b]]", with: "> [b](<b.md>)"))
        #expect(out.assets.isEmpty)
    }

    @Test func keepsCRLF() throws {
        let (out, _) = try export([("doc.md", "[[b]]\r\n![[p.png]]\r\n"), ("b.md", ""), ("p.png", "")], "doc.md")
        #expect(out.text == "[b](<b.md>)\r\n![p.png](<doc_files/p.png>)\r\n")
    }

    @Test func writeCopiesAssetsAndKeepsOriginal() throws {
        let src = "# 문서\n![[cat.png]] ![](pics/dog.png) [[b]]\n"
        let vault = try Vault([("wiki/doc.md", src), ("wiki/b.md", "b"), ("cat.png", "CAT"), ("wiki/pics/dog.png", "DOG")])
        let out = try vault.export("wiki/doc.md", stem: "내보낸 문서")
        #expect(out.text == "# 문서\n![cat.png](<내보낸 문서_files/cat.png>) ![](<내보낸 문서_files/dog.png>) [b](<b.md>)\n")

        let dir = FileManager.default.temporaryDirectory.appending(path: "leaf-export-out-\(UUID().uuidString)/sub")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let md = try MarkdownExporter.write(out, documentName: "내보낸 문서", to: dir)
        #expect(try String(contentsOf: md, encoding: .utf8) == out.text)
        let files = dir.appending(path: "내보낸 문서_files")
        #expect(try String(contentsOf: files.appending(path: "cat.png"), encoding: .utf8) == "CAT")
        #expect(try String(contentsOf: files.appending(path: "dog.png"), encoding: .utf8) == "DOG")
        // 원본 불변, 덮어쓰기
        #expect(try String(contentsOf: vault.url("wiki/doc.md"), encoding: .utf8) == src)
        try Data("old".utf8).write(to: md)
        try MarkdownExporter.write(out, documentName: "내보낸 문서", to: dir)
        #expect(try String(contentsOf: md, encoding: .utf8) == out.text)
        // stem을 주지 않으면 원본 이름 기준
        #expect(try vault.export("wiki/doc.md").text.contains("doc_files/cat.png"))
    }

    @Test func noFilesFolderWithoutAssets() throws {
        let vault = try Vault([("doc.md", "글\n")])
        let dir = FileManager.default.temporaryDirectory.appending(path: "leaf-export-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try MarkdownExporter.write(try vault.export("doc.md"), documentName: "x", to: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "x_files").path))
    }

    // MARK: - iOS 추가 확인

    @Test func aliasesAndEscapes() throws {
        let (out, _) = try export([
            ("wiki/index.md", "[[다른 이름]] [[c|a]b]] [[c|[초안] C]] [[c|역\\슬래시]] [[c#]] [[#]]\n"),
            ("wiki/notes/별칭.md", "---\naliases: [다른 이름]\n---\n"),
            ("other/c.md", ""),
        ], "wiki/index.md")
        // 별칭으로 찾은 문서(표시 이름은 찾은 파일 이름), `]`·`\` 이스케이프, `[`가 들어가면 위키링크가 아님, 빈 헤딩은 헤딩 없음, `[[#]]`은 그대로
        #expect(out.text == "[별칭](<notes/별칭.md>) [a\\]b](<../other/c.md>) [[c|[초안] C]] [역\\\\슬래시](<../other/c.md>) [c](<../other/c.md>) [[#]]\n")
    }

    @Test func pathsOutsideVaultAndMarkdownImagesStay() throws {
        let (out, _) = try export([
            ("doc.md", "![x](../../밖.png) ![y](note.md) ![z](data:image/png;base64,AAAA) ![w](<img/a b.png>)\n"),
            ("note.md", ""), ("img/a b.png", ""),
        ], "doc.md")
        #expect(out.text == "![x](../../밖.png) ![y](note.md) ![z](data:image/png;base64,AAAA) ![w](<doc_files/a b.png>)\n")
    }

    @Test func pathEncoding() {
        #expect(MarkdownExporter.markdownPath("a b/100%#?<>.png") == "a b/100%25%23%3F%3C%3E.png")
        #expect(MarkdownExporter.htmlPath("a b/\"'&.png") == "a%20b/%22%27%26.png")
        #expect(MarkdownExporter.percentDecode("my%20pic%2.png%zz%ED%95%9C") == "my pic%2.png%zz한")
    }

    @Test @MainActor func zipBundlesFolder() throws {
        let vault = try Vault([("doc.md", "![[p.png]]"), ("p.png", "P")])
        let out = FileManager.default.temporaryDirectory.appending(path: "leaf-export-zip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let folder = out.appending(path: "doc", directoryHint: .isDirectory)
        try MarkdownExporter.write(try vault.export("doc.md"), documentName: "doc", to: folder)
        let zip = try DocumentExporter.zip(folder, as: out.appending(path: "doc.zip"))
        let data = try Data(contentsOf: zip)
        #expect(data.prefix(2) == Data("PK".utf8))
        let listing = String(decoding: data, as: UTF8.self)
        #expect(listing.contains("doc/doc.md"))
        #expect(listing.contains("doc/doc_files/p.png"))
    }

    @Test func availableFormats() {
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.md")) == [.pdf, .html, .markdown])
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.html")) == [.pdf, .html])
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.htm")) == [.pdf, .html])
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.pdf")).isEmpty)
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.png")).isEmpty)
        #expect(ExportFormat.available(for: URL(filePath: "/v/a.txt")).isEmpty)
    }
}
