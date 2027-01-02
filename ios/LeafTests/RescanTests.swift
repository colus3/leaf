import Foundation
import Testing
@testable import Leaf

/// 스캔 합치기와 열린 문서 다시 그리기(reloadToken) 조건
@MainActor
struct RescanTests {
    private func waitIdle(_ workspace: Workspace) async throws {
        // 파일 감시(VaultWatcher)의 0.5초 디바운스가 끝나고 스캔이 모두 끝날 때까지 기다린다.
        try await Task.sleep(for: .milliseconds(800))
        let deadline = Date().addingTimeInterval(10)
        while workspace.isScanning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func reloadOnlyWhenOpenDocumentOrFileListChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "leafrescan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "a.md"), b = root.appending(path: "b.md")
        try "# A\n".write(to: a, atomically: true, encoding: .utf8)
        try "# B\n".write(to: b, atomically: true, encoding: .utf8)

        let bookmarkKey = "vaultBookmark"
        let savedBookmark = UserDefaults.standard.data(forKey: bookmarkKey)
        defer { UserDefaults.standard.set(savedBookmark, forKey: bookmarkKey) }

        let workspace = Workspace()
        workspace.open(folder: root)
        try await waitIdle(workspace)
        #expect(workspace.files.count == 2)
        guard let opened = workspace.files.first(where: { $0.name == "a.md" })?.url else { return }
        workspace.navigate(to: opened)

        // 여러 번 요청해도 진행 중인 스캔에 합쳐진다.
        let token0 = workspace.reloadToken
        workspace.rescan(); workspace.rescan(); workspace.rescan()
        try await waitIdle(workspace)
        #expect(workspace.reloadToken == token0, "아무것도 안 바뀌면 다시 그리지 않는다")

        // 열린 문서와 무관한 파일만 바뀜 → 그대로
        try "# B 수정됨\n".write(to: b, atomically: true, encoding: .utf8)
        workspace.rescan()
        try await waitIdle(workspace)
        #expect(workspace.reloadToken == token0)
        #expect(workspace.texts.values.contains("# B 수정됨\n"), "인덱스는 갱신된다")

        // 열린 문서가 바뀜 → 다시 그림
        try "# A 수정됨, 길이도 다름\n".write(to: a, atomically: true, encoding: .utf8)
        workspace.rescan()
        try await waitIdle(workspace)
        let token1 = workspace.reloadToken
        #expect(token1 > token0)

        // 파일이 새로 생김 → 없는 위키링크 표시가 달라질 수 있으므로 다시 그림
        try "# C\n".write(to: root.appending(path: "c.md"), atomically: true, encoding: .utf8)
        workspace.rescan()
        try await waitIdle(workspace)
        let token2 = workspace.reloadToken
        #expect(token2 > token1)

        // 새로고침 버튼은 항상 다시 그림
        workspace.reload()
        try await waitIdle(workspace)
        #expect(workspace.reloadToken > token2)
    }
}

@MainActor
struct SidebarExpansionTests {
    @Test func expandedFoldersSurviveRescanAndResetOnVaultSwitch() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appending(path: "leaf-expand-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: base) }
        for vault in ["one", "two"] {
            let folder = base.appending(path: "\(vault)/wiki", directoryHint: .isDirectory)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("# a".utf8).write(to: folder.appending(path: "a.md"))
        }
        let bookmarkKey = "vaultBookmark"
        let savedBookmark = UserDefaults.standard.data(forKey: bookmarkKey)
        defer { UserDefaults.standard.set(savedBookmark, forKey: bookmarkKey) }

        let workspace = Workspace()
        func waitScan() async throws {
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(50))
                if !workspace.tree.isEmpty { break }
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        workspace.open(folder: base.appending(path: "one", directoryHint: .isDirectory), remember: false)
        try await waitScan()
        let folder = try #require(workspace.tree.first?.url)
        // 행 탭은 URL 모양으로 폴더를 구분한다.
        #expect(folder.hasDirectoryPath)
        workspace.expandedFolders = [folder]

        try Data("# b".utf8).write(to: folder.appending(path: "b.md"))
        workspace.rescan()
        try await Task.sleep(for: .milliseconds(500))
        #expect(workspace.files.count == 2)
        // 다시 스캔한 트리의 폴더도 같은 값이어야 펼친 상태가 이어진다.
        #expect(workspace.tree.first.map { workspace.expandedFolders.contains($0.url) } == true)

        workspace.open(folder: base.appending(path: "two", directoryHint: .isDirectory), remember: false)
        #expect(workspace.expandedFolders.isEmpty)
        workspace.expandedFolders = [folder]
        workspace.closeVault()
        #expect(workspace.expandedFolders.isEmpty)
    }
}
