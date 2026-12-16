import Foundation
import Testing
@testable import Leaf

/// 확장자 → 문서 종류 판정 테스트
struct DocumentKindTests {
    private func kind(_ name: String) -> DocumentKind {
        DocumentKind(url: URL(fileURLWithPath: "/vault/\(name)"))
    }

    @Test func officeFilesAreOffice() {
        #expect(kind("표.xlsx") == .office(.excel))
        #expect(kind("old.XLS") == .office(.excel))
        #expect(kind("macro.xlsm") == .office(.excel))
        #expect(kind("발표.pptx") == .office(.powerpoint))
        #expect(kind("old.ppt") == .office(.powerpoint))
        #expect(kind("보고서.docx") == .office(.word))
        #expect(kind("old.doc") == .office(.word))
        #expect(kind("a.numbers") == .office(.numbers))
        #expect(kind("a.key") == .office(.keynote))
        #expect(kind("a.pages") == .office(.pages))
        #expect(kind("공문.hwp") == .office(.hangul))
        #expect(kind("공문.hwpx") == .office(.hangul))
        #expect(kind("a.ods") == .office(.excel))
        #expect(kind("a.odp") == .office(.powerpoint))
        #expect(kind("a.odt") == .office(.word))
    }

    @Test func openTitles() {
        #expect(OfficeApp.excel.openTitle == "Excel에서 열기")
        #expect(OfficeApp.powerpoint.openTitle == "PowerPoint에서 열기")
        #expect(OfficeApp.word.openTitle == "Word에서 열기")
        #expect(OfficeApp(extension: "") == nil)
        #expect(OfficeApp(extension: "md") == nil)
    }

    @Test func existingKindsAreUnchanged() {
        #expect(kind("a.md") == .markdown)
        #expect(kind("a.html") == .html)
        #expect(kind("a.pdf") == .pdf)
        #expect(kind("a.png") == .image)
        #expect(kind("a.csv") == .text(language: "plaintext"))
        #expect(kind("a.swift") == .text(language: "swift"))
        #expect(kind("a.zip") == .unsupported)
        #expect(kind("noext") == .unsupported)
    }

    @Test func viewableAndEditable() {
        #expect(kind("a.xlsx").isViewable)
        #expect(!DocumentKind.isEditable(kind("a.xlsx")))
        #expect(!kind("a.zip").isViewable)
        #expect(kind("a.pptx").systemImage == "rectangle.on.rectangle")
    }
}
