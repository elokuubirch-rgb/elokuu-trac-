import XCTest
import CoreLocation
import UIKit
import SwiftData
@testable import LifeFootprints

final class LocationRecoveryPolicyTests: XCTestCase {
    func testContinuousFailuresBackOffAndCapAtFiveMinutes() {
        var policy = LocationRecoveryPolicy()
        var uptime = 100.0
        for delay in [30.0, 60, 120, 240, 300, 300] {
            XCTAssertEqual(policy.failed(at: uptime), uptime + delay)
            XCTAssertFalse(policy.takeRetryIfDue(at: uptime + delay - 0.1))
            uptime += delay
            XCTAssertTrue(policy.takeRetryIfDue(at: uptime))
            XCTAssertFalse(policy.takeRetryIfDue(at: uptime))
        }
    }

    func testRepeatedErrorsCannotPostponeOrDuplicateOneScheduledAttempt() {
        var policy = LocationRecoveryPolicy()
        XCTAssertEqual(policy.failed(at: 100), 130)
        XCTAssertEqual(policy.failed(at: 110), 130)
        XCTAssertEqual(policy.failed(at: 129), 130)
        XCTAssertEqual(policy.failureCount, 1)
        XCTAssertTrue(policy.takeRetryIfDue(at: 130))
        XCTAssertFalse(policy.takeRetryIfDue(at: 130))
    }

    func testSuccessCancelsRetryAndResetsBackoff() {
        var policy = LocationRecoveryPolicy()
        _ = policy.failed(at: 0)
        XCTAssertTrue(policy.takeRetryIfDue(at: 30))
        XCTAssertEqual(policy.failed(at: 30), 90)
        policy.succeeded(at: 40)
        XCTAssertNil(policy.nextRetryUptime)
        XCTAssertFalse(policy.takeRetryIfDue(at: 90))
        XCTAssertEqual(policy.failed(at: 100), 130)
    }

    func testForegroundRecoveryHonorsRecentSuccessAndThrottle() {
        var policy = LocationRecoveryPolicy()
        policy.succeeded(at: 100)
        _ = policy.failed(at: 101)
        XCTAssertFalse(policy.takeForegroundRetry(at: 110))
        XCTAssertTrue(policy.takeForegroundRetry(at: 131))
        _ = policy.failed(at: 132)
        XCTAssertFalse(policy.takeForegroundRetry(at: 135))
        XCTAssertTrue(policy.takeForegroundRetry(at: 141))
        policy.cancel()
        XCTAssertFalse(policy.takeForegroundRetry(at: 200))
        XCTAssertNil(policy.nextRetryUptime)
    }
}

@MainActor
private final class RecordingManagerProbe: LocationManaging {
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
    var visitStarts = 0
    var visitStops = 0
    var authorizationRequests = 0
    func startUpdatingLocation() { starts += 1 }
    func stopUpdatingLocation() { stops += 1 }
    func startMonitoringVisits() { visitStarts += 1 }
    func stopMonitoringVisits() { visitStops += 1 }
    func startMonitoringSignificantLocationChanges() {}
    func stopMonitoringSignificantLocationChanges() {}
    func requestWhenInUseAuthorization() { authorizationRequests += 1 }
    func requestAlwaysAuthorization() { authorizationRequests += 1 }
}

@MainActor
final class LocationRuntimeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var adapter: CLLocationManager!

    override func setUp() async throws {
        suite = "Trace.RecordingReliability.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "bgFootprints")
        adapter = CLLocationManager()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        adapter = nil
    }

    private func runtime(_ manager: RecordingManagerProbe,
                         retryDelay: TimeInterval = 30,
                         writer: TrackPointBatchWriter? = nil) -> LocationService {
        LocationService(manager: manager, defaults: defaults,
                        writer: writer ?? TrackPointBatchWriter(), appIsActive: false,
                        recoveryConfiguration: .init(initialDelay: retryDelay,
                                                     maximumDelay: max(300, retryDelay)))
    }

    private func currentLocation() -> CLLocation {
        CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 3,
                   horizontalAccuracy: 5, verticalAccuracy: 5,
                   timestamp: Date())
    }

    func testAlwaysRecordingShowsBackgroundIndicatorAndContinues() {
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: true)
        service.start()
        XCTAssertFalse(manager.showsBackgroundLocationIndicator,
            "Always-authorized automatic recording hides the indicator until the user turns it on")
        service.setAppActive(false)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.stops, 0)
        XCTAssertGreaterThan(manager.visitStarts, 0)
        service.setAppActive(true)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        service.setIslandIndicator(true)
        XCTAssertTrue(manager.showsBackgroundLocationIndicator)
        service.setIslandIndicator(false)
        XCTAssertEqual(manager.stops, 0)
        service.disableBackgroundLocation()
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
    }

    func testLegacyReceiverKeepsOneRecordingSessionAcrossSceneAndSamplingChanges() {
        var starts = 0
        var ends = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in
            starts += 1
            return { ends += 1 }
        })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: true, activitySession: activity)
        service.start()
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(activity.active)
        XCTAssertEqual(manager.starts, 1)
        for _ in 0..<10 {
            service.setAppActive(false)
            service.restoreBackgroundMonitoring()
            service.setAppActive(true)
        }
        service.requestCurrentLocation()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(ends, 0)
        XCTAssertEqual(manager.stops, 0)
        service.disableBackgroundLocation()
        XCTAssertEqual(ends, 1)
        XCTAssertFalse(activity.active)
        XCTAssertFalse(defaults.bool(forKey: RecordingLocationSession.restorationKey))
    }

    func testBackgroundColdStartRejoinsPreviouslyEstablishedRecordingSession() {
        defaults.set(true, forKey: RecordingLocationSession.restorationKey)
        var starts = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in
            starts += 1
            return {}
        })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false, activitySession: activity)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(activity.active)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.authorizationRequests, 0)
        service.disableBackgroundLocation()
    }

    func testBackgroundLaunchCannotInventANewSessionBeforeForegroundEngagement() {
        var starts = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in
            starts += 1
            return {}
        })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false, activitySession: activity)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(starts, 0)
        XCTAssertTrue(activity.awaitingForeground)
        service.setAppActive(true)
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(activity.active)
        XCTAssertFalse(activity.awaitingForeground)
        service.disableBackgroundLocation()
    }

    func testPermissionLossReleasesSessionWithoutErasingUserRecordingIntent() {
        var ends = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in { ends += 1 } })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: true, activitySession: activity)
        service.start()
        manager.authorizationStatus = .authorizedWhenInUse
        service.locationManagerDidChangeAuthorization(adapter)
        XCTAssertEqual(ends, 1)
        XCTAssertFalse(activity.active)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        manager.authorizationStatus = .authorizedAlways
        service.locationManagerDidChangeAuthorization(adapter)
        XCTAssertTrue(activity.active)
        service.disableBackgroundLocation()
        XCTAssertEqual(ends, 2)
    }

    func testTransientReceiverRecoveryDoesNotEndRecordingActivity() async throws {
        var starts = 0
        var ends = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in
            starts += 1
            return { ends += 1 }
        })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: true,
            recoveryConfiguration: .init(initialDelay: 0.05, maximumDelay: 0.05), activitySession: activity)
        service.start()
        service.setAppActive(false)
        service.locationManager(adapter, didFailWithError: CLError(.network))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(activity.active)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(ends, 0)
        XCTAssertGreaterThan(manager.starts, 1)
        service.disableBackgroundLocation()
    }

    func testDiagnosticHistoryCoversAnEntireOutingBeyond96Transitions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let diagnostics = RecordingDiagnostics(directory: folder, maximumPending: 1024)
        let manager = RecordingManagerProbe()
        var uptime = 1.0
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false, standardUptime: { uptime },
            diagnostics: diagnostics)
        service.start()
        for index in 0..<120 {
            uptime += 31
            service.setAppActive(index.isMultiple(of: 2))
        }
        await diagnostics.flush()
        let history = await diagnostics.events().filter { $0.stage == "runtime" }
        XCTAssertGreaterThanOrEqual(history.count, 120,
            "An hour-long outing must not erase the early lifecycle evidence")
        XCTAssertEqual(history.first?.flags["appIsActive"], false)
        service.disableBackgroundLocation()
        await diagnostics.flush()
    }

    func testDiagnosticBatchConnectsActualCallbackJournalAndModelAcknowledgement() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let diagnostics = RecordingDiagnostics(directory: folder.appendingPathComponent("diagnostics"))
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer, diagnostics: diagnostics) {
            try LocationJournal(url: journal.url)
        }
        let service = LocationService(manager: RecordingManagerProbe(), defaults: defaults,
            writer: writer, appIsActive: false, recording: engine, diagnostics: diagnostics)
        service.start()
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        try await engine.recover(); engine.flush(); try await engine.recover()
        let deadline = ContinuousClock.now + .seconds(3)
        var events: [RecordingDiagnosticEvent] = []
        repeat {
            await diagnostics.flush(); events = await diagnostics.events()
            if events.contains(where: { $0.stage == "modelAcknowledged" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let traced = events.filter { $0.batchID != nil }
        let stages = Set(traced.map(\.stage))
        XCTAssertTrue(stages.isSuperset(of: ["callbackEntered", "callbackHandled",
            "recordingQueueEntered", "rawCommitted", "modelAcknowledged"]))
        XCTAssertEqual(Set(traced.compactMap(\.batchID)).count, 1)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch).count, 1)
        XCTAssertTrue(try journal.pendingDrafts().isEmpty)
        service.disableBackgroundLocation(); try await engine.recover()
        await writer.discardPendingAndWait(); await diagnostics.flush()
    }

    func testManualCurrentLocationAfterSilenceDoesNotRestartOrSplitRecording() {
        let manager = RecordingManagerProbe()
        var uptime = 100.0
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: true, standardUptime: { uptime })
        service.start()
        let stops = manager.stops
        uptime = 140
        service.requestCurrentLocation()
        XCTAssertEqual(manager.stops, stops,
            "A manual acquisition must preserve the running receiver and its route context")
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyBest)
        XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
        service.disableBackgroundLocation()
    }

    func testManualAcquisitionPreservesPersistedSessionAndSegment() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        var uptime = 100.0
        let service = LocationService(manager: RecordingManagerProbe(), defaults: defaults,
            writer: writer, appIsActive: true, recording: engine, standardUptime: { uptime })
        service.start()
        let now = Date()
        let first = CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 3,
            timestamp: now.addingTimeInterval(-20))
        service.locationManager(adapter, didUpdateLocations: [first])
        try await engine.recover(); engine.flush(); try await engine.recover()
        uptime = 140
        service.requestCurrentLocation()
        let second = CLLocation(coordinate: .init(latitude: 31 + 60 / 111000, longitude: 121), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 3, timestamp: now)
        service.locationManager(adapter, didUpdateLocations: [second])
        try await engine.recover(); engine.flush(); try await engine.recover()
        let deadline = ContinuousClock.now + .seconds(3)
        var points: [FootprintSnapshot] = []
        repeat {
            points = try FootprintReadProjection.load(container: container).snapshots
            if points.count == 2, try journal.pendingDrafts().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(Set(points.compactMap(\.sessionID)).count, 1,
            "A position-button acquisition must not create a second recorded session")
        XCTAssertEqual(Set(points.compactMap(\.segmentID)).count, 1)
        service.disableBackgroundLocation(); try await engine.recover()
        await writer.discardPendingAndWait()
    }

    func testQuietBackgroundTransitionKeepsRecordingThroughJournalAndDatabase() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        var starts = 0, ends = 0
        let session = RecordingLocationSession(defaults: defaults, factory: { _ in
            starts += 1; return { ends += 1 }
        })
        let manager = RecordingManagerProbe()
        let service = LocationService(manager: manager, defaults: defaults, writer: writer,
            appIsActive: true, recording: engine, activitySession: session)
        service.start()
        let now = Date()
        func point(_ index: Int) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 31 + Double(index * 60) / 111000, longitude: 121),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0, speed: 3,
                timestamp: now.addingTimeInterval(Double(index * 20 - 20)))
        }
        service.locationManager(adapter, didUpdateLocations: [point(0)])
        try await engine.recover(); engine.flush(); try await engine.recover()
        service.setAppActive(false)
        XCTAssertFalse(manager.showsBackgroundLocationIndicator)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        service.locationManager(adapter, didUpdateLocations: [point(1)])
        try await engine.recover(); engine.flush(); try await engine.recover()
        let deadline = ContinuousClock.now + .seconds(3)
        var points: [FootprintSnapshot] = []
        repeat {
            points = try FootprintReadProjection.load(container: container).snapshots
            if points.count == 2, try journal.pendingDrafts().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(Set(points.compactMap(\.sessionID)).count, 1)
        XCTAssertEqual(Set(points.compactMap(\.segmentID)).count, 1)
        XCTAssertTrue(try journal.pendingDrafts().isEmpty)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 0)
        XCTAssertEqual(manager.stops, 0)
        service.disableBackgroundLocation()
        XCTAssertEqual(ends, 1)
        try await engine.recover(); await writer.discardPendingAndWait()
    }

    func testModernFailureFallsBackToExactlyOneLegacyStandardStream() async throws {
        defaults.set(true, forKey: "recordingModernSessions")
        defaults.set(true, forKey: RecordingLocationSession.restorationKey)
        var sessionStarts = 0
        var sessionEnds = 0
        let activity = RecordingLocationSession(defaults: defaults, factory: { _ in
            sessionStarts += 1
            return { sessionEnds += 1 }
        })
        let manager = RecordingManagerProbe()
        let (stream, continuation) = AsyncThrowingStream<CLLocation, Error>.makeStream()
        let modern = ModernLocationAdapter(streamFactory: { stream }, sessionFactory: { {} })
        let service = LocationService(manager: manager, defaults: defaults,
            writer: TrackPointBatchWriter(), appIsActive: false, modernAdapter: modern,
            activitySession: activity)
        service.restoreBackgroundMonitoring()
        XCTAssertTrue(modern.active); XCTAssertEqual(manager.starts, 0)
        continuation.finish(throwing: NSError(domain: "stream", code: 1))
        let deadline = ContinuousClock.now + .seconds(3)
        while manager.starts == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(manager.starts, 1); XCTAssertFalse(modern.active)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(sessionStarts, 1)
        XCTAssertEqual(sessionEnds, 0)
        XCTAssertTrue(activity.active)
        service.disableBackgroundLocation()
        XCTAssertEqual(sessionEnds, 1)
    }
    func testBackgroundColdStartRestoresContinuousSamplingWithoutOpeningMap() {
        let manager = RecordingManagerProbe()
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.visitStarts, 1)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(service.backgroundRuntimeState, .backgroundHighAccuracy)
        service.restoreBackgroundMonitoring()
        service.setAppActive(false)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(manager.visitStarts, 1)
        XCTAssertEqual(manager.authorizationRequests, 0)
        service.disableBackgroundLocation()
    }

    func testTemporaryPermissionLossRetainsIntentAndRestoresWhenGranted() {
        let manager = RecordingManagerProbe()
        manager.authorizationStatus = .authorizedWhenInUse
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(manager.starts, 0)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        XCTAssertEqual(service.backgroundRuntimeState, .permissionRequired)
        XCTAssertEqual(manager.authorizationRequests, 0)
        manager.authorizationStatus = .authorizedAlways
        service.locationManagerDidChangeAuthorization(adapter)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        manager.authorizationStatus = .denied
        service.locationManagerDidChangeAuthorization(adapter)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        XCTAssertNil(service.nextLocationRetryUptime)
        service.disableBackgroundLocation()
        XCTAssertFalse(defaults.bool(forKey: "bgFootprints"))
    }

    func testDisabledSystemLocationDoesNotStartOrEraseIntent() {
        let manager = RecordingManagerProbe()
        manager.locationServicesAvailable = false
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        XCTAssertEqual(manager.starts, 0)
        XCTAssertEqual(service.backgroundRuntimeState, .permissionRequired)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        service.disableBackgroundLocation()
    }

    func testDeniedErrorStopsWithoutRetryEvenBeforeAuthorizationStatusCatchesUp() async throws {
        let manager = RecordingManagerProbe()
        let service = runtime(manager, retryDelay: 0.05)
        service.restoreBackgroundMonitoring()
        service.locationManager(adapter, didFailWithError: CLError(.denied))
        service.setAppActive(false)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(manager.starts, 1)
        XCTAssertNil(service.nextLocationRetryUptime)
        XCTAssertEqual(service.backgroundRuntimeState, .permissionRequired)
        XCTAssertTrue(defaults.bool(forKey: "bgFootprints"))
        service.disableBackgroundLocation()
    }

    func testTailDeadlinePersistsOnePointWithoutAnyLaterLocationCallback() async throws {
        let manager = RecordingManagerProbe()
        let container = try ModelContainer(for: FootprintPoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter()
        var config = LocationFilterConfiguration()
        config.postFilter.maximumPendingDuration = 0.05
        writer.configure(container: container, configuration: config)
        let service = LocationService(manager: manager, defaults: defaults, writer: writer,
                                      appIsActive: false, configuration: config)
        service.restoreBackgroundMonitoring()
        let raw = currentLocation()
        service.locationManager(adapter, didUpdateLocations: [raw])
        let context = ModelContext(container)
        let timeout = ContinuousClock.now + .seconds(2)
        while try context.fetchCount(FetchDescriptor<FootprintPoint>()) == 0,
              ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        let rows = try context.fetch(FetchDescriptor<FootprintPoint>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.timestamp, raw.timestamp)
        XCTAssertEqual(rows.first?.latitude, raw.coordinate.latitude)
        XCTAssertEqual(service.pendingTrackPointCount, 0)
        service.disableBackgroundLocation()
        await writer.discardPendingAndWait()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FootprintPoint>()), 1)
    }

    func testTransientErrorPreservesPendingTailAndSuccessCancelsRetry() {
        let manager = RecordingManagerProbe()
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        XCTAssertEqual(service.pendingTrackPointCount, 1)
        service.locationManager(adapter, didFailWithError: CLError(.locationUnknown))
        let deadline = service.nextLocationRetryUptime
        XCTAssertNotNil(deadline)
        XCTAssertEqual(service.pendingTrackPointCount, 1)
        XCTAssertEqual(manager.starts, 1)
        service.locationManager(adapter, didFailWithError: CLError(.locationUnknown))
        XCTAssertEqual(service.nextLocationRetryUptime, deadline)
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        XCTAssertNil(service.nextLocationRetryUptime)
        XCTAssertEqual(manager.starts, 1)
        service.disableBackgroundLocation()
    }

    func testScheduledRetryRestartsOnlyOnceAndDisableCancelsNextAttempt() async throws {
        let manager = RecordingManagerProbe()
        let service = runtime(manager, retryDelay: 0.05)
        service.restoreBackgroundMonitoring()
        service.locationManager(adapter, didFailWithError: CLError(.locationUnknown))
        let timeout = ContinuousClock.now + .seconds(2)
        while manager.starts < 2, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(manager.starts, 2)
        XCTAssertEqual(manager.stops, 1)
        XCTAssertNil(service.nextLocationRetryUptime)
        service.locationManager(adapter, didFailWithError: CLError(.locationUnknown))
        service.disableBackgroundLocation()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(manager.starts, 2)
        XCTAssertNil(service.nextLocationRetryUptime)
    }

    func testForegroundAndBackgroundTransitionsKeepOneContinuousService() {
        let manager = RecordingManagerProbe()
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        service.setAppActive(true)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        XCTAssertEqual(manager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        service.setAppActive(false)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        service.disableBackgroundLocation()
    }

    func testBackgroundDiagnosticsCaptureEffectiveSettingsAndStayBounded() throws {
        let manager = RecordingManagerProbe()
        let service = runtime(manager)
        service.restoreBackgroundMonitoring()
        var history = try XCTUnwrap(defaults.array(forKey: "recordingRuntimeDiagnosticsV1") as? [[String: Any]])
        let active = try XCTUnwrap(history.last)
        XCTAssertEqual(active["allowsBackgroundUpdates"] as? Bool, true)
        XCTAssertEqual(active["pausesAutomatically"] as? Bool, false)
        XCTAssertEqual(active["standardActive"] as? Bool, true)
        XCTAssertEqual(active["authorization"] as? Int, Int(CLAuthorizationStatus.authorizedAlways.rawValue))
        for _ in 0..<120 { service.setAppActive(true); service.setAppActive(false) }
        history = try XCTUnwrap(defaults.array(forKey: "recordingRuntimeDiagnosticsV1") as? [[String: Any]])
        XCTAssertLessThanOrEqual(history.count, 96)
        for item in history {
            XCTAssertFalse(item.keys.contains { $0.lowercased().contains("latitude") || $0.lowercased().contains("longitude") })
        }
        service.disableBackgroundLocation()
        let disabled = (defaults.array(forKey: "recordingRuntimeDiagnosticsV1") as? [[String: Any]])?.last
        XCTAssertEqual(disabled?["standardActive"] as? Bool, false)
        XCTAssertEqual(disabled?["allowsBackgroundUpdates"] as? Bool, false)
    }

    func testResetCancelsRecoveryAndRejectsLateLocationCallbacks() async throws {
        let manager = RecordingManagerProbe()
        let service = runtime(manager, retryDelay: 0.05)
        service.restoreBackgroundMonitoring()
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        service.locationManager(adapter, didFailWithError: CLError(.locationUnknown))
        await service.prepareForLocalDataReset()
        service.locationManager(adapter, didUpdateLocations: [currentLocation()])
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(service.pendingTrackPointCount, 0)
        XCTAssertEqual(manager.starts, 1)
        XCTAssertNil(service.nextLocationRetryUptime)
    }

    func testDelegateBatchUsesDurableEngineAndTimerMaterializesWithoutNextCallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("delegate-journal-\(UUID())")
        let url = directory.appendingPathComponent("recording.sqlite")
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = try ModelContainer(for: FootprintPoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        let manager = RecordingManagerProbe()
        var configuration = LocationFilterConfiguration()
        configuration.postFilter.maximumPendingDuration = 0.03
        let service = LocationService(manager: manager, defaults: defaults, writer: writer,
            appIsActive: false, configuration: configuration, recording: engine)
        service.restoreBackgroundMonitoring()
        let now = Date()
        let values = [
            CLLocation(coordinate: .init(latitude: 31, longitude: 121), altitude: 3,
                horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: now.addingTimeInterval(-10)),
            CLLocation(coordinate: .init(latitude: 31, longitude: 121.0001), altitude: 3,
                horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: now)
        ]
        service.locationManager(adapter, didUpdateLocations: values)
        try await engine.recover()
        let journal = try LocationJournal(url: url)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch).count, 2)
        let deadline = ContinuousClock.now + .seconds(3)
        while try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()) < 2 {
            guard ContinuousClock.now < deadline else { XCTFail("Durable tail was not materialized"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 2)
        XCTAssertNil(service.recordingStorageError)
        XCTAssertNil(service.location)
        service.disableBackgroundLocation()
        try await engine.recover()
        await writer.discardPendingAndWait()
    }

}

@MainActor
private final class BackgroundTaskProbe: BackgroundTaskProviding {
    var token = UIBackgroundTaskIdentifier(rawValue: 42)
    var expireDuringBegin = false
    var expiration: (@MainActor @Sendable () -> Void)?
    var ended: [UIBackgroundTaskIdentifier] = []
    func beginBackgroundTask(withName taskName: String?,
                             expirationHandler handler: (@MainActor @Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
        expiration = handler
        if expireDuringBegin { handler?() }
        return token
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) { ended.append(identifier) }
}

@MainActor
final class BackgroundExecutionLeaseTests: XCTestCase {
    func testSuccessfulSaveAndLateExpirationEndValidTaskExactlyOnce() {
        let provider = BackgroundTaskProbe()
        let lease = BackgroundExecutionLease(name: "save", provider: provider)
        lease.end()
        provider.expiration?()
        lease.end()
        XCTAssertEqual(provider.ended, [provider.token])
    }

    func testExpirationBeforeSaveCompletionEndsExactlyOnce() {
        let provider = BackgroundTaskProbe()
        let lease = BackgroundExecutionLease(name: "save", provider: provider)
        provider.expiration?()
        lease.end()
        XCTAssertEqual(provider.ended, [provider.token])
    }

    func testRefusedBackgroundTaskIsNeverEndedAsValidToken() {
        let provider = BackgroundTaskProbe()
        provider.token = .invalid
        let lease = BackgroundExecutionLease(name: "save", provider: provider)
        provider.expiration?()
        lease.end()
        XCTAssertTrue(provider.ended.isEmpty)
    }

    func testSynchronousExpirationBalancesReturnedToken() {
        let provider = BackgroundTaskProbe()
        provider.expireDuringBegin = true
        let lease = BackgroundExecutionLease(name: "save", provider: provider)
        lease.end()
        XCTAssertEqual(provider.ended, [provider.token])
    }
}
