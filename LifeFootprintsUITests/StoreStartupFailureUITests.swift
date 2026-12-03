import XCTest

final class StoreStartupFailureUITests: XCTestCase {
    func testFailedStartupShowsRetryAndDiagnosticsWithoutEnteringApp() {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_ISOLATED_REVIEW_STORE"] = "1"
        app.launchEnvironment["FP_STARTUP_FAILURE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = "fr"
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchArguments = ["-UIPreferredContentSizeCategoryName",
                               "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let retry = app.buttons["store-startup-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(retry.isHittable)
        XCTAssertEqual(retry.label, "Réessayer")
        XCTAssertTrue(app.staticTexts["Impossible d’ouvrir les données Trace"].exists)
        XCTAssertTrue(app.buttons["store-startup-diagnostics"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Startup failure — French, accessibility text size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        retry.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertTrue(retry.isEnabled)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
    }
}
