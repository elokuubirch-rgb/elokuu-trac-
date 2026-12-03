import XCTest

final class MapTimeScopeUITests: XCTestCase {
    func testExactTodaySnapshotAppearsWithoutWaitingForSlowDatabaseAndHasNoYesterdayMenu() {
        let app = app()
        app.launchEnvironment["FP_MAP_STALE_PREVIEW_FIXTURE"] = "1"
        app.launchEnvironment["FP_MAP_WRONG_PREVIEW_FIXTURE"] = "1"
        app.launchEnvironment["FP_MAP_FAST_DAY_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(scope(app).waitForExistence(timeout: 10))
        let today = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", ";firstDayMS="), object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [today], timeout: 4), .completed,
            "An exact Today snapshot should not wait for the deliberately slow database")
        let value = scope(app).value as? String ?? ""
        XCTAssertTrue(value.hasPrefix("今天;photos=1;dots=4;routes=1;"))
        let milliseconds = Int(value.components(separatedBy: ";firstDayMS=").last ?? "") ?? Int.max
        XCTAssertLessThan(milliseconds, 1000, "Measure actual native layer submission, not UI test polling latency")
        scope(app).tap()
        XCTAssertFalse(app.buttons["map-scope-yesterday"].exists)
        XCTAssertTrue(app.buttons["map-scope-overview"].exists)
    }
    func testObsoleteSameDayPreviewNeverAppearsAsTodaysRoute() {
        let app = app()
        app.launchEnvironment["FP_MAP_STALE_PREVIEW_FIXTURE"] = "1"
        app.launchEnvironment["FP_MAP_WRONG_PREVIEW_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(scope(app).waitForExistence(timeout: 10))
        let stale = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "dots=3;routes=1"), object: scope(app))
        stale.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [stale], timeout: 4), .completed,
            "An obsolete same-day preview must not be published as today's recorded route")
        expect("今天;photos=1;dots=4;routes=1", app: app)
        proof("Fresh Today replaces obsolete preview without a route flash", app: app)
    }
    func testRecentRoutesAppearWhileFullHistoryIsStillLoadingFromStalePreview() {
        let app = app()
        app.launchEnvironment["FP_MAP_STALE_PREVIEW_FIXTURE"] = "1"
        app.launch()
        XCTAssertTrue(scope(app).waitForExistence(timeout: 10))
        let today = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH %@", "今天;photos=1;dots=4;routes=1"),
            object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [today], timeout: 4), .completed,
            "A saved recent route must not wait behind a slow full-history read")
        choose("map-scope-overview", app: app)
        let overview = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH %@", "总览;photos=2;dots=8;routes=2"),
            object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [overview], timeout: 4), .completed)
        proof("Recent routes before full history", app: app)
        choose("map-scope-today", app: app)
        let yesterday = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", ";photos=1;dots=4;routes=1"),
            object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [yesterday], timeout: 4), .completed)
        XCUIDevice.shared.press(.home)
        app.activate()
        let restored = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", ";photos=1;dots=4;routes=1"),
            object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 4), .completed,
            "Cancelling the historical read must not leave the returning map stuck loading")
    }
    private func app(language: String = "zh-Hans", empty: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = ["FP_UI_TEST": "1", "FP_ISOLATED_REVIEW_STORE": "1",
            "FP_MAP_TIME_FIXTURE": "1", "FP_SKIP_LOCATION": "1", "FP_SKIP_HEALTH_RESTORE": "1",
            "FP_TAB": "0", "FP_LANGUAGE": language]
        if empty { app.launchEnvironment["FP_MAP_EMPTY_TODAY"] = "1" }
        return app
    }
    private func scope(_ app: XCUIApplication) -> XCUIElement { app.buttons["map-time-scope"] }
    private func expect(_ text: String, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scope(app).waitForExistence(timeout: 15), file: file, line: line)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: scope(app))
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed, file: file, line: line)
    }
    private func choose(_ id: String, app: XCUIApplication) {
        scope(app).tap()
        let entry = app.buttons[id]
        XCTAssertTrue(entry.waitForExistence(timeout: 4)); entry.tap()
    }
    private func proof(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testDefaultTodayOverviewAndReturnFilterRealPhotosDotsAndRoutes() {
        let app = app(); app.launch()
        expect("今天;photos=1;dots=4;routes=1", app: app)
        proof("Map defaults to Today", app: app)
        scope(app).tap(); proof("Upper-left time menu", app: app)
        app.buttons["map-scope-overview"].tap()
        expect("总览;photos=2;dots=8;routes=2", app: app)
        proof("Overview includes both days", app: app)
        choose("map-scope-today", app: app)
        expect("今天;photos=1;dots=4;routes=1", app: app)
    }

    func testRapidScopeChangesKeepLatestSelectionAndRelaunchDefaultsToday() {
        let app = app(); app.launch()
        expect("今天;photos=1;dots=4;routes=1", app: app)
        for _ in 0..<3 {
            choose("map-scope-overview", app: app)
            choose("map-scope-today", app: app)
        }
        expect("今天;photos=1;dots=4;routes=1", app: app)
        choose("map-scope-overview", app: app)
        expect("总览;photos=2;dots=8;routes=2", app: app)
        app.buttons["统计"].tap(); app.buttons["地图"].tap()
        expect("总览;photos=2;dots=8;routes=2", app: app)
        XCUIDevice.shared.press(.home)
        app.activate()
        expect("总览;photos=2;dots=8;routes=2", app: app)
        app.terminate(); app.launch()
        expect("今天;photos=1;dots=4;routes=1", app: app)
    }

    func testEmptyTodayCanOpenOverview() {
        let app = app(empty: true); app.launch()
        expect("今天;photos=0;dots=0;routes=0", app: app)
        XCTAssertTrue(app.staticTexts["今天还没有照片或轨迹"].waitForExistence(timeout: 8))
        proof("Empty Today keeps overview available", app: app)
        choose("map-scope-overview", app: app)
        expect("总览;photos=1;dots=4;routes=1", app: app)
    }

    func testFourLocalesKeepNativeMenuUsableWithLargeText() {
        for (language, today, overview) in [("zh-Hans", "今天", "总览"), ("zh-Hant", "今天", "總覽"),
            ("en", "Today", "Overview"), ("fr", "Aujourd’hui", "Vue d’ensemble")] {
            let app = app(language: language)
            app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            app.launch()
            expect("\(today);photos=1;dots=4;routes=1", app: app)
            XCTAssertTrue(scope(app).isHittable)
            scope(app).tap()
            XCTAssertTrue(app.buttons["map-scope-overview"].isHittable)
            proof("Map time menu large text \(language)", app: app)
            app.buttons["map-scope-overview"].tap()
            expect("\(overview);photos=2;dots=8;routes=2", app: app)
            proof("Overview large text \(language)", app: app)
            app.terminate()
        }
    }

}
