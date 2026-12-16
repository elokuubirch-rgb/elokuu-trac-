import XCTest
import CoreLocation
@testable import LifeFootprints

@MainActor
private final class SleepManagerProbe: LocationManaging {
    weak var delegate: CLLocationManagerDelegate?
    var authorizationStatus: CLAuthorizationStatus = .authorizedAlways
    var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
    var locationServicesAvailable = true
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var activityType: CLActivityType = .other
    var pausesLocationUpdatesAutomatically = true
    var allowsBackgroundLocationUpdates = false
    var showsBackgroundLocationIndicator = false
    var starts = 0
    var stops = 0
    func startUpdatingLocation() { starts += 1 }
    func stopUpdatingLocation() { stops += 1 }
    func startMonitoringVisits() {}
    func stopMonitoringVisits() {}
    func startMonitoringSignificantLocationChanges() {}
    func stopMonitoringSignificantLocationChanges() {}
    func requestWhenInUseAuthorization() {}
    func requestAlwaysAuthorization() {}
}

@MainActor
private final class FakeStopGeofence: StopGeofenceMonitoring {
    var onExit: (@MainActor () -> Void)?
    var starts = 0
    var arms: [(latitude: Double, longitude: Double, radius: Double)] = []
    var disarms = 0
    func start() { starts += 1 }
    func arm(latitude: Double, longitude: Double, radius: Double) async -> Bool {
        arms.append((latitude, longitude, radius))
        return true
    }
    func disarm() async { disarms += 1 }
    func fireExit() { onExit?() }
}

@MainActor
final class StationarySleepWiringTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var adapter: CLLocationManager!

    override func setUp() async throws {
        suite = "Trace.StationarySleepWiring.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "bgFootprints")
        adapter = CLLocationManager()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        adapter = nil
    }

    private func storeSleepingPolicy(wokeAt: TimeInterval? = nil) {
        var policy = StationarySleepPolicy()
        policy.sleep()
        if let wokeAt {
            _ = policy.wake(source: .visit, now: wokeAt)
            policy.sleep()
        }
        defaults.set(try? JSONEncoder().encode(policy), forKey: "recordingSleepPolicyV1")
    }

    private func service(_ manager: SleepManagerProbe, _ geofence: FakeStopGeofence,
                         appIsActive: Bool = false, now: TimeInterval = 10_000) -> LocationService {
        LocationService(manager: manager, defaults: defaults, writer: TrackPointBatchWriter(),
                        appIsActive: appIsActive, geofence: geofence, wallClock: { now })
    }

    func testGeofenceMonitorStartsAtLaunch() {
        let geofence = FakeStopGeofence()
        _ = service(SleepManagerProbe(), geofence)
        XCTAssertEqual(geofence.starts, 1)
        XCTAssertNotNil(geofence.onExit)
    }

    func testGeofenceExitWakesSleepingRecorderAndStartsContinuousUpdates() async {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let geofence = FakeStopGeofence()
        let runtime = service(manager, geofence)
        XCTAssertEqual(runtime.backgroundRuntimeState, .backgroundLowPower)
        XCTAssertEqual(manager.starts, 0)
        geofence.fireExit()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertLessThanOrEqual(manager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.geofenceExit), 1)
        await Task.yield()
        XCTAssertEqual(geofence.disarms, 0)
        runtime.disableBackgroundLocation()
    }

    func testDuplicateGeofenceExitIsHandledOnce() {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let geofence = FakeStopGeofence()
        let runtime = service(manager, geofence)
        geofence.fireExit()
        geofence.fireExit()
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.geofenceExit), 1)
        XCTAssertEqual(manager.starts, 1)
        runtime.disableBackgroundLocation()
    }

    func testRelaunchInBackgroundWakesBeforeAnythingElse() {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence())
        runtime.restoreBackgroundMonitoring(appIsActive: false)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.relaunch), 1)
        runtime.disableBackgroundLocation()
    }

    func testRelaunchOnSameStopWithinBackoffStaysAsleep() {
        storeSleepingPolicy(wokeAt: 9_900)
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence(), now: 10_000)
        runtime.restoreBackgroundMonitoring(appIsActive: false)
        XCTAssertEqual(manager.starts, 0)
        XCTAssertEqual(runtime.sleepWakeDiagnostics.ignoredWakeCount, 1)
        XCTAssertEqual(runtime.backgroundRuntimeState, .backgroundLowPower)
        runtime.disableBackgroundLocation()
    }

    func testForegroundWakesSleepingRecorder() {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence(), appIsActive: false)
        runtime.setAppActive(true)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.foreground), 1)
        runtime.disableBackgroundLocation()
    }

    func testVisitDepartureWakesSleepingRecorder() {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence())
        let visit = CLVisit.departedVisitForTesting()
        runtime.locationManager(adapter, didVisit: visit)
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.visit), 1)
        XCTAssertEqual(manager.starts, 1)
        runtime.disableBackgroundLocation()
    }

    func testSignificantChangeWakesSleepingRecorder() {
        storeSleepingPolicy()
        let manager = SleepManagerProbe()
        let wakeup = CLLocationManager()
        let runtime = LocationService(manager: manager, wakeupManager: wakeup, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false, geofence: FakeStopGeofence(),
            wallClock: { 10_000 })
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 50, verticalAccuracy: 50, timestamp: Date())
        runtime.locationManager(wakeup, didUpdateLocations: [fix])
        XCTAssertEqual(runtime.sleepWakeDiagnostics.wakeCount(.significantChange), 1)
        XCTAssertEqual(manager.starts, 1)
        runtime.disableBackgroundLocation()
    }

    func testRecordingIntentResumesWhenAlwaysAuthorizationReturns() {
        defaults.set(false, forKey: "bgFootprints")
        defaults.set(true, forKey: "recordingIntentV1")
        let manager = SleepManagerProbe()
        manager.authorizationStatus = .authorizedWhenInUse
        let runtime = service(manager, FakeStopGeofence())
        runtime.start()
        XCTAssertFalse(runtime.isBackgroundLocationEnabled)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        manager.authorizationStatus = .authorizedAlways
        runtime.locationManagerDidChangeAuthorization(adapter)
        XCTAssertTrue(runtime.isBackgroundLocationEnabled)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        runtime.disableBackgroundLocation()
    }

    func testDowngradeKeepsIntentAndUpgradeResumesWithoutToggle() {
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence())
        runtime.start()
        manager.authorizationStatus = .authorizedWhenInUse
        runtime.locationManagerDidChangeAuthorization(adapter)
        XCTAssertFalse(runtime.isBackgroundLocationEnabled)
        XCTAssertTrue(defaults.bool(forKey: "recordingIntentV1"))
        manager.authorizationStatus = .authorizedAlways
        runtime.locationManagerDidChangeAuthorization(adapter)
        XCTAssertTrue(runtime.isBackgroundLocationEnabled)
        runtime.disableBackgroundLocation()
    }

    func testUserDisabledRecordingStaysOffWhenAlwaysReturns() {
        let manager = SleepManagerProbe()
        let runtime = service(manager, FakeStopGeofence())
        runtime.start()
        runtime.disableBackgroundLocation()
        XCTAssertFalse(defaults.bool(forKey: "recordingIntentV1"))
        manager.authorizationStatus = .authorizedWhenInUse
        runtime.locationManagerDidChangeAuthorization(adapter)
        manager.authorizationStatus = .authorizedAlways
        runtime.locationManagerDidChangeAuthorization(adapter)
        XCTAssertFalse(runtime.isBackgroundLocationEnabled)
        XCTAssertFalse(defaults.bool(forKey: "bgFootprints"))
    }
}

private extension CLVisit {
    static func departedVisitForTesting() -> CLVisit {
        let visit = DepartedVisit()
        return visit
    }

    private final class DepartedVisit: CLVisit {
        override var coordinate: CLLocationCoordinate2D { .init(latitude: 31, longitude: 121) }
        override var horizontalAccuracy: CLLocationAccuracy { 50 }
        override var arrivalDate: Date { Date(timeIntervalSinceNow: -3600) }
        override var departureDate: Date { Date() }
    }
}
