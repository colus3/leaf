import Foundation
import Testing
@testable import Leaf

/// 편집기 미리보기: 렌더 껍데기의 preview 플래그와 배치 전환 순서
struct PreviewTests {
    private func leafJSON(_ html: String) throws -> [String: Any] {
        let start = try #require(html.range(of: "window.LEAF = "))
        let end = try #require(html.range(of: ";</script>", range: start.upperBound..<html.endIndex))
        let data = Data(html[start.upperBound..<end.lowerBound].utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func previewShellHasFlag() throws {
        let html = RenderPage.html(source: "# 제목\n</script><b>x</b>", mode: .markdown, title: "a.md", preview: true)
        let json = try leafJSON(html)
        #expect(json["preview"] as? Bool == true)
        #expect(json["source"] as? String == "# 제목\n</script><b>x</b>")
    }

    @Test func documentShellHasNoFlag() throws {
        let json = try leafJSON(RenderPage.html(source: "x", mode: .markdown, title: "a.md"))
        #expect(json["preview"] == nil)
    }

    @Test func layoutCycle() {
        #expect(EditorLayout.edit.next(compact: false) == .split)
        #expect(EditorLayout.split.next(compact: false) == .preview)
        #expect(EditorLayout.preview.next(compact: false) == .edit)
        #expect(EditorLayout.edit.next(compact: true) == .preview)
        #expect(EditorLayout.preview.next(compact: true) == .edit)
        #expect(EditorLayout.split.next(compact: true) == .preview)
    }
}
