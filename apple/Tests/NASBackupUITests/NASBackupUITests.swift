import XCTest

@MainActor
final class NASBackupUITests: XCTestCase {
    func testInterfaceLanguages() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-onboarded", "YES"]
        app.launch()
        for (button, title) in [("English", "App language"), ("中文", "界面语言")] {
            let settings = app.buttons["Settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 12))
            settings.tap()
            let option = app.buttons[button]
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            app.terminate()
            app.launch()
            XCTAssertTrue(settings.waitForExistence(timeout: 12))
            settings.tap()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            app.terminate()
            app.launch()
        }
        #endif
    }

    func testSaveAddressAndVerifySyntheticToneAfterRelaunch() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The local receiver is simulator-only")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LINSON_TLS_FIXTURE"] == "1")
        let app = XCUIApplication()
        app.launchArguments = ["-onboarded", "YES", "-jotto.interfaceLanguage", "zh-Hans"]
        app.launch()
        openBackupSettings(app)
        let address = element("nasBackupAddress", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        if app.buttons["nasBackupClearAddress"].exists { app.buttons["nasBackupClearAddress"].tap() }
        address.tap()
        let endpoint = "https://localhost:38765/api/private-audio/segments"
        address.typeText(endpoint)
        let key = app.secureTextFields["nasBackupKey"]
        key.tap()
        key.typeText("Jotto-Simulator-Fixture-Only")
        app.buttons["nasBackupSave"].tap()
        XCTAssertEqual(address.value as? String, endpoint)
        XCTAssertFalse((key.value as? String ?? "").contains("Fixture"))

        app.terminate()
        app.launch()
        openBackupSettings(app)
        XCTAssertEqual(address.value as? String, endpoint)
        // The test button deliberately uploads only the generated tone.
        let test = app.buttons["nasBackupTest"]
        for _ in 0..<4 where !test.isHittable { app.swipeUp() }
        XCTAssertTrue(test.isHittable)
        test.tap()
        let verified = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "回执已核验")).firstMatch
        XCTAssertTrue(verified.waitForExistence(timeout: 12))
        let lastSuccess = element("nasBackupLastSuccess", in: app)
        XCTAssertTrue(lastSuccess.label.contains("暂无"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "NAS backup received a synthetic test receipt"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        #endif
    }

    private func openBackupSettings(_ app: XCUIApplication) {
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let backup = element("nasBackupSettings", in: app)
        for _ in 0..<4 where !backup.isHittable { app.swipeUp() }
        XCTAssertTrue(backup.isHittable)
        backup.tap()
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
