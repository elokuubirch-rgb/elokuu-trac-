import XCTest

final class AppVersionUITests: XCTestCase {
    func testVersionIdentityCanBeOpenedFromSettingsAndReturns() {
        let app = XCUIApplication()
        app.launchEnvironment = ["FP_UI_TEST":"1", "FP_ISOLATED_REVIEW_STORE":"1", "FP_SKIP_LOCATION":"1",
            "FP_SKIP_HEALTH_RESTORE":"1", "FP_TAB":"2", "FP_LANGUAGE":"zh-Hans"]
        app.launch()
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 15))
        app.buttons["设置"].tap()
        let link = app.buttons["app-version-link"]
        for _ in 0..<8 {
            if link.exists && link.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(link.exists); link.tap()
        XCTAssertTrue(app.navigationBars["版本信息"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.otherElements["app-version-value"].exists || app.staticTexts["版本"].exists)
        XCTAssertTrue(app.staticTexts["功能范围尚未完成整合。"].exists || app.staticTexts["此构建未包含可核验的版本标记。"].exists)
        let proof = XCTAttachment(screenshot: app.screenshot()); proof.name = "Trace version identity"; proof.lifetime = .keepAlways; add(proof)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
    }
}
