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
        if !extra.contains("-LeafShowSync"), done.waitForExistence(timeout: 3) { done.tap() }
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

    /// 설정 → 서비스 연결 → GitHub → 브라우저로 연결 → 승인 코드 표시까지.
    /// 실제 GitHub 에 device code 를 요청하므로(승인은 하지 않음) LEAF_TEST_DEVICE_FLOW=1 일 때만 돈다.
    func testConnectServiceShowsDeviceCode() throws {
        guard ProcessInfo.processInfo.environment["LEAF_TEST_DEVICE_FLOW"] == "1" else {
            throw XCTSkip("LEAF_TEST_DEVICE_FLOW=1 일 때만 실행 (GitHub 에 요청을 보냄)")
        }
        let prefix = isPad ? "pad" : "phone"
        app.launch()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        XCTAssertTrue(app.buttons["settings-add-connection"].waitForExistence(timeout: 5))
        shot("\(prefix)-settings")
        app.buttons["settings-add-connection"].tap()
        XCTAssertTrue(app.buttons["connect-github"].waitForExistence(timeout: 5))
        shot("\(prefix)-connect-chooser")
        app.buttons["connect-github"].tap()
        XCTAssertTrue(app.buttons["connect-browser"].waitForExistence(timeout: 5))
        shot("\(prefix)-connect-github")
        app.buttons["connect-browser"].tap()
        XCTAssertTrue(app.staticTexts["device-user-code"].waitForExistence(timeout: 20))
        shot("\(prefix)-connect-device-code")
        app.buttons["device-copy-open"].tap()
        sleep(3)
        shot("\(prefix)-connect-web-auth")
    }

    /// 저장 위치 선택 화면의 [저장] 버튼 (시스템 언어에 따라 Save)
    private var pickerSaveButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN %@", ["저장", "Save"])).firstMatch
    }

    /// 저장 위치 선택 시트를 위쪽 손잡이에서 아래로 끌어 닫는다 (목록을 끌면 스크롤만 된다).
    private func dismissPicker() {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09))
        top.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        sleep(2)
        shot("\(isPad ? "pad" : "phone")-saveas-after-dismiss")
    }

    /// 문서 툴바 "다른 형식으로 저장" → PDF로 저장 → 파일 앱 저장 위치 선택 화면이 뜬다. "공유…" 하위 메뉴도 확인한다.
    func testSaveAsOtherFormatShowsPicker() throws {
        let prefix = isPad ? "pad" : "phone"
        try launch(["-LeafOpenDoc", "wiki/Syntax.md"])
        func openMenu() {
            let menu = app.buttons["export-menu"]
            if !menu.waitForExistence(timeout: 5) {
                // 좁은 화면은 툴바 버튼이 "더 보기"로 밀릴 수 있다.
                app.navigationBars.buttons.allElementsBoundByIndex.last?.tap()
            }
            XCTAssertTrue(menu.waitForExistence(timeout: 5))
            menu.tap()
        }
        openMenu()
        XCTAssertTrue(app.buttons["export-pdf"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["export-html"].exists)
        XCTAssertTrue(app.buttons["export-markdown"].exists)
        shot("\(prefix)-saveas-menu")
        app.buttons["export-share"].tap()
        XCTAssertTrue(app.buttons["share-pdf"].waitForExistence(timeout: 5))
        shot("\(prefix)-saveas-share-menu")
        app.buttons["share-pdf"].tap()
        // 공유 시트
        sleep(4)
        shot("\(prefix)-saveas-share-sheet")
        let close = app.buttons["Close"].exists ? app.buttons["Close"] : app.buttons["닫기"]
        if close.exists { close.tap() } else { app.swipeDown() }
        sleep(1)

        openMenu()
        XCTAssertTrue(app.buttons["export-pdf"].waitForExistence(timeout: 5))
        app.buttons["export-pdf"].tap()
        // 저장 위치 선택 화면(문서 피커)이 뜬다.
        sleep(5)
        shot("\(prefix)-saveas-pdf-picker")
        if let wait = ProcessInfo.processInfo.environment["LEAF_PICKER_WAIT"], let seconds = UInt32(wait) { sleep(seconds) }
        // 저장 위치 선택 화면의 [저장] 버튼 (시스템 언어에 따라 Save)
        let save = pickerSaveButton
        XCTAssertTrue(save.waitForExistence(timeout: 5), "저장 위치 선택 화면이 떠야 한다")
        dismissPicker()

        // HTML·Markdown도 저장 위치 선택 화면까지
        for format in ["html", "markdown"] {
            sleep(2)
            openMenu()
            XCTAssertTrue(app.buttons["export-\(format)"].waitForExistence(timeout: 5))
            app.buttons["export-\(format)"].tap()
            let save = pickerSaveButton
            XCTAssertTrue(save.waitForExistence(timeout: 20), "\(format): 저장 위치 선택 화면이 떠야 한다")
            shot("\(prefix)-saveas-\(format)-picker")
            if let wait = ProcessInfo.processInfo.environment["LEAF_PICKER_WAIT"], let seconds = UInt32(wait) { sleep(seconds) }
            // LEAF_PICKER_SAVE=1: Markdown은 실제로 [저장]을 눌러 md와 _files 폴더가 함께 복사되는지 본다 (앱 Documents에 저장됨).
            if format == "markdown", ProcessInfo.processInfo.environment["LEAF_PICKER_SAVE"] == "1" {
                save.tap()
                sleep(3)
                shot("\(prefix)-saveas-markdown-saved")
            } else {
                dismissPicker()
            }
        }
    }

    /// 사이드바의 새 문서 버튼 → 이름 입력 → 만들기 → 편집기가 새 문서의 초기 내용으로 열린다.
    func testNewDocumentButtonOpensEditor() throws {
        let name = "UI 새 문서 \(Int(Date().timeIntervalSince1970))"
        let vault = ProcessInfo.processInfo.environment["LEAF_TEST_VAULT"] ?? ""
        try launch(["-LeafOpenDoc", "wiki/Syntax.md"])
        // 만든 문서는 아무것도 안 쓰고 떠나면 앱이 지우지만, 테스트가 중간에 끝나도 남지 않게 지운다.
        addTeardownBlock { try? FileManager.default.removeItem(atPath: vault + "/wiki/\(name).md") }
        let button = app.buttons["new-document"]
        // iPhone은 문서 화면이 먼저 보이므로 사이드바로 돌아간다.
        if !button.waitForExistence(timeout: 5) {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        let field = app.textFields["new-entry-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue((field.value as? String ?? "").hasPrefix("새 문서"))
        // 열린 문서(wiki/Syntax.md)의 폴더가 기본 위치다.
        XCTAssertTrue(app.buttons["new-entry-location"].label.contains("wiki"))
        shot("\(isPad ? "pad" : "phone")-new-document-sheet")
        // 잘못된 이름이면 이유를 보여 주고 만들기를 막는다.
        field.typeText("a:b")
        XCTAssertTrue(app.staticTexts["new-entry-problem"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["new-entry-create"].isEnabled)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + name)
        XCTAssertTrue(app.buttons["new-entry-create"].isEnabled)
        app.buttons["new-entry-create"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual((editor.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), "# \(name)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault + "/wiki/\(name).md"))
        shot("\(isPad ? "pad" : "phone")-new-document-editor")
    }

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

    /// 사이드바의 볼트 이름(큰 제목)을 누르면 볼트 목록이 열리고, 현재 볼트에 체크가 있다.
    func testVaultListFromTitle() throws {
        try launch()
        if !isPad {
            app.navigationBars.buttons.firstMatch.tap()
            sleep(1)
        }
        if isPad, !app.staticTexts["wiki"].exists {
            app.navigationBars.buttons.firstMatch.tap()
        }
        shot("\(isPad ? "pad" : "phone")-sidebar-title")
        let title = app.buttons["vault-switcher"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        XCTAssertTrue(app.buttons["vaults-clone"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["vaults-open-folder"].exists)
        sleep(1)
        shot("\(isPad ? "pad" : "phone")-vault-list")
    }

    func testEditToolbarWithKeyboard() throws {
        try launch()
        guard !isPad else { throw XCTSkip("iPhone 전용") }
        app.buttons["편집"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        sleep(1)
        shot("phone-edit-keyboard")
        print("NAVBAR", app.navigationBars.firstMatch.debugDescription)
    }

    /// 복제 화면: SSH 주소를 붙여 넣으면 https로 바뀌고 GitHub 안내가 나온다.
    func testCloneFormNormalizesSSH() throws {
        let dir = ProcessInfo.processInfo.environment["LEAF_SHOT_DIR"]
        app.launchArguments = ["-LeafReset", "YES"]
        app.launch()
        app.buttons["저장소 복제"].firstMatch.tap()
        let field = app.textFields["https://github.com/사용자/저장소.git"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("git@github.com:colus3/leaf-test-vault.git")
        sleep(2)
        XCTAssertEqual(field.value as? String, "https://github.com/colus3/leaf-test-vault.git")
        XCTAssertTrue(app.staticTexts["SSH 주소를 https 주소로 바꿨습니다. 토큰으로 인증합니다."].exists)
        XCTAssertTrue(app.buttons["토큰 만들기 ↗"].exists)
        if let dir { try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: dir).appending(path: "clone-form-ssh.png")) }
    }

    /// 동기화 시트의 자동 동기화 섹션 (git 볼트 필요)
    func testAutoSyncSection() throws {
        try launch(["-LeafShowSync", "YES"])
        XCTAssertTrue(app.navigationBars["동기화"].waitForExistence(timeout: 10))
        app.swipeUp(); app.swipeUp()
        sleep(1)
        shot("phone-auto-sync")
    }

    func testTabs() throws {
        try launch()
        guard !isPad else { throw XCTSkip("iPhone 전용") }
        app.buttons["백링크"].tap()
        sleep(2)
        shot("phone-backlinks-tab")
    }
    /// 쓰면서 미리보기: iPad는 나란히 → 미리보기 → 편집, iPhone은 편집 ↔ 미리보기. 입력이 미리보기에 반영된다.
    func testEditorPreview() throws {
        let vault = try XCTUnwrap(ProcessInfo.processInfo.environment["LEAF_TEST_VAULT"])
        let path = vault + "/wiki/미리보기 테스트.md"
        let source = "# 미리보기 테스트\n\n홈: [[index]], 없는 문서: [[아직 없음]]\n\n![[leaf.svg|80]]\n\n> [!tip] 팁\n> callout도 보입니다.\n\n"
        try source.write(toFile: path, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        try launch(["-LeafOpenDoc", "wiki/미리보기 테스트.md", "-LeafEdit", "YES"])
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))

        if isPad {
            let split = app.buttons["나란히"]
            XCTAssertTrue(split.waitForExistence(timeout: 5))
            split.tap()
            XCTAssertTrue(app.webViews.staticTexts["callout도 보입니다."].waitForExistence(timeout: 10))
            editor.tap()
            editor.typeText("## 새로 쓴 헤딩\n")
            XCTAssertTrue(app.webViews.staticTexts["새로 쓴 헤딩"].waitForExistence(timeout: 10), "입력이 미리보기에 반영돼야 한다")
            sleep(1)
            shot("pad-editor-split")
            app.buttons["미리보기"].tap()
            XCTAssertFalse(editor.waitForExistence(timeout: 1))
            shot("pad-editor-preview")
            app.buttons["편집"].tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            shot("pad-editor-edit")
        } else {
            // 이전 실행에서 미리보기로 끝났으면 편집으로 돌린다.
            let back = app.buttons["원문 편집"]
            if back.exists {
                back.tap()
            }
            editor.tap()
            editor.typeText("## 새로 쓴 헤딩\n")
            shot("phone-editor-edit")
            app.buttons["미리보기"].tap()
            XCTAssertTrue(app.webViews.staticTexts["새로 쓴 헤딩"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.webViews.staticTexts["callout도 보입니다."].exists)
            sleep(1)
            shot("phone-editor-preview")
            app.buttons["원문 편집"].tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
        }
    }
}

/// 실제 GitHub 저장소로 clone → 동기화 시트 → 편집 → Commit+Push를 앱 UI로 확인한다.
/// 토큰은 환경변수(TEST_RUNNER_LEAF_TEST_TOKEN)로만 앱에 전달하고, 화면에서는 SecureField로 가려진다.
final class RemoteFlowTests: XCTestCase {
    func testCloneEditPush() throws {
        let env = ProcessInfo.processInfo.environment
        guard let token = env["LEAF_TEST_TOKEN"], !token.isEmpty, let dir = env["LEAF_SHOT_DIR"] else {
            throw XCTSkip("LEAF_TEST_TOKEN / LEAF_SHOT_DIR 환경변수가 없습니다")
        }
        let app = XCUIApplication()
        app.launchEnvironment["LEAF_TEST_TOKEN"] = token
        app.launchEnvironment["LEAF_TEST_USER"] = "colus3"
        app.launchArguments = ["-LeafReset", "YES", "-gitAuthorName", "Leaf Test", "-gitAuthorEmail", "leaf-test@example.invalid"]
        app.launch()

        func shot(_ name: String) {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: dir).appending(path: "remote-" + name + ".png"))
        }

        // 배지가 붙으면 라벨이 "1, 동기화" 처럼 바뀌므로 CONTAINS로 찾는다.
        let syncTab = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "동기화")).firstMatch
        // 1) clone
        let cloneButton = app.buttons["저장소 복제"].firstMatch
        XCTAssertTrue(cloneButton.waitForExistence(timeout: 10))
        cloneButton.tap()
        let urlField = app.textFields["https://github.com/user/wiki.git"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 5))
        urlField.tap()
        urlField.typeText("https://github.com/colus3/leaf-test-vault.git")
        shot("1-clone-form")
        app.buttons["복제"].tap()
        XCTAssertTrue(syncTab.waitForExistence(timeout: 90), "clone 후 git 볼트가 열려야 한다")
        sleep(3)
        shot("2-cloned-home")

        // 2) 동기화 시트: 브랜치, 변경 없음
        syncTab.tap()
        XCTAssertTrue(app.staticTexts["브랜치"].waitForExistence(timeout: 10))
        shot("3-sync-clean")
        app.buttons["완료"].tap()

        // 3) 편집
        app.buttons["편집"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("\n\niOS UI 테스트 \(Int(Date().timeIntervalSince1970))\n")
        sleep(2)
        shot("4-edited")
        if !app.buttons["읽기"].exists { print("NAVBAR", app.navigationBars.firstMatch.debugDescription) }
        app.buttons["읽기"].tap()
        sleep(2)

        shot("4b-after-read")
        // 4) 변경 목록 + Commit+Push
        syncTab.tap()
        XCTAssertTrue(app.staticTexts["변경된 파일 (1)"].waitForExistence(timeout: 10))
        shot("5-sync-dirty")
        app.buttons["Commit + Push"].tap()
        let done = app.staticTexts["commit하고 push했습니다."]
        XCTAssertTrue(done.waitForExistence(timeout: 60), "push가 성공해야 한다")
        shot("6-pushed")
    }

}
