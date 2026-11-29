import XCTest

/// 사이드바에서 문서를 탭해 여는 실제 흐름의 시간 측정용 시나리오.
/// 볼트는 LEAF_TEST_VAULT(큰 볼트 복사본 권장)로 지정한다. 앱 쪽 구간 시간은 `-LeafPerf YES` 로그(os_log, subsystem com.donghwan.leaf)로 본다.
/// 볼트에 15-worklog/ccc 같은 하위 폴더가 없으면 건너뛴다. 폴더 이름은 LEAF_PERF_FOLDERS("a,b,c")로 바꿀 수 있다.
final class PerfTests: XCTestCase {
    func testTapDocumentsInSidebar() throws {
        let env = ProcessInfo.processInfo.environment
        guard let vault = env["LEAF_TEST_VAULT"] else { throw XCTSkip("LEAF_TEST_VAULT 환경변수가 없습니다") }
        let folders = (env["LEAF_PERF_FOLDERS"] ?? "15-worklog,ccc,2026-10-20").split(separator: ",").map(String.init)
        let app = XCUIApplication()
        app.launchArguments = ["-LeafOpenVault", vault, "-LeafPerf", "YES"]
        app.launch()
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        guard !isPad else { throw XCTSkip("iPhone 흐름 전용") }

        // 홈 문서가 열려 있으면 뒤로 → 사이드바 (사이드바 제목은 볼트 폴더 이름)
        let sidebarTitle = URL(filePath: vault).lastPathComponent
        sleep(4)
        if !app.navigationBars[sidebarTitle].exists {
            app.navigationBars.buttons[sidebarTitle].firstMatch.tap()
            sleep(1)
        }

        // 폴더를 차례로 펼친다.
        for folder in folders {
            let cell = app.cells.containing(.staticText, identifier: folder).firstMatch
            guard cell.waitForExistence(timeout: 5) else { print("TREE", app.debugDescription); throw XCTSkip("폴더 없음: \(folder)") }
            // 행을 누르면 선택만 되므로 오른쪽 끝의 펼침 버튼을 누른다.
            cell.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            sleep(1)
        }

        // 펼친 폴더 안의 문서를 몇 개 연다: 탭 → 본문 → 뒤로
        let names = (env["LEAF_PERF_DOCS"] ?? "backend,design,team-lead,qa,frontend").split(separator: ",").map(String.init)
        var opened = 0
        for name in names {
            let row = app.cells.containing(.staticText, identifier: name).firstMatch
            guard row.waitForExistence(timeout: 3) else { continue }
            let started = Date()
            row.tap()
            let tapped = Date().timeIntervalSince(started)
            let web = app.webViews.firstMatch
            XCTAssertTrue(web.waitForExistence(timeout: 20))
            // 본문의 첫 텍스트가 접근성 트리에 나타날 때까지
            _ = web.staticTexts.firstMatch.waitForExistence(timeout: 20)
            print("[perf-ui] \(name): 탭 \(String(format: "%.2f", tapped))s, 탭 → 본문 텍스트 \(String(format: "%.2f", Date().timeIntervalSince(started)))s (XCUI 오버헤드 포함, 앱 쪽 구간은 -LeafPerf 로그)")
            opened += 1
            sleep(1)
            app.navigationBars.buttons[sidebarTitle].firstMatch.tap()
            sleep(1)
        }
        XCTAssertGreaterThan(opened, 0)
    }
}
