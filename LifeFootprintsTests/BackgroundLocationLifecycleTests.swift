import CoreLocation
import XCTest
@testable import LifeFootprints

@MainActor
final class BackgroundLocationLifecycleTests: XCTestCase {
    private func withService(recordingEnabled: Bool = true,
                             authorization: CLAuthorizationStatus = .authorizedAlways,
                             initiallyActive: Bool = true,
                             _ check: (LocationService, RecordingLocationManager,
                                       RecordingLocationManager) -> Void) throws {
        let suite = "BackgroundLocationLifecycleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(recordingEnabled, forKey: "bgFootprints")
        let standard = RecordingLocationManager(authorization: authorization)
        let wake = RecordingLocationManager(authorization: authorization)
        let service = LocationService(manager: standard, wakeupManager: wake, defaults: defaults,
                                      writer: TrackPointBatchWriter(), appIsActive: initiallyActive)
        check(service, standard, wake)
    }

    func testRealCallbackPublishesLiveTrackImmediatelyWithoutPersistenceBatch() throws {
        try withService { service, standard, _ in
            service.restoreBackgroundMonitoring()
            let now = Date()
            let measurement = CLLocation(coordinate: .init(latitude: 31, longitude: 121),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90,
                speed: 3, timestamp: now)
            service.locationManager(standard, didUpdateLocations: [measurement])
            XCTAssertEqual(service.liveTrackSnapshot.points.count, 1)
            XCTAssertFalse(service.liveTrackSnapshot.points[0].isFinalized)
            XCTAssertEqual(service.liveTrackSnapshot.points[0].measurement.timestamp, now)
            service.setAppActive(false)
            XCTAssertTrue(service.liveTrackSnapshot.points[0].isFinalized)
        }
    }

    func testTransientStandardFailureKeepsRecordingStreamRunning() throws {
        try withService { service, standard, wake in
            service.restoreBackgroundMonitoring()
            service.locationManager(standard, didFailWithError: CLError(.locationUnknown))
            service.locationManager(standard, didFailWithError: CLError(.network))
            XCTAssertEqual(standard.standardStops, 0)
            XCTAssertNil(service.nextLocationRetryUptime)
            XCTAssertEqual(wake.significantChangeStops, 0)
        }
    }
    func testOnlyWhenInUsePermissionDoesNotStartBackgroundRecording() throws {
        try withService(authorization: .authorizedWhenInUse) { service, standard, wake in
            service.restoreBackgroundMonitoring()
            XCTAssertFalse(service.isBackgroundLocationEnabled)
            XCTAssertFalse(standard.backgroundDeliveryAtStart.contains(true))
            XCTAssertFalse(standard.allowsBackgroundLocationUpdates)
            XCTAssertEqual(wake.visitStarts, 0)
        }
    }

    func testDisablingRecordingStopsBothChannelsAndRemovesBackgroundEligibility() throws {
        try withService { service, standard, wake in
            service.restoreBackgroundMonitoring()
            service.disableBackgroundLocation()
            XCTAssertFalse(service.isBackgroundLocationEnabled)
            XCTAssertEqual(standard.standardStops, 1)
            XCTAssertEqual(wake.visitStops, 1)
            XCTAssertEqual(wake.significantChangeStops, 1)
            XCTAssertFalse(standard.allowsBackgroundLocationUpdates)
        }
    }

    func testExistingDiagnosticsSnapshotStillDecodesWithoutNewRuntimeFields() throws {
        let original = LocationDiagnosticsSnapshot(
            schemaVersion: 1, updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastCallbackAt: nil, backgroundEnabled: true, standardUpdatesActive: true,
            systemLocationPaused: false, trackingState: "lowPower", metrics: .init())
        let data = try PropertyListEncoder().encode(original)
        let decoded = try PropertyListDecoder().decode(LocationDiagnosticsSnapshot.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertNil(decoded.allowsBackgroundLocationUpdates)
        XCTAssertNil(decoded.pausesLocationUpdatesAutomatically)
    }
}

private final class RecordingLocationManager: CLLocationManager {
    private let permission: CLAuthorizationStatus
    private var backgroundDelivery = false
    private var automaticPause = false
    private(set) var backgroundDeliveryAtStart: [Bool] = []
    private(set) var standardStops = 0
    private(set) var visitStarts = 0
    private(set) var visitStops = 0
    private(set) var significantChangeStops = 0

    init(authorization: CLAuthorizationStatus) {
        permission = authorization
        super.init()
    }

    override var authorizationStatus: CLAuthorizationStatus { permission }
    override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    override var allowsBackgroundLocationUpdates: Bool {
        get { backgroundDelivery }
        set { backgroundDelivery = newValue }
    }
    override var pausesLocationUpdatesAutomatically: Bool {
        get { automaticPause }
        set { automaticPause = newValue }
    }

    override func startUpdatingLocation() {
        backgroundDeliveryAtStart.append(allowsBackgroundLocationUpdates)
    }
    override func stopUpdatingLocation() { standardStops += 1 }
    override func startMonitoringVisits() { visitStarts += 1 }
    override func stopMonitoringVisits() { visitStops += 1 }
    override func startMonitoringSignificantLocationChanges() { }
    override func stopMonitoringSignificantLocationChanges() { significantChangeStops += 1 }
}
