import Foundation
import Testing
@testable import Leaf

/// 문서 전환 성능 회귀 테스트.
/// 예전에는 사이드바가 행마다 `logURL`(볼트 전체 파일의 standardizedFileURL)을 다시 계산해서
/// 큰 볼트(파일 수백 개, 펼친 폴더 많음)에서 문서를 탭할 때마다 수 초씩 멈췄다.
@MainActor
struct PerformanceTests {
    /// 사이드바·렌더러가 문서를 열 때마다 읽는 값(홈, 변경 기록, 파일 경로 목록)은 스캔 때 한 번만 계산돼야 한다.
    @Test func navigationValuesAreCachedAfterScan() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafperf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fileCount = 800
        for i in 0..<fileCount {
            let folder = root.appending(path: "15-worklog/d\(i / 10)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "# 문서 \(i)\n[[문서 \(i + 1)]]\n".write(to: folder.appending(path: "doc\(i).md"), atomically: true, encoding: .utf8)
        }
        try "# 홈\n".write(to: root.appending(path: "index.md"), atomically: true, encoding: .utf8)
        try "# 기록\n".write(to: root.appending(path: "log.md"), atomically: true, encoding: .utf8)

        // 앱의 저장된 볼트(북마크)를 건드리지 않게 되돌린다.
        let bookmarkKey = "vaultBookmark"
        let savedBookmark = UserDefaults.standard.data(forKey: bookmarkKey)
        defer { UserDefaults.standard.set(savedBookmark, forKey: bookmarkKey) }

        let workspace = Workspace()
        workspace.open(folder: root)
        let deadline = Date().addingTimeInterval(20)
        while workspace.files.count < fileCount + 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(workspace.files.count == fileCount + 2)
        #expect(workspace.homeURL?.lastPathComponent == "index.md")
        #expect(workspace.logURL?.lastPathComponent == "log.md")
        #expect(workspace.pagePaths.count == fileCount + 2)
        #expect(workspace.pagePaths.contains("15-worklog/d3/doc35.md"))

        // 펼친 행 300개를 그리는 상황: 행마다 홈·기록·경로를 읽는다. 캐시 전에는 수 초였다.
        let start = Date()
        var hits = 0
        for node in workspace.files.prefix(300) {
            if node.url == workspace.logURL || node.url == workspace.homeURL { hits += 1 }
            hits += workspace.relativePath(of: node.url).isEmpty ? 0 : 1
            hits += workspace.pagePaths.count > 0 ? 1 : 0
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(hits > 0)
        #expect(elapsed < 0.25, "행 300개 계산에 \(elapsed)초 걸림")
    }

    /// relativePath의 빠른 경로가 standardizedFileURL을 거친 결과와 같아야 한다.
    @Test func relativePathFastPathMatchesStandardized() {
        let rootPath = "/var/mobile/Vaults/wiki"
        let plain = URL(filePath: rootPath + "/a/b.md")
        #expect(VaultScanner.relativePath(of: plain, rootPath: rootPath) == "a/b.md")
        // `..`가 있으면 표준화한 뒤 자른다.
        let dotted = URL(filePath: rootPath + "/a/../c/d.md")
        #expect(VaultScanner.relativePath(of: dotted, rootPath: rootPath) == "c/d.md")
        let dot = URL(filePath: rootPath + "/./e.md")
        #expect(VaultScanner.relativePath(of: dot, rootPath: rootPath) == "e.md")
        // 볼트 밖이면 파일 이름만
        #expect(VaultScanner.relativePath(of: URL(filePath: "/tmp/x.md"), rootPath: rootPath) == "x.md")
    }
}
