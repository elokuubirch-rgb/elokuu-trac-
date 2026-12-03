import XCTest
import CoreLocation
@testable import LifeFootprints

@MainActor
private final class StartupLocationManagerProbe: LocationManaging {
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

private final class WakeupLocationManagerProbe: CLLocationManager {
    override func startMonitoringVisits() {}
    override func stopMonitoringVisits() {}
    override func startMonitoringSignificantLocationChanges() {}
    override func stopMonitoringSignificantLocationChanges() {}
}

@MainActor
final class StartupLocationTests: XCTestCase {
    func testContinuousRecordingKeepsSystemDistanceFilterDisabledAcrossLifecycle() {
        let manager = StartupLocationManagerProbe()
        let settings = defaults()
        settings.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: settings,
            writer: TrackPointBatchWriter(), appIsActive: true)
        service.start()
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        service.setAppActive(false)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        service.setAppActive(true)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator,
            "Keep the indicator unchanged for this single-variable field trial")
        service.setAppActive(false)
        let base = Date().addingTimeInterval(-10)
        let fixes = (0..<6).map { index in
            CLLocation(coordinate: .init(latitude: 31 + Double(index) * 0.0001, longitude: 121),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                course: 0, speed: 10, timestamp: base.addingTimeInterval(Double(index)))
        }
        service.locationManager(CLLocationManager(), didUpdateLocations: fixes)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone,
            "Motion-derived sampling must not reintroduce the system distance filter")
        let history = settings.array(forKey: "recordingRuntimeDiagnosticsV1") as? [[String: Any]] ?? []
        XCTAssertFalse(history.isEmpty)
        XCTAssertTrue(history.allSatisfy { ($0["distanceFilterMeters"] as? Double) == kCLDistanceFilterNone })
        service.disableBackgroundLocation()
    }

    private func defaults() -> UserDefaults {
        let suite = "Trace.StartupTests.\(UUID().uuidString)"
        let value = UserDefaults(suiteName: suite)!
        addTeardownBlock { value.removePersistentDomain(forName: suite) }
        return value
    }

    func testRecentCachedStandardFixIsRetainedOnlyForMapFrameCalibration() {
        let manager = StartupLocationManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true)
        service.start()
        let fix = CLLocation(coordinate: .init(latitude: 31.2304, longitude: 121.4737),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            timestamp: Date().addingTimeInterval(-25))
        service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        XCTAssertEqual(service.mapCalibrationLocations.count, 1)
        XCTAssertFalse(service.hasFreshCurrentLocation,
                       "Calibration eligibility must not loosen current-position freshness")
        service.setAppActive(false)
    }

    func testWhenInUseCurrentPositionWorksWithBackgroundRecordingOff() {
        let manager = StartupLocationManagerProbe()
        manager.authorizationStatus = .authorizedWhenInUse
        let service = LocationService(manager: manager, defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true)
        service.requestCurrentLocation()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        XCTAssertTrue(service.hasFreshCurrentLocation)
        XCTAssertEqual(service.currentLocationRequestState, .ready)
        XCTAssertEqual(service.pendingTrackPointCount, 0)
        XCTAssertEqual(manager.distanceFilter, 8)
        service.setAppActive(false)
    }

    func testCurrentPositionTimeoutEndsWaitingAndRestoresSampling() async throws {
        let manager = StartupLocationManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true, currentLocationTimeout: 0.02)
        service.requestCurrentLocation()
        XCTAssertEqual(service.currentLocationRequestState, .waiting)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while service.currentLocationRequestState == .waiting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.currentLocationRequestState, .unavailable)
        XCTAssertEqual(manager.distanceFilter, 8)
        service.setAppActive(false)
    }

    func testDeniedCurrentPositionShowsPermissionStateWithoutStartingStream() {
        let manager = StartupLocationManagerProbe()
        manager.authorizationStatus = .denied
        let service = LocationService(manager: manager, defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true)
        service.requestCurrentLocation()
        XCTAssertEqual(service.currentLocationRequestState, .permissionRequired)
        XCTAssertEqual(manager.starts, 0)
    }

    func testRepeatedCurrentPositionRequestsDoNotRepeatedlyRestartStalledStream() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true, standardUptime: { uptime })
        service.start()
        XCTAssertEqual(manager.starts, 1)
        uptime = 40
        service.requestCurrentLocation()
        XCTAssertEqual(manager.starts, 2)
        uptime = 41
        service.requestCurrentLocation()
        XCTAssertEqual(manager.starts, 2, "The new stream needs time to acquire a fix")
        service.cancelCurrentLocationRequest()
        service.setAppActive(false)
    }

    func testFreshStandardReceiptPreventsRecoveryButStaleReceiptDoesNot() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let preferences = defaults()
        preferences.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: preferences,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime })
        service.start()
        uptime = 80
        let fresh = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [fresh])
        uptime = 100
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 1, "A healthy stream must keep running without a restart")
        service.setAppActive(false)
        uptime = 180
        let stale = CLLocation(coordinate: fresh.coordinate, altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date().addingTimeInterval(-180))
        service.locationManager(CLLocationManager(), didUpdateLocations: [stale])
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 2, "An old cached callback must not hide a silent stream")
        service.disableBackgroundLocation()
    }

    func testManualRecenterUsesFreshCacheEvenWhenDisplayWasStationaryLocked() {
        let service = LocationService(manager: StartupLocationManagerProbe(), defaults: defaults(),
            writer: TrackPointBatchWriter(), appIsActive: true)
        let end = Date()
        for seconds in stride(from: -60.0, through: 0, by: 5) {
            let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
                horizontalAccuracy: 5, verticalAccuracy: 5,
                timestamp: end.addingTimeInterval(seconds))
            service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        }
        XCTAssertFalse(service.hasFreshCurrentLocation, "Display holds its stationary center's timestamp")
        service.requestCurrentLocation()
        XCTAssertTrue(service.hasFreshCurrentLocation, "The latest validated fix already exists; no new callback is needed")
        XCTAssertEqual(service.currentLocationRequestState, .ready)
        XCTAssertEqual(service.pendingTrackPointCount, 0)
        service.setAppActive(false)
    }

    func testStaleAndInaccurateBackgroundFixesAreNotSeededAsCurrentPosition() {
        for (age, accuracy) in [(200.0, 5.0), (0.0, 500.0), (-30.0, 5.0)] {
            let service = LocationService(manager: StartupLocationManagerProbe(), defaults: defaults(),
                writer: TrackPointBatchWriter(), appIsActive: false)
            let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
                horizontalAccuracy: accuracy, verticalAccuracy: 5,
                timestamp: Date().addingTimeInterval(-age))
            service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
            service.setAppActive(true)
            XCTAssertNil(service.location)
            service.setAppActive(false)
        }
    }

    func testDenseWalkingEstablishesMovementWithoutLargeIndividualSteps() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for interval in [1, 5] {
            var detector = MotionStateDetector()
            var finalState: MotionState = .unknown
            for seconds in stride(from: 0, through: 60, by: interval) {
                let fix = RawLocationSample(latitude: 31 + Double(seconds) * 1.2 / 111_000,
                    longitude: 121, timestamp: base.addingTimeInterval(Double(seconds)),
                    speed: 1.2, horizontalAccuracy: 5, source: .standard)
                finalState = detector.observe(fix, configuration: .init()).state
            }
            XCTAssertEqual(finalState, .moving)
        }
    }

    func testLongCallbackGapStartsUnknownInsteadOfInferringTravelBetweenEndpoints() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var detector = MotionStateDetector()
        _ = detector.observe(.init(latitude: 31, longitude: 121, timestamp: base,
            horizontalAccuracy: 5, source: .standard), configuration: .init())
        let observation = detector.observe(.init(latitude: 31.01, longitude: 121,
            timestamp: base.addingTimeInterval(3600), horizontalAccuracy: 5, source: .standard),
            configuration: .init())
        XCTAssertEqual(observation.state, .unknown)
    }

    func testDisplayOnlyReacquisitionCannotConsumePendingRecordedTail() {
        var pipeline = CoreLocationPipeline()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let fix = RawLocationSample(latitude: 31, longitude: 121, timestamp: base,
            horizontalAccuracy: 5, source: .standard)
        _ = pipeline.process(fix, now: base, wantsDisplay: false, wantsTrack: true, receivedAtUptime: 0)
        XCTAssertEqual(pipeline.pendingTrackPointCount, 1)
        pipeline.resetDisplayState()
        let display = pipeline.process(fix, now: base, wantsDisplay: true, wantsTrack: false,
            receivedAtUptime: 100)
        XCTAssertNotNil(display.displayLocation)
        XCTAssertTrue(display.finalizedTrackPoints.isEmpty)
        XCTAssertEqual(pipeline.pendingTrackPointCount, 1)
        XCTAssertEqual(pipeline.flushTrack().count, 1)
    }

    func testWakeupRestoresSilentlyStalledStandardStreamWithoutErrorCallback() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let wakeup = WakeupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, wakeupManager: wakeup, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime })
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(manager.starts, 1)
        uptime = 120
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(wakeup, didUpdateLocations: [fix])
        XCTAssertEqual(manager.starts, 2,
            "A wakeup must restore the stale continuous stream, rather than trust an active bookkeeping flag")
        uptime = 121
        service.locationManager(wakeup, didUpdateLocations: [fix])
        XCTAssertEqual(manager.starts, 2, "Duplicate wakeups must not immediately restart the new stream")
    }

    func testForegroundRestoresSilentlyStalledRecordingStreamWithoutErrorCallback() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime })
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        uptime = 120
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 2,
            "Returning to foreground must recover silence even when no failure delegate was delivered")
        uptime = 121
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 2)
    }

    func testWakeupDoesNotCancelStandardStreamFailureRecovery() {
        let manager = StartupLocationManagerProbe()
        let wakeup = WakeupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, wakeupManager: wakeup, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false)
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        service.locationManager(CLLocationManager(), didFailWithError:
            NSError(domain: kCLErrorDomain, code: CLError.locationUnknown.rawValue))
        XCTAssertNotNil(service.nextLocationRetryUptime)
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(wakeup, didUpdateLocations: [fix])
        XCTAssertNotNil(service.nextLocationRetryUptime,
            "An isolated wakeup receipt does not prove the continuous stream recovered")
    }

    func testSilentForegroundRecoveryKeepsContinuousStreamAndPendingTail() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime })
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        XCTAssertEqual(service.pendingTrackPointCount, 1)
        uptime = 120
        service.setAppActive(true)
        XCTAssertEqual(manager.stops, 0,
            "Silence with a positive distance filter can be normal; preserve the active receiver")
        XCTAssertEqual(service.pendingTrackPointCount, 1,
            "Reacquiring must not reset an already accepted track window or establish a restart boundary")
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
    }

    func testExecutingSilenceTimerDoesNotStopContinuousReceiver() async throws {
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false,
            continuityConfiguration: .init(movingTimeout: 0.02, idleTimeout: 0.02,
                stationaryTimeout: 0.02, restartCooldown: 0.01))
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while manager.starts < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(manager.starts, 2)
        XCTAssertEqual(manager.stops, 0,
            "An executing silence check may improve sampling but must not tear down a potentially healthy receiver")
    }

    func testAuxiliaryFailureDoesNotRestartHealthyStandardReceiver() async throws {
        let manager = StartupLocationManagerProbe()
        let wakeup = WakeupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, wakeupManager: wakeup, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false,
            recoveryConfiguration: .init(initialDelay: 0.02))
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        service.locationManager(wakeup, didFailWithError: CLError(.locationUnknown))
        XCTAssertNil(service.nextLocationRetryUptime,
            "An auxiliary event service failure must not schedule a standard-service restart")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.stops, 0)
    }

    func testAuxiliaryPauseDoesNotMarkStandardReceiverPaused() {
        let manager = StartupLocationManagerProbe()
        let wakeup = WakeupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, wakeupManager: wakeup, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false)
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        service.locationManagerDidPauseLocationUpdates(wakeup)
        XCTAssertFalse(service.systemLocationPaused)
        XCTAssertNil(service.nextLocationRetryUptime)
    }

    func testFreshAdvancingFixEndsAcquisitionButDuplicateCannot() {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime })
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        let old = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date().addingTimeInterval(-2))
        service.locationManager(CLLocationManager(), didUpdateLocations: [old])
        uptime = 120
        service.setAppActive(true)
        service.locationManager(CLLocationManager(), didUpdateLocations: [old])
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone,
            "Re-delivering a cached measurement is not evidence of a recovered receiver")
        let fresh = CLLocation(coordinate: old.coordinate, altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date().addingTimeInterval(-0.5))
        let inaccurate = CLLocation(coordinate: old.coordinate, altitude: 0,
            horizontalAccuracy: 500, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [fresh, inaccurate])
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters,
            "A later inaccurate sample must not hide a valid new fix in the same batch")
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertEqual(manager.stops, 0)
    }

    func testAcquisitionExpiresWithoutRestartAndDisableCancelsIt() async throws {
        var uptime = 0.0
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime },
            continuityConfiguration: .init(acquisitionDuration: 0.03))
        service.restoreBackgroundMonitoring()
        uptime = 120
        service.setAppActive(true)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while manager.desiredAccuracy == kCLLocationAccuracyBest, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(manager.stops, 0)
        uptime = 121
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 2, "A completed acquisition has a cooldown")
        uptime = 240
        service.setAppActive(true)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        service.disableBackgroundLocation()
        let stopped = manager.starts
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(manager.starts, stopped)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
    }

    func testAuxiliaryResumeCannotClearStandardPause() {
        let manager = StartupLocationManagerProbe()
        let wakeup = WakeupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, wakeupManager: wakeup, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false)
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        service.locationManagerDidPauseLocationUpdates(CLLocationManager())
        XCTAssertTrue(service.systemLocationPaused)
        service.locationManagerDidResumeLocationUpdates(wakeup)
        XCTAssertTrue(service.systemLocationPaused)
        XCTAssertNotNil(service.nextLocationRetryUptime)
    }

    func testCachedStandardMeasurementCannotCancelMainFailureRecovery() {
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false)
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        let cached = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [cached])
        service.locationManager(CLLocationManager(), didFailWithError: CLError(.locationUnknown))
        let retry = service.nextLocationRetryUptime
        XCTAssertNotNil(retry)
        service.locationManager(CLLocationManager(), didUpdateLocations: [cached])
        XCTAssertEqual(service.nextLocationRetryUptime, retry)
    }

    func testExecutingSilenceCheckRestoresStreamAndStopsWhenRecordingIsDisabled() async throws {
        let manager = StartupLocationManagerProbe()
        let prefs = defaults()
        prefs.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: manager, defaults: prefs,
            writer: TrackPointBatchWriter(), appIsActive: false,
            continuityConfiguration: .init(movingTimeout: 0.02, idleTimeout: 0.02,
                stationaryTimeout: 0.02, restartCooldown: 0.01))
        service.restoreBackgroundMonitoring()
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while manager.starts < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(manager.starts, 2)
        service.disableBackgroundLocation()
        let stopped = manager.starts
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(manager.starts, stopped, "Disabled recording must not be revived by a queued check")
    }

    func testFreshLaunchFixReceivedBeforeForegroundIsNotLostForMap() throws {
        let suite = "Trace.StartupDiagnosis.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "bgFootprints")
        let service = LocationService(manager: StartupLocationManagerProbe(), defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false)
        defer { service.disableBackgroundLocation() }
        service.restoreBackgroundMonitoring()
        let fix = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
        service.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        XCTAssertNil(service.location, "A background callback must not update map state yet")
        service.setAppActive(true)
        XCTAssertNotNil(service.location,
            "A valid fresh launch fix must be available when the map enters foreground, without waiting for another movement callback")
    }

    func testFreshFixAfterLongAbsenceDoesNotKeepExpiredStationaryCenter() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var pipeline = CoreLocationPipeline()
        for seconds in stride(from: 0.0, through: 60.0, by: 5) {
            let p = RawLocationSample(latitude: 31, longitude: 121,
                timestamp: base.addingTimeInterval(seconds), speed: 0, horizontalAccuracy: 5, source: .standard)
            _ = pipeline.process(p, now: p.timestamp, wantsDisplay: true, wantsTrack: false)
        }
        let newFix = RawLocationSample(latitude: 31 + 1000.0 / 111_000, longitude: 121,
            timestamp: base.addingTimeInterval(3600), speed: 0, horizontalAccuracy: 5, source: .standard)
        let result = pipeline.process(newFix, now: newFix.timestamp, wantsDisplay: true, wantsTrack: false)
        let displayed = try XCTUnwrap(result.displayLocation)
        XCTAssertLessThanOrEqual(newFix.timestamp.timeIntervalSince(displayed.timestamp), 120)
        XCTAssertLessThan(GeoMath.distanceMeters(from: (displayed.latitude, displayed.longitude),
            to: (newFix.latitude, newFix.longitude)), 25)
    }
    func testNormalSamplingKeepsWalkingUpdatesAcrossAllStates() {
        for state in [BackgroundTrackingState.lowPower, .stationary, .confirmingMovement, .moving] {
            let directive = BackgroundTrackingPolicy.adaptiveDirective(for: state, speed: 1.2)
            XCTAssertTrue(directive.wantsStandardUpdates)
            XCTAssertLessThanOrEqual(directive.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
            XCTAssertLessThanOrEqual(directive.distanceFilter, 25,
                "Normal recording must not wait 75–100m for evidence of a walking departure")
        }
    }

    func testWakeupEventDoesNotSplitKnownMovementActivity() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func point(_ id: String, _ time: Double, _ session: String, _ segment: String) -> TrajectorySample {
            .init(id: id, source: .coreLocation, sessionID: session, segmentID: segment,
                latitude: 31 + time * 1.2 / 111_000, longitude: 121,
                timestamp: base.addingTimeInterval(time), horizontalAccuracy: 5, speed: 1.2)
        }
        let values = [point("a", 0, "trip", "a"), point("b", 10, "trip", "a"),
            point("event", 5, "event:isolated", "event:isolated"),
            point("c", 60, "trip", "b"), point("d", 70, "trip", "b")]
        let trajectories = TrajectoryBuilder.build(samples: values)
        let plan = RecordedActivityPlanner.plan(trajectories: trajectories)
        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertEqual(plan.roadBridges.count, 1)
        XCTAssertFalse(plan.roadBridges.contains { $0.from.id == "event" || $0.to.id == "event" })
        XCTAssertEqual(trajectories.flatMap(\.segments).flatMap(\.points).count, 5,
            "Event evidence must remain in the recorded data")
    }

}
