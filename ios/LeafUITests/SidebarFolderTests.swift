import XCTest

/// 사이드바 폴더 행 펼치기·접기. 볼트는 LEAF_TEST_VAULT(샘플 볼트 복사본).
final class SidebarFolderTests: XCTestCase {
    private var app: XCUIApplication!
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let vault = ProcessInfo.processInfo.environment["LEAF_TEST_VAULT"] else {
            throw XCTSkip("LEAF_TEST_VAULT 환경변수가 없습니다")
        }
        app = XCUIApplication()
        app.launchArguments = ["-LeafOpenVault", vault]
        app.launch()
        // 이전 실행의 인스펙터 상태가 복원될 수 있으니 닫는다.
        let done = app.buttons["완료"]
        if done.waitForExistence(timeout: 3) { done.tap() }
        // iPhone은 홈 문서가 먼저 보이고, iPad 세로는 사이드바가 닫혀 있을 수 있다.
        if !isPad || !folder.waitForExistence(timeout: 5) {
            let back = app.navigationBars.buttons.firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 10))
            back.tap()
        }
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
    }

    /// 사이드바의 "wiki" 폴더 행
    private var folder: XCUIElement {
        app.cells.containing(NSPredicate(format: "label == %@", "wiki")).firstMatch
    }

    /// wiki 폴더 안의 파일
    private var child: XCUIElement { app.staticTexts["Syntax"] }

    private func assertChild(_ visible: Bool, _ message: String, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == %@", NSNumber(value: visible)), object: child)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, message, line: line)
    }

    private func tapFolder(x: CGFloat, y: CGFloat = 0.5) {
        folder.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        sleep(1)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// 글자·아이콘·빈 곳·">" 어디를 눌러도 한 번에 한 번씩 토글된다.
    func testTapAnywhereTogglesFolder() {
        assertChild(false, "처음에는 접혀 있어야 한다")
        shot("collapsed")
        // 글자를 연달아 눌러 같은 행을 다시 눌러도 동작하는지 본다.
        for round in 1...2 {
            app.staticTexts["wiki"].firstMatch.tap()
            assertChild(true, "\(round)회: 글자를 누르면 펼쳐져야 한다")
            shot("expanded-\(round)")
            app.staticTexts["wiki"].firstMatch.tap()
            assertChild(false, "\(round)회: 다시 누르면 접혀야 한다")
        }
        // 아이콘, 가운데 빈 곳, 행 위·아래 가장자리, 오른쪽 ">"
        for (x, y) in [(0.07, 0.5), (0.6, 0.5), (0.5, 0.08), (0.5, 0.92), (0.93, 0.5)] as [(CGFloat, CGFloat)] {
            tapFolder(x: x, y: y)
            assertChild(true, "(\(x), \(y)) 탭으로 펼쳐져야 한다")
            tapFolder(x: x, y: y)
            assertChild(false, "(\(x), \(y)) 탭으로 접혀야 한다")
        }
    }

    /// 검색했다가 지워도 펼친 상태가 남고, 파일을 열었다 돌아와도 남는다.
    func testExpansionSurvivesSearchAndOpeningFile() {
        app.staticTexts["wiki"].firstMatch.tap()
        assertChild(true, "펼쳐져야 한다")
        if !app.searchFields.firstMatch.exists { app.swipeDown() }
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("zzzz")
        assertChild(false, "검색 중에는 트리가 안 보인다")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        assertChild(true, "검색어를 지우면 펼친 상태가 남아야 한다")
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", ["취소", "Cancel", "닫기", "Close"])).firstMatch
        if close.exists { close.tap() }
        assertChild(true, "검색을 닫아도 펼친 상태가 남아야 한다")
        child.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10), "파일 행은 문서를 연다")
        sleep(1)
        if !isPad { app.navigationBars.buttons.firstMatch.tap() }
        assertChild(true, "문서를 열었다 돌아와도 펼친 상태가 남아야 한다")
        shot("after-open")
    }
}
