import XCTest

final class NaturalTrackUITests: XCTestCase {
    func testNaturalTrackAtBothZoomLevels() {
        let app = XCUIApplication()
        for key in ["FP_UI_TEST", "FP_ISOLATED_REVIEW_STORE", "FP_SKIP_LOCATION",
                    "FP_SKIP_HEALTH_RESTORE", "FP_NATURAL_TRACK_FIXTURE"] {
            app.launchEnvironment[key] = "1"
        }
        app.launch()
        let zoom = app.buttons["natural-track-zoom"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 15))
        // Allow native MapKit tiles to finish; geometry itself is deterministic/offline.
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        attach(app, name: "Zoomed out — line only")
        zoom.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(zoom.label, "Zoom out: lines only")
        attach(app, name: "Zoomed in — solid points and natural line")
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
