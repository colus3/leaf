import XCTest

/// 화면 점검용 시나리오. 환경변수 LEAF_SHOT_DIR이 있으면 단계마다 스크린샷 PNG를 그 폴더에 저장한다.
/// 볼트는 환경변수 LEAF_TEST_VAULT(샘플 볼트 복사본)로 지정한다. 실행:
///   TEST_RUNNER_LEAF_TEST_VAULT=... TEST_RUNNER_LEAF_SHOT_DIR=... xcodebuild test -scheme Leaf ...
final class ScreenTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func launch(_ extra: [String] = []) throws {
        guard let vault = ProcessInfo.processInfo.environment["LEAF_TEST_VAULT"] else {
            throw XCTSkip("LEAF_TEST_VAULT 환경변수가 없습니다")
        }
        // 이전 실행에서 만든 문서를 지워 같은 시나리오를 반복할 수 있게 한다.
        try? FileManager.default.removeItem(atPath: vault + "/wiki/아직 없음.md")
        app.launchArguments = ["-LeafOpenVault", vault] + extra
        app.launch()
        // 이전 실행의 인스펙터 상태가 복원될 수 있으니 닫는다.
        let done = app.buttons["완료"]
        if done.waitForExistence(timeout: 3) { done.tap() }
    }

    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["LEAF_SHOT_DIR"] {
            try? screenshot.pngRepresentation.write(to: URL(filePath: dir).appending(path: name + ".png"))
        }
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// 없는 위키링크를 누르면 새 문서 확인창이 뜬다.
    func testMissingLinkAsksToCreate() throws {
        try launch(["-LeafOpenDoc", "wiki/Syntax.md"])
        let link = app.webViews.links["아직 없음"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        let alert = app.alerts["새 문서를 만들까요?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        shot("\(isPad ? "pad" : "phone")-missing-link-alert")
        alert.buttons["만들기"].tap()
        sleep(2)
        shot("\(isPad ? "pad" : "phone")-new-document-edit")
    }

    /// 사이드바(iPad) 또는 검색 탭(iPhone)에서 파일명·본문 검색.
    func testSearch() throws {
        try launch()
        if !isPad {
            let tab = app.buttons["검색"]
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            tab.tap()
        }
        if isPad, !app.searchFields.firstMatch.exists {
            app.navigationBars.buttons.firstMatch.tap() // 사이드바 열기
        }
        sleep(1)
        shot("\(isPad ? "pad" : "phone")-before-search")
        if isPad {
            let field = app.searchFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
        } else {
            // 검색 탭은 검색 시트를 열고 입력창에 포커스를 준다.
            sleep(1)
        }
        app.typeText("Attention")
        sleep(2)
        shot("\(isPad ? "pad" : "phone")-search")
    }

    /// 사이드바 트리 펼침과 홈 고정 항목. iPhone은 처음에 홈 문서를 보이고 뒤로 가기로 사이드바에 간다.
    func testSidebarTree() throws {
        try launch()
        if !isPad {
            app.navigationBars.buttons.firstMatch.tap()
            sleep(1)
        }
        if isPad, !app.staticTexts["wiki"].exists {
            app.navigationBars.buttons.firstMatch.tap()
        }
        app.staticTexts["wiki"].firstMatch.tap()
        sleep(1)
        shot("\(isPad ? "pad" : "phone")-sidebar")
    }

    func testTabs() throws {
        try launch()
        guard !isPad else { throw XCTSkip("iPhone 전용") }
        app.buttons["백링크"].tap()
        sleep(2)
        shot("phone-backlinks-tab")
    }
}
