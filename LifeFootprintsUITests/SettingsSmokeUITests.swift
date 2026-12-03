import XCTest

final class SettingsSmokeUITests: XCTestCase {
    func testRestoreEntryExplainsReplacementWithoutMutatingData() {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_ISOLATED_REVIEW_STORE"] = "1"
        app.launchEnvironment["FP_TAB"] = "2"
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = "zh-Hans"
        app.launch()
        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        let entry = app.buttons["restore-trace-backup"]
        XCTAssertTrue(scrollUntilVisible(entry, in: app))
        entry.tap()
        XCTAssertTrue(app.navigationBars["恢复 Trace 备份"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["choose-trace-backup"].isHittable)
        XCTAssertFalse(app.buttons["confirm-trace-restore"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Restore backup entry and replacement disclosure"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
    private func scrollUntilVisible(
        _ element: XCUIElement,
        in app: XCUIApplication,
        attempts: Int = 10
    ) -> Bool {
        for _ in 0..<attempts {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
        }
        return element.exists && element.isHittable
    }

    func testSettingsUsesConfigurationOnlyInformationArchitecture() {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_ISOLATED_REVIEW_STORE"] = "1"
        app.launchEnvironment["FP_TAB"] = "2"
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = "zh-Hans"
        app.launch()

        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 8))
        app.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.switches["health-auto-sync-toggle"].exists)
        XCTAssertTrue(app.staticTexts["自动记录"].exists)
        XCTAssertTrue(app.staticTexts["回顾"].exists)
        XCTAssertTrue(app.staticTexts["地图"].exists)
        XCTAssertFalse(app.staticTexts["数据来源"].exists)
        XCTAssertFalse(app.buttons["health-sync-now"].exists)
        XCTAssertTrue(scrollUntilVisible(app.staticTexts["数据与备份"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.buttons["export-tracks-csv"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.buttons["export-trace-backup"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.staticTexts["备份不含相册原图，且未加密；请保存到可信位置。"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.staticTexts["缓存"], in: app))
        XCTAssertTrue(app.buttons["clear-trajectory-cache"].exists)
        XCTAssertTrue(scrollUntilVisible(app.staticTexts["通用"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.staticTexts["数据管理"], in: app))
        XCTAssertTrue(scrollUntilVisible(app.buttons["reset-all-local-data"], in: app))
    }
}
