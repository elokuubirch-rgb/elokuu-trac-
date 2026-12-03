import XCTest

final class StartupLocationUITests: XCTestCase {
    private func app(mode: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = ["FP_UI_TEST": "1", "FP_ISOLATED_REVIEW_STORE": "1",
            "FP_DELAYED_LOCATION_FIXTURE": "1", "FP_SKIP_LOCATION": "1",
            "FP_SKIP_HEALTH_RESTORE": "1", "FP_TAB": "0", "FP_LANGUAGE": "zh-Hans"]
        if let mode { app.launchEnvironment["FP_LOCATION_FIXTURE_MODE"] = mode }
        return app
    }

    func testOneTapOnEmptyMapFollowsDelayedFixWithoutSecondTap() {
        let app = app()
        app.launch()
        let button = app.buttons["map-current-location"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        button.tap()
        let followed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "正在跟随当前位置"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [followed], timeout: 10), .completed)
        XCTAssertTrue(app.staticTexts["当前位置"].exists)
        XCTAssertFalse(app.staticTexts["正在获取当前位置"].exists)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Empty map follows delayed current position after one tap"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testNoFixEndsWaitingWithRetryFeedback() {
        let app = app(mode: "timeout")
        app.launch()
        let button = app.buttons["map-current-location"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        button.tap()
        XCTAssertTrue(app.staticTexts["暂时无法获取位置，请到开阔处重试"].waitForExistence(timeout: 5))
        XCTAssertEqual(button.value as? String, "")
    }

    func testDeniedPermissionCanBeRetriedWithoutStuckWaiting() {
        let app = app(mode: "denied")
        app.launch()
        let button = app.buttons["map-current-location"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        let feedback = app.staticTexts["请在设置中允许定位后重试"]
        button.tap()
        XCTAssertTrue(feedback.waitForExistence(timeout: 5))
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: feedback)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        button.tap()
        XCTAssertTrue(feedback.waitForExistence(timeout: 5))
        XCTAssertEqual(button.value as? String, "")
    }
}
