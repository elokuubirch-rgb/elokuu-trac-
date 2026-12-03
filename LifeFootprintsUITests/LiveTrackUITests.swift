import XCTest

final class LiveTrackUITests: XCTestCase {
    private func launch(fixture: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        for key in ["FP_UI_TEST", "FP_ISOLATED_REVIEW_STORE", "FP_SKIP_LOCATION",
                    "FP_SKIP_HEALTH_RESTORE"] {
            app.launchEnvironment[key] = "1"
        }
        if fixture { app.launchEnvironment["FP_LIVE_TRACK_FIXTURE"] = "1" }
        if !fixture, ProcessInfo.processInfo.environment["FP_FRESH_PERSISTENT_TEST"] == "1" {
            app.launchEnvironment.removeValue(forKey: "FP_ISOLATED_REVIEW_STORE")
        }
        app.launchEnvironment["FP_LANGUAGE"] = "zh-Hans"
        app.launch()
        if fixture { XCTAssertTrue(app.buttons["live-track-step"].waitForExistence(timeout: 15)) }
        return app
    }

    func testProductionMapShowsLocalizedQuietRecordingStatus() {
        let app = launch(fixture: false)
        let status = app.descendants(matching: .any)["live-recording-status"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        XCTAssertEqual(status.label, "记录已关闭")
        attach(app, "Production MapScreen with quiet recording status")
    }

    func testRealMeasurementsGrowSmoothlyWithoutNativeOverlayReplacement() throws {
        let app = launch()
        let step = app.buttons["live-track-step"]
        step.tap()
        let counts = app.staticTexts["live-track-counts"]
        XCTAssertTrue(counts.label.contains("measured=1 raw=1"))
        attach(app, "First measured dot before correction or save")
        step.tap()
        XCTAssertTrue(counts.label.contains("measured=2 raw=2"))
        app.buttons["live-track-replay"].tap()
        let completed = expectation(for: NSPredicate(format: "label CONTAINS %@", "raw=50"),
                                    evaluatedWith: counts)
        wait(for: [completed], timeout: 25)
        attach(app, "Measured corner and live tail after 4 Hz replay")
        let metricsElement = app.staticTexts["live-track-metrics"]
        let framesReady = expectation(for: NSPredicate { _, _ in
            let data = metricsElement.label.data(using: .utf8) ?? Data()
            let values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Double]
            return (values?["frameSamples"] ?? 0) >= 50
        }, evaluatedWith: metricsElement)
        wait(for: [framesReady], timeout: 5)
        let data = try XCTUnwrap(metricsElement.label.data(using: .utf8))
        let metrics = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Double])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Live map callback, geometry and draw timing"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("LIVE_MAP_METRICS=\(metricsElement.label)")
        XCTAssertEqual(metrics["overlayCount"], 1)
        XCTAssertEqual(metrics["overlayCreations"], 1)
        XCTAssertLessThan(try XCTUnwrap(metrics["updateP95MS"]), 16.67)
        XCTAssertLessThan(try XCTUnwrap(metrics["drawP95MS"]), 16.67)
        XCTAssertLessThanOrEqual(try XCTUnwrap(metrics["frameP95MS"]), 34,
                                 "Native animation callbacks must stay within the 30 fps floor")
        app.buttons["live-track-commit"].tap()
        step.tap()
        XCTAssertTrue(counts.label.contains("raw=51"))
        attach(app, "Committed history joins the next real measurement")
    }

    func testZoomFollowGestureGapAndReduceMotionRemainUsable() throws {
        let app = launch()
        let step = app.buttons["live-track-step"]
        step.tap()
        step.tap()
        let follow = app.buttons["live-track-follow"]
        follow.tap()
        XCTAssertEqual(follow.label, "跟随中")
        let map = app.maps.firstMatch
        XCTAssertTrue(map.exists)
        map.swipeLeft()
        XCTAssertEqual(follow.label, "跟随")
        app.buttons["live-track-zoom"].tap()
        attach(app, "Zoomed out shows only a fine line")
        app.buttons["live-track-zoom"].tap()
        app.buttons["live-track-gap"].tap()
        XCTAssertTrue(app.staticTexts["live-track-counts"].label.contains("segments=2"))
        app.buttons["live-track-motion"].tap()
        step.tap()
        XCTAssertEqual(app.buttons["live-track-motion"].label, "减少动态")
        attach(app, "Recording gap stays open with Reduce Motion enabled")
        let metrics = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(app.staticTexts["live-track-metrics"].label.utf8)) as? [String: Double])
        XCTAssertEqual(metrics["overlayCreations"], 1)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
