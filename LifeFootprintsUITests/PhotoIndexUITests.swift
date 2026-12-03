import XCTest

final class PhotoIndexUITests: XCTestCase {
    func testRealSystemPhotoCreationLocationEditAndConfirmedDeletionPreserveHistory() {
        let app = makeApp(tab: "1")
        app.launchEnvironment["FP_PHOTOKIT_FIXTURE"] = "1"
        app.launch()
        let status = app.staticTexts["photo-kit-fixture-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        app.buttons["photo-kit-fixture-create"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if system.buttons["允许完全访问"].waitForExistence(timeout: 2) { system.buttons["允许完全访问"].tap() }
        waitLabel("review-only", element: status)
        app.buttons["photo-kit-fixture-move"].tap()
        waitLabel("located", element: status)
        app.buttons["photo-kit-fixture-delete"].tap()
        let confirm = system.buttons["Delete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        waitLabel("history-preserved", element: status)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Real PhotoKit deletion preserves indexed history"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
    func testCategoryCountUsesWholePoolAndRapidSwitchKeepsLatestSelection() {
        let app = makeApp(tab: "1")
        app.launchEnvironment["FP_SEED_PHOTOS"] = "1"
        app.launchEnvironment["FP_PHOTO_INDEX_FIXTURE"] = "1"
        app.launch()
        let filter = app.buttons["review-media-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        waitValue("39", element: filter)
        filter.tap()
        app.buttons["review-filter-screenshot"].tap()
        waitValue("13", element: filter)
        filter.tap()
        app.buttons["review-filter-livePhoto"].tap()
        filter.tap()
        app.buttons["review-filter-all"].tap()
        waitValue("39", element: filter)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Photo category pool count and stable overview"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testManualRescanUsesSystemPhotosAndReportsCommittedResult() {
        let app = makeApp(tab: "2")
        app.launch()
        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        let scan = app.buttons["rescan-photos"]
        for _ in 0..<8 {
            if scan.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(scan.isHittable)
        scan.tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let full = system.buttons["允许完全访问"]
        if full.waitForExistence(timeout: 3) { full.tap() }
        let result = app.alerts["导入完成"]
        XCTAssertTrue(result.waitForExistence(timeout: 15), app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Photo rescan committed feedback"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func makeApp(tab: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_ISOLATED_REVIEW_STORE"] = "1"
        app.launchEnvironment["FP_TAB"] = tab
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = "zh-Hans"
        return app
    }
    private func waitValue(_ value: String, element: XCUIElement) {
        expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: element)
        waitForExpectations(timeout: 10)
    }
    private func waitLabel(_ label: String, element: XCUIElement) {
        expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: element)
        waitForExpectations(timeout: 10)
    }
}
