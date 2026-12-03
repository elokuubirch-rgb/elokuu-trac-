import XCTest

final class ObservationEvidenceUITests: XCTestCase {
    private func app(language: String = "zh-Hans", fixture: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["FP_UI_TEST"] = "1"
        app.launchEnvironment["FP_ISOLATED_REVIEW_STORE"] = "1"
        app.launchEnvironment["FP_TAB"] = "2"
        app.launchEnvironment["FP_SKIP_LOCATION"] = "1"
        app.launchEnvironment["FP_SKIP_HEALTH_RESTORE"] = "1"
        app.launchEnvironment["FP_LANGUAGE"] = language
        if fixture { app.launchEnvironment["FP_EVIDENCE_FIXTURE"] = "1" }
        return app
    }
    private func settings(_ app: XCUIApplication, label: String = "设置") {
        app.launch()
        XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 10))
        app.buttons[label].tap()
    }
    private func openEvidence(_ app: XCUIApplication) {
        let entry = app.buttons["observation-evidence-link"]
        for _ in 0..<8 {
            if entry.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(entry.isHittable)
        entry.tap()
    }
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testRetentionRequiresConfirmationAndCancelKeepsItOff() {
        let app = app()
        settings(app)
        let toggle = app.switches["raw-evidence-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        if !toggle.isHittable { app.swipeUp() }
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(app.alerts["保留原始定位证据？"].waitForExistence(timeout: 3))
        screenshot(app, "Raw retention consent and bounded capacity")
        app.alerts.buttons["取消"].tap()
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.switches.firstMatch.tap()
        app.alerts.buttons["开启留存"].tap()
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "0")
    }
    func testMeasuredAndExcludedEvidenceAreDistinctAtLargeType() {
        let app = app(fixture: true)
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        settings(app)
        openEvidence(app)
        XCTAssertTrue(app.navigationBars["定位证据"].waitForExistence(timeout: 5))
        for (id, text) in [("evidence-row-accepted", "算法接受"), ("evidence-row-excluded", "定位精度不足")] {
            let row = app.descendants(matching: .any).matching(identifier: id).firstMatch
            for _ in 0..<8 {
                if row.exists && row.isHittable { break }
                app.swipeUp()
            }
            XCTAssertTrue(row.isHittable)
            XCTAssertTrue(row.label.contains(text))
            screenshot(app, "\(id) at accessibility XXXL")
        }
        let pagination = app.buttons["evidence-next-page"]
        for _ in 0..<6 {
            if pagination.exists && pagination.frame.maxY < app.frame.maxY - 100 { break }
            app.swipeUp()
        }
        XCTAssertTrue(pagination.exists)
        XCTAssertFalse(pagination.isEnabled)
        XCTAssertGreaterThanOrEqual(pagination.frame.minX, 0)
        XCTAssertLessThanOrEqual(pagination.frame.maxX, app.frame.maxX)
        XCTAssertLessThan(pagination.frame.maxY, app.frame.maxY - 100)
        screenshot(app, "Adaptive pagination above floating navigation at accessibility XXXL")
    }
    func testEvidenceEmptyStateAcrossFourLanguages() {
        for (language, settingsLabel, title, empty) in [
            ("zh-Hans", "设置", "定位证据", "这一天没有留存原始观测。开启留存后，只记录新的定位回调。"),
            ("zh-Hant", "設定", "定位證據", "這一天沒有留存原始觀測。開啟留存後，只記錄新的定位回呼。"),
            ("en", "Settings", "Location evidence", "No raw observations were retained for this day. Enabling retention only records new location callbacks."),
            ("fr", "Réglages", "Observations de localisation", "Aucune observation brute conservée ce jour. L’activation ne conserve que les nouveaux retours de localisation.")
        ] {
            let app = app(language: language)
            settings(app, label: settingsLabel)
            openEvidence(app)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts[empty].exists)
            screenshot(app, "Evidence empty state \(language)")
            app.terminate()
        }
    }
    func testReadFailureOffersRetryAndDoesNotPretendDataIsEmpty() {
        let app = app(fixture: true)
        app.launchEnvironment["FP_EVIDENCE_INVALID"] = "1"
        settings(app)
        openEvidence(app)
        XCTAssertTrue(app.staticTexts["定位证据读取失败，已有数据未被修改。"].waitForExistence(timeout: 5))
        for id in ["evidence-total-count", "evidence-gps-count"] {
            let count = app.descendants(matching: .any).matching(identifier: id).firstMatch
            XCTAssertTrue(count.label.contains("—"), "Unreadable counts must remain unknown, not look like zero records")
        }
        app.buttons["重试"].tap()
        XCTAssertTrue(app.staticTexts["定位证据读取失败，已有数据未被修改。"].exists)
        screenshot(app, "Evidence read failure with retry")
    }

    func testReprocessingConfirmationCancelAndPublishAcrossFourLanguages() {
        for (language, settingsLabel, title, cancelLabel, beginLabel, status, rowText) in [
            ("zh-Hans", "设置", "重新计算处理决定？", "取消", "开始重算",
             "处理决定已更新；原始观测与实测轨迹未修改。", "重算已完成；仅更新算法决定，不改变实测轨迹"),
            ("zh-Hant", "設定", "重新計算處理決定？", "取消", "開始重算",
             "處理決定已更新；原始觀測與實測軌跡未修改。", "重算已完成；僅更新演算法決定，不改變實測軌跡"),
            ("en", "Settings", "Recalculate processing decisions?", "Cancel", "Recalculate",
             "Processing decisions updated. Raw observations and measured tracks are unchanged.",
             "Recalculated decision only; the measured track is unchanged"),
            ("fr", "Réglages", "Recalculer les décisions de traitement ?", "Annuler", "Recalculer",
             "Décisions de traitement mises à jour. Les observations brutes et les tracés mesurés sont inchangés.",
             "Décision recalculée uniquement ; le tracé mesuré est inchangé")
        ] {
            let app = app(language: language, fixture: true)
            app.launchEnvironment["FP_EVIDENCE_REPROCESS_FIXTURE"] = "1"
            settings(app, label: settingsLabel); openEvidence(app)
            let action = app.buttons["evidence-reprocess"]
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertTrue(action.isEnabled)
            action.tap()
            XCTAssertTrue(app.alerts[title].waitForExistence(timeout: 5))
            screenshot(app, "Recalculation scope confirmation \(language)")
            app.alerts.buttons[cancelLabel].tap()
            XCTAssertFalse(app.staticTexts[rowText].exists)
            action.tap(); app.alerts.buttons[beginLabel].tap()
            XCTAssertTrue(app.staticTexts[status].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts[rowText].exists)
            screenshot(app, "Published derived decisions \(language)")
            app.terminate()
        }
    }

    func testReprocessingUnavailableForActiveDay() {
        let app = app(fixture: true)
        settings(app); openEvidence(app)
        XCTAssertFalse(app.buttons["evidence-reprocess"].isEnabled)
        XCTAssertTrue(app.staticTexts["仅支持已结束的日期。今天仍在采集，暂不重算。"].exists)
        screenshot(app, "Active day recalculation unavailable")
    }
}
