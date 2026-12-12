import Foundation
import Testing
@testable import Leaf

/// 새 문서·새 폴더 이름 규칙(NewEntry) 테스트. 규칙은 core/README.md의 "새 문서" 절과 같다.
struct NewEntryTests {
    private func doc(_ name: String, existing: [String] = []) throws -> String {
        try NewEntry.fileName(for: name, kind: .document, existing: existing)
    }

    private func problem(_ name: String, kind: NewEntry.Kind = .document, existing: [String] = []) -> NewEntry.Problem? {
        NewEntry.problem(for: name, kind: kind, existing: existing)
    }

    // MARK: - 확장자

    @Test func appendsMarkdownExtension() throws {
        #expect(try doc("메모") == "메모.md")
        #expect(try doc("  메모  ") == "메모.md")
        #expect(try doc("a.md") == "a.md")
        #expect(try doc("a.MD") == "a.MD")
        #expect(try doc("a.markdown") == "a.markdown")
        // 다른 확장자도 항상 markdown으로 만든다.
        #expect(try doc("a.txt") == "a.txt.md")
        #expect(try doc("v1.2") == "v1.2.md")
        #expect(try doc("a b") == "a b.md")
        #expect(try doc("page.html") == "page.html.md")
        #expect(try doc("a.mdx") == "a.mdx.md")
        #expect(try doc("b.Markdown") == "b.Markdown")
    }

    @Test func folderKeepsName() throws {
        #expect(try NewEntry.fileName(for: " 노트 ", kind: .folder, existing: []) == "노트")
        #expect(try NewEntry.fileName(for: "a.txt", kind: .folder, existing: []) == "a.txt")
    }

    // MARK: - 거절

    @Test func rejectsEmptyAndSeparators() {
        #expect(problem("") == .empty)
        #expect(problem("   ") == .empty)
        #expect(problem("a/b") == .separator)
        #expect(problem("a\\b") == .separator)
        #expect(problem("a\tb") == .controlCharacter)
        #expect(problem("a\u{7}b") == .controlCharacter)
        #expect(problem("a\u{7F}b") == .controlCharacter)
    }

    @Test func rejectsDotNames() {
        #expect(problem(".") == .dotName)
        #expect(problem("..") == .dotName)
        #expect(problem(".hidden") == .startsWithDot)
        #expect(problem(".md") == .startsWithDot)
        #expect(problem("..", kind: .folder) == .dotName)
    }

    @Test func rejectsWindowsNames() {
        for name in ["CON", "con", "Prn", "AUX", "nul", "COM1", "com9", "LPT1", "lpt9", "CON.md", "nul.txt", "aux.tar.gz",
                     "COM0", "lpt0", "COM¹", "lpt³", "CONIN$", "conout$", "CON .md"] {
            #expect(problem(name) == .reservedName, "\(name)")
        }
        #expect(problem("CON", kind: .folder) == .reservedName)
        // 비슷하지만 예약 이름이 아닌 것
        for name in ["CONSOLE", "console", "COM10", "LPT", "com", "auxiliary", "nullable", "my con"] {
            #expect(problem(name) == nil, "\(name)")
        }
        #expect(problem("a.") == .trailingDotOrSpace)
        #expect(problem("a. ") == .trailingDotOrSpace)  // 앞뒤 공백을 자르면 점으로 끝남
        #expect(problem("a.", kind: .folder) == .trailingDotOrSpace)
        #expect(problem("a.md.") == .trailingDotOrSpace)
        #expect(problem("a\u{0}b") == .controlCharacter)
        #expect(problem("a\nb") == .controlCharacter)
        for ch in [":", "*", "?", "\"", "<", ">", "|"] {
            #expect(problem("a\(ch)b") == .invalidCharacter, "\(ch)")
        }
    }

    @Test func rejectsLongNames() throws {
        // ".md"를 붙인 뒤 255바이트 이하여야 한다.
        #expect(try doc(String(repeating: "a", count: 252)).utf8.count == 255)
        #expect(problem(String(repeating: "a", count: 253)) == .tooLong)
        // 한글은 3바이트: 84자 + .md = 255바이트
        #expect(problem(String(repeating: "가", count: 84)) == nil)
        #expect(problem(String(repeating: "가", count: 85)) == .tooLong)
        #expect(problem(String(repeating: "a", count: 255), kind: .folder) == nil)
        #expect(problem(String(repeating: "a", count: 256), kind: .folder) == .tooLong)
    }

    @Test func rejectsExistingNamesNFCAndCase() {
        #expect(problem("메모", existing: ["메모.md"]) == .exists("메모.md"))
        #expect(problem("README", existing: ["readme.md"]) == .exists("readme.md"))
        #expect(problem("a.md", existing: ["A.MD"]) == .exists("A.MD"))
        // 폴더와 같은 이름의 파일도 막는다.
        #expect(problem("notes", kind: .folder, existing: ["Notes"]) == .exists("Notes"))
        // NFD로 저장된 이름과 NFC 입력은 같은 이름이다.
        let nfd = "메모.md".decomposedStringWithCanonicalMapping
        #expect(problem("메모", existing: [nfd]) != nil)
        #expect(problem("메모", existing: ["메모.markdown"]) == nil)
    }

    @Test func storesNFC() throws {
        let nfd = "한글".decomposedStringWithCanonicalMapping
        let name = try doc(nfd)
        #expect(name == "한글.md")
        #expect(name.unicodeScalars.elementsEqual("한글.md".precomposedStringWithCanonicalMapping.unicodeScalars))
    }

    // MARK: - 제안 이름, 초기 내용

    @Test func suggestsFreeName() {
        #expect(NewEntry.suggestedName(kind: .document, existing: []) == "새 문서")
        #expect(NewEntry.suggestedName(kind: .document, existing: ["새 문서.md"]) == "새 문서 2")
        #expect(NewEntry.suggestedName(kind: .document, existing: ["새 문서.md", "새 문서 2.MD", "새 문서 3.md"]) == "새 문서 4")
        // 확장자 없는 같은 이름(폴더 등)은 겹치지 않는다.
        #expect(NewEntry.suggestedName(kind: .document, existing: ["새 문서"]) == "새 문서")
        #expect(NewEntry.suggestedName(kind: .folder, existing: ["새 폴더"]) == "새 폴더 2")
        // 사이의 빈 번호를 먼저 쓴다.
        #expect(NewEntry.suggestedName(kind: .document, existing: ["새 문서.md", "새 문서 2.md", "새 문서 4.md"]) == "새 문서 3")
        // NFD로 저장된 이름도 같은 이름으로 본다.
        #expect(NewEntry.suggestedName(kind: .document, existing: ["새 문서.md".decomposedStringWithCanonicalMapping]) == "새 문서 2")
    }

    @Test func initialContent() {
        #expect(NewEntry.initialContent(fileName: "메모.md") == "# 메모\n\n")
        #expect(NewEntry.initialContent(fileName: "a.txt.md") == "# a.txt\n\n")
        #expect(NewEntry.initialContent(fileName: "a.markdown") == "# a\n\n")
    }

    // MARK: - 파일 만들기

    @Test func createsFileAndFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafnew-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let doc = try NewEntry.create(" 회의 ".decomposedStringWithCanonicalMapping, kind: .document, in: root)
        #expect(doc.url.lastPathComponent == "회의.md")
        #expect(doc.content == "# 회의\n\n")
        #expect(try String(contentsOf: doc.url, encoding: .utf8) == "# 회의\n\n")
        #expect(throws: NewEntry.Problem.exists("회의.md")) {
            try NewEntry.create("회의", kind: .document, in: root)
        }
        #expect(NewEntry.suggestedName(kind: .document, existing: NewEntry.existingNames(in: root)) == "새 문서")

        let folder = try NewEntry.create("노트", kind: .folder, in: root)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func validTargetFolders() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "leafnew-\(UUID().uuidString)")
        let root = base.appending(path: "vault")
        let outside = base.appending(path: "out")
        for dir in ["notes/sub", ".git/objects"] {
            try FileManager.default.createDirectory(at: root.appending(path: dir), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "# 홈\n".write(to: root.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "밖"), withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: base) }

        #expect(NewEntry.isValidTarget(root, root: root))
        #expect(NewEntry.isValidTarget(root.appending(path: "notes/sub"), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: "없는폴더"), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: "index.md"), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: ".git"), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: ".git/objects"), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: ".."), root: root))
        #expect(!NewEntry.isValidTarget(root.appending(path: "밖"), root: root))
    }
}
