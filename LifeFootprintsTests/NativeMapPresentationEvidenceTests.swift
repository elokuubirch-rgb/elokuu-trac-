import XCTest
@testable import LifeFootprints

final class NativeMapPresentationEvidenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private let now = Date(timeIntervalSince1970: 1_792_050_000)

    override func setUp() {
        suite = "Trace.NativeMapEvidence.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testWarmStartRestoresBothFramesAndNewConfirmationCanReplaceThem() {
        for system in [CoordinateReferenceSystem.gcj02, .wgs84] {
            NativeMapPresentationEvidence.record(system, defaults: defaults, now: now, context: "provider-a")
            XCTAssertEqual(NativeMapPresentationEvidence.restoredSystem(defaults: defaults,
                now: now.addingTimeInterval(3600), context: "provider-a"), system)
        }
    }

    func testExpiredFutureAndChangedContextEvidenceCannotChooseTheFrame() {
        NativeMapPresentationEvidence.record(.gcj02, defaults: defaults, now: now, context: "provider-a")
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults, now: now,
            context: "provider-b"))
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults,
            now: now.addingTimeInterval(NativeMapPresentationEvidence.maximumAge + 1), context: "provider-a"))
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults,
            now: now.addingTimeInterval(-2), context: "provider-a"))
    }

    func testMalformedEvidenceCannotFallBackToAnOlderDiagnostic() {
        defaults.set("gcj02", forKey: "nativeMapConfirmedCoordinateSystem")
        defaults.set(now.timeIntervalSince1970, forKey: "nativeMapCoordinateCalibrationAt")
        defaults.set(["schema": 900], forKey: NativeMapPresentationEvidence.key)
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults, now: now))
    }

    func testRecent20ConfirmationIsUsedOnlyForItsOriginalAge() {
        defaults.set("gcj02", forKey: "nativeMapConfirmedCoordinateSystem")
        defaults.set(now.timeIntervalSince1970 - 3600, forKey: "nativeMapCoordinateCalibrationAt")
        XCTAssertEqual(NativeMapPresentationEvidence.restoredSystem(defaults: defaults, now: now), .gcj02)
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults,
            now: now.addingTimeInterval(24 * 3600)))
    }

    func testUnknownAndInvalidEvidenceAreNotAConfirmedNativeFrame() {
        NativeMapPresentationEvidence.record(.unknown, defaults: defaults, now: now)
        XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults, now: now))
        for raw in ["unknown", "bd09", ""] {
            defaults.set(raw, forKey: "nativeMapConfirmedCoordinateSystem")
            defaults.set(now.timeIntervalSince1970, forKey: "nativeMapCoordinateCalibrationAt")
            XCTAssertNil(NativeMapPresentationEvidence.restoredSystem(defaults: defaults, now: now))
        }
    }
}
