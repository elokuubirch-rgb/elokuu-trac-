import XCTest

final class RecordingFlowUITests: XCTestCase {
    private func application(language: String = "zh-Hans") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = language
        app.launchEnvironment["FP_TAB"] = "2"
        return app
    }
    private func capture(_ app: XCUIApplication, name: String) {
        let proof = XCTAttachment(screenshot: app.screenshot()); proof.name = name; proof.lifetime = .keepAlways
        add(proof)
    }
    func testRecordingDiagnosticsIsReadableAndReturnsToSettings() {
        let app = application(); app.launch()
        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        let link = app.buttons["recording-health-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5)); link.tap()
        XCTAssertTrue(app.navigationBars["记录诊断"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["最近保存成功"].exists)
        XCTAssertTrue(app.staticTexts["recording-status-value"].label.contains("后台记录已关闭"))
        capture(app, name: "recording-diagnostics-zh")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
    }
    func testUnavailableStoreShowsRecoverableFailureInsteadOfCrashingOrEmptyMap() {
        let app = application()
        app.launchEnvironment["FP_FORCE_STORE_FAILURE"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["storage-recovery-title"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["暂时无法打开数据"].waitForExistence(timeout: 10))
        let retry = app.buttons["retry-storage-button"]
        XCTAssertTrue(retry.exists)
        if retry.isEnabled { retry.tap() }
        XCTAssertTrue(app.staticTexts["暂时无法打开数据"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["统计"].exists)
        capture(app, name: "storage-recovery-zh")
    }
    func testUnavailableStoreRemainsScrollableAtLargestTextSize() {
        let app = application()
        app.launchEnvironment["FP_FORCE_STORE_FAILURE"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["storage-recovery-title"].waitForExistence(timeout: 10))
        let retry = app.buttons["retry-storage-button"]
        for _ in 0..<6 where !retry.isHittable { app.swipeUp() }
        XCTAssertTrue(retry.isHittable)
        capture(app, name: "storage-recovery-largest-text")
    }
    func testRecordingDiagnosticsRemainsScrollableAtLargestTextSize() {
        let app = application()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        let link = app.buttons["recording-health-link"]
        for _ in 0..<5 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable); link.tap()
        XCTAssertTrue(app.navigationBars["记录诊断"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["recording-status-value"].exists)
        for _ in 0..<6 where !app.staticTexts["成功交付的点"].isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["成功交付的点"].exists)
        let note = app.staticTexts["recording-limit-note"]
        let tab = app.buttons["统计"]
        for _ in 0..<8 {
            if note.exists, note.frame.maxY <= tab.frame.minY - 2 { break }
            app.swipeUp()
        }
        XCTAssertTrue(note.exists)
        XCTAssertLessThanOrEqual(note.frame.maxY, tab.frame.minY - 2)
        capture(app, name: "recording-diagnostics-largest-text")
    }
    func testEnglishRecordingDiagnosticsUsesLocalizedLabels() {
        let app = application(language: "en"); app.launch()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        let link = app.buttons["recording-health-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5)); link.tap()
        XCTAssertTrue(app.navigationBars["Recording diagnostics"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Last successful save"].exists)
    }
    func testDurationSummaryAppearsInStatsAndDiagnostics() {
        let app = application()
        app.launchEnvironment["FP_RECORDING_DURATION_FIXTURE"] = "1"
        app.launch()
        let coverage = app.staticTexts["recording-coverage-value"]
        XCTAssertTrue(coverage.waitForExistence(timeout: 10))
        let statsCoverage = coverage.label
        XCTAssertTrue(statsCoverage.contains("55"))
        capture(app, name: "recording-duration-stats-zh")
        app.buttons["设置"].tap()
        app.buttons["recording-health-link"].tap()
        for _ in 0..<5 where !coverage.isHittable { app.swipeUp() }
        XCTAssertTrue(coverage.isHittable)
        XCTAssertEqual(coverage.label, statsCoverage)
        XCTAssertTrue(app.staticTexts["recording-stationary-duration"].exists)
        capture(app, name: "recording-duration-diagnostics-zh")
    }
    func testEmptyCoverageDoesNotClaimZeroOrFullCoverage() {
        let app = application(); app.launch()
        XCTAssertTrue(app.staticTexts["recording-coverage-empty"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["recording-coverage-value"].exists)
    }
    func testEnglishDurationSummaryAtLargestTextSizeRemainsScrollable() {
        let app = application(language: "en")
        app.launchEnvironment["FP_RECORDING_DURATION_FIXTURE"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        let rules = app.buttons["Measurement rules"]
        for _ in 0..<12 where !rules.isHittable { app.swipeUp() }
        XCTAssertTrue(rules.isHittable)
        capture(app, name: "recording-duration-largest-en-values")
        rules.tap()
        let note = app.staticTexts["recording-duration-note"]
        for _ in 0..<10 where !note.isHittable { app.swipeUp() }
        XCTAssertTrue(note.isHittable)
        XCTAssertTrue(note.label.contains("120 seconds"))
        XCTAssertFalse(note.label.contains("仅统计"))
        capture(app, name: "recording-duration-largest-en")
    }
}
