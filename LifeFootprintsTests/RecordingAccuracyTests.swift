import XCTest
import SwiftData
import CoreLocation
@testable import LifeFootprints

final class TrajectorySummaryTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private func point(_ index: Int, time: Double, segment: String = "a", source: String = "gps") -> FootprintSnapshot {
        .init(lat: 31 + Double(index) * 0.0001, lon: 121, t: date.addingTimeInterval(time),
              source: source, sessionID: "s", segmentID: segment)
    }
    func testDistanceDoesNotCrossGapSessionSegmentOrSource() {
        let values = [point(0, time: 0), point(1, time: 10), point(2, time: 200),
                      point(3, time: 210, segment: "b"), point(4, time: 220, source: "csv")]
        let summary = TrajectorySummary.from(snapshots: values)
        XCTAssertEqual(summary.connectedEdgeCount, 1)
        XCTAssertEqual(summary.distanceMeters, GeoMath.distanceMeters(from: (31, 121), to: (31.0001, 121)), accuracy: 0.01)
    }
    func testPhotosAndManualPlacesDoNotProduceTravelDistance() {
        XCTAssertEqual(TrajectorySummary.from(snapshots: [point(0, time: 0, source: "photo"),
            point(100, time: 10, source: "photo"), point(500, time: 15, source: "manual")]).distanceMeters, 0)
    }
    @MainActor func testSparseCSVPlacesDoNotCreateDistanceInSnapshotOrModelSummary() {
        let values = [FootprintSnapshot(lat: 31, lon: 121, t: date, source: "csv"),
            FootprintSnapshot(lat: 31.001, lon: 121, t: date.addingTimeInterval(70), source: "csv")]
        XCTAssertEqual(TrajectorySummary.from(snapshots: values).distanceMeters, 0)
        let models = values.map { FootprintPoint(draft: FootprintDraft(latitude: $0.lat,
            longitude: $0.lon, timestamp: $0.t, source: "csv")) }
        XCTAssertEqual(FootprintStore.stats(of: models).distanceKM, 0)
    }
    func testDailyDistanceSplitsMidnightWithoutChangingTotal() {
        let midnight = Date(timeIntervalSince1970: 20_000 * 86_400)
        let values = [FootprintSnapshot(lat: 31, lon: 121, t: midnight.addingTimeInterval(-10), source: "gps"),
                      FootprintSnapshot(lat: 31.001, lon: 121, t: midnight.addingTimeInterval(10), source: "gps")]
        let summary = TrajectorySummary.from(snapshots: values)
        XCTAssertEqual(summary.dailyDistanceMeters.count, 2)
        XCTAssertEqual(summary.dailyDistanceMeters[19_999]!, summary.distanceMeters / 2, accuracy: 0.001)
        XCTAssertEqual(summary.dailyDistanceMeters.values.reduce(0, +), summary.distanceMeters, accuracy: 0.001)
    }
    func testDomainAndSnapshotUseSameMeasuredEdges() {
        let samples = (0..<4).map { index in
            TrajectorySample(id: String(index), source: .coreLocation, sessionID: "s", segmentID: "a",
                latitude: 31 + Double(index) * 0.0001, longitude: 121, timestamp: date.addingTimeInterval(Double(index) * 10))
        }
        let domain = TrajectorySummary(trajectories: TrajectoryBuilder.build(samples: samples))
        let snapshots = TrajectorySummary.from(snapshots: (0..<4).map { point($0, time: Double($0) * 10) })
        XCTAssertEqual(domain, snapshots)
    }
    func testDegradedAccuracyKeepsPointsButDoesNotProduceEdges() throws {
        let values = [
            TrajectorySample(id: "a", source: .coreLocation, sessionID: "s", segmentID: "a", latitude: 31, longitude: 121, timestamp: date, horizontalAccuracy: 5),
            TrajectorySample(id: "b", source: .coreLocation, sessionID: "s", segmentID: "a", latitude: 31.0001, longitude: 121, timestamp: date.addingTimeInterval(10), horizontalAccuracy: 80)]
        let routes = TrajectoryBuilder.build(samples: values)
        XCTAssertEqual(routes.flatMap(\.segments).flatMap(\.points).count, 2)
        XCTAssertEqual(TrajectorySummary(trajectories: routes).distanceMeters, 0)
    }
    func testSuppressionNeverBridgesAcrossHiddenPoint() {
        let middle = FootprintSnapshot(lat: 31.0001, lon: 121, t: date.addingTimeInterval(10), source: "gps",
                                       sessionID: "s", segmentID: "a", isSuppressedDuplicate: true)
        XCTAssertEqual(TrajectorySummary.from(snapshots: [point(0, time: 0), middle, point(2, time: 20)]).connectedEdgeCount, 0)
    }
    func testSnapshotDegradedMeasurementDoesNotBridgeOnEitherSide() {
        let values = [point(0, time: 0),
            FootprintSnapshot(lat: 31.0001, lon: 121, t: date.addingTimeInterval(10),
                source: "gps", sessionID: "s", segmentID: "a", connectionEligible: false),
            point(2, time: 20)]
        XCTAssertEqual(TrajectorySummary.from(snapshots: values).connectedEdgeCount, 0)
    }
    func testPhotoInterpolationNeverConnectsDifferentSourcesWithoutExplicitIDs() {
        let index = TrailIndex(points: [TrailPoint(lat: 31, lon: 121, t: 100, source: .coreLocation),
            TrailPoint(lat: 31.001, lon: 121, t: 110, source: .imported)])
        XCTAssertNil(index.interpolate(at: 105))
    }
    func testInterleavedSourcesDoNotInterruptTheirOwnValidPhotoEdges() {
        let index = TrailIndex(points: [TrailPoint(lat: 31, lon: 121, t: 100, source: .coreLocation),
            TrailPoint(lat: 35, lon: 121, t: 110, source: .imported),
            TrailPoint(lat: 31.001, lon: 121, t: 120, source: .coreLocation)])
        XCTAssertNotNil(index.interpolate(at: 105))
    }
    func testGPSPhotoInterpolationUsesSameGapPolicy() {
        let index = TrailIndex(points: [TrailPoint(lat: 31, lon: 121, t: 100, source: .coreLocation),
            TrailPoint(lat: 31.001, lon: 121, t: 160, source: .coreLocation)])
        XCTAssertNil(index.interpolate(at: 130))
    }
}

final class RecordingAccuracyTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private func sample(_ seconds: Double, north: Double = 0, east: Double = 0, speed: Double = -1) -> RawLocationSample {
        .init(latitude: 31 + north / 111_000, longitude: 121 + east / 95_000,
              timestamp: base.addingTimeInterval(seconds), speed: speed, horizontalAccuracy: 5,
              source: .standard, sampleID: UUID())
    }
    private func replay(_ values: [RawLocationSample]) -> [FinalizedTrackPoint] {
        var pipeline = CoreLocationPipeline()
        var result: [FinalizedTrackPoint] = []
        for sample in values {
            result += pipeline.process(sample, now: sample.timestamp, wantsDisplay: false, wantsTrack: true,
                                       receivedAtUptime: sample.timestamp.timeIntervalSince(base)).finalizedTrackPoints
        }
        result += pipeline.flushTrack()
        return result
    }
    func testRightAngleUTurnAndLoopRetainEveryMeasuredCorner() {
        let shapes: [[(Double, Double)]] = [
            [(0,0),(15,0),(30,0),(30,15),(30,30),(30,45)],
            [(0,0),(15,0),(30,0),(30,15),(15,15),(0,15)],
            [(0,0),(20,0),(20,20),(0,20),(0,0),(0,-20)]
        ]
        for shape in shapes {
            let values = shape.enumerated().map { sample(Double($0.offset) * 5, north: $0.element.0, east: $0.element.1, speed: 3) }
            let kept = Set(replay(values).map(\.candidateID))
            XCTAssertEqual(kept, Set(values.compactMap(\.sampleID)))
        }
    }
    func testStationaryDeparturePreservesEarliestConfirmedMovementPoint() {
        var values = (0...15).map { sample(Double($0) * 5) }
        let departure = (1...5).map { sample(75 + Double($0) * 3, north: Double($0) * 8, speed: 2.6) }
        values += departure
        let kept = Set(replay(values).map(\.candidateID))
        XCTAssertTrue(kept.contains(departure[0].sampleID!))
        XCTAssertTrue(kept.contains(departure.last!.sampleID!))
    }
    func testSlowWalkingDepartureAfterRedLightKeepsMeasuredFirstSteps() {
        let stopped = (0...15).map { sample(Double($0) * 5, speed: 0) }
        let departure = (1...8).map { sample(75 + Double($0) * 5, north: Double($0) * 5, speed: 1) }
        let finalized = replay(stopped + departure)
        let kept = Set(finalized.map(\.candidateID))
        for point in departure {
            XCTAssertTrue(kept.contains(point.sampleID!), "Confirmed walking must recover the first measured steps inside the stationary radius")
        }
        XCTAssertEqual(finalized.map(\.timestamp), finalized.map(\.timestamp).sorted(),
            "Recovered departure points must reach the recorder before later accepted points")
        var recorder = AutomaticTrajectoryRecorder()
        let drafts = finalized.map { recorder.draft(for: $0) }
        XCTAssertEqual(Set(drafts.filter { $0.timestamp > base.addingTimeInterval(75) }.compactMap(\.segmentID)).count, 1,
            "A measured walking departure must not create an extra segment through out-of-order recovery")
    }
    func testTwentyMinuteStationaryReplayDoesNotAccumulateDriftRoute() {
        let values = (0...240).map { sample(Double($0) * 5, north: sin(Double($0)) * 2, east: cos(Double($0)) * 2) }
        let kept = replay(values)
        let snapshots = kept.map { FootprintSnapshot(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude,
            t: $0.timestamp, source: "gps", sessionID: "s", segmentID: "a") }
        XCTAssertLessThan(TrajectorySummary.from(snapshots: snapshots).distanceMeters, 30)
    }
    func testWalkingSpeedAloneDoesNotUnlockStationaryJitterOrBridgeMissingFixes() {
        var detector = MotionStateDetector()
        for index in 0...30 {
            let observed = detector.observe(sample(Double(index) * 5,
                north: index > 15 ? sin(Double(index)) * 3 : 0, speed: index > 15 ? 1 : 0), configuration: .init())
            if index >= 15 { XCTAssertEqual(observed.state, .stationary) }
        }
        var pipeline = CoreLocationPipeline()
        _ = pipeline.process(sample(0, speed: 1), now: base, wantsDisplay: false, wantsTrack: true,
            receivedAtUptime: 0)
        let afterGap = sample(120, north: 100, speed: 1)
        let result = pipeline.process(afterGap, now: afterGap.timestamp, wantsDisplay: false, wantsTrack: true,
            receivedAtUptime: 120)
        XCTAssertNotNil(result.segmentBreakReason, "Missing movement must retain a real segment boundary")
    }
    func testSlowWalkingAndStopDepartureRequestCloserMeasurements() {
        for state: BackgroundTrackingState in [.lowPower, .stationary, .confirmingMovement, .moving] {
            let directive = BackgroundTrackingPolicy.adaptiveDirective(for: state, speed: 1)
            XCTAssertTrue(directive.wantsStandardUpdates)
            XCTAssertLessThanOrEqual(directive.distanceFilter, 3,
                "Walking first steps should not wait for an 8 m displacement")
        }
    }

    func testOneKilometerWalkPreservesCornersAndContinuousMeasuredEdges() {
        var values: [RawLocationSample] = []
        let corners: [(Double, Double)] = [(0,0), (252,0), (252,252), (0,252), (0,0)]
        var seconds = 0.0
        for leg in 0..<4 {
            for index in 0..<42 {
                let fraction = Double(index) / 42
                let north = corners[leg].0 + (corners[leg + 1].0 - corners[leg].0) * fraction
                let east = corners[leg].1 + (corners[leg + 1].1 - corners[leg].1) * fraction
                values.append(sample(seconds, north: north, east: east, speed: 1.2))
                seconds += 5
            }
        }
        values.append(sample(seconds, speed: 1.2))
        let kept = replay(values)
        var recorder = AutomaticTrajectoryRecorder()
        let snapshots = kept.map { point -> FootprintSnapshot in
            let draft = recorder.draft(for: point)
            return FootprintSnapshot(lat: draft.latitude, lon: draft.longitude, t: draft.timestamp,
                source: draft.source, sessionID: draft.sessionID, segmentID: draft.segmentID)
        }
        let summary = TrajectorySummary.from(snapshots: snapshots)
        XCTAssertGreaterThan(kept.count, 100)
        XCTAssertGreaterThan(summary.distanceMeters, 950)
        XCTAssertLessThan(summary.distanceMeters, 1060)
        XCTAssertGreaterThan(summary.connectedEdgeCount, 100)
        let ids = Set(kept.map(\.candidateID))
        for index in [0, 42, 84, 126, 168] { XCTAssertTrue(ids.contains(values[index].sampleID!)) }
    }
    func testUncertainTailIsMarkedProvisionalAndKeepsSystemSpeed() throws {
        let value = sample(0, speed: 1.5)
        let point = try XCTUnwrap(replay([value]).first)
        XCTAssertEqual(point.quality, .provisional)
        var recorder = AutomaticTrajectoryRecorder()
        let draft = recorder.draft(for: point)
        XCTAssertEqual(draft.systemSpeed, 1.5)
        XCTAssertEqual(draft.speed, 0)
        XCTAssertEqual(draft.recordingQualityRaw, "provisional")
    }
    func testAdaptiveSamplingIsBoundedAndExperimentalStationaryStopIsOptIn() {
        XCTAssertTrue(BackgroundTrackingPolicy.adaptiveDirective(for: .stationary, speed: nil).wantsStandardUpdates)
        XCTAssertFalse(BackgroundTrackingPolicy.adaptiveDirective(for: .stationary, speed: nil, experimentalLowPower: true).wantsStandardUpdates)
        XCTAssertEqual(BackgroundTrackingPolicy.adaptiveDirective(for: .moving, speed: 200).distanceFilter, 25)
        XCTAssertEqual(BackgroundTrackingPolicy.adaptiveDirective(for: .moving, speed: 1).distanceFilter, 3)
    }
    func testNonFiniteTimeNeverEntersGeometry() {
        var gate = LocationQualityGate()
        let bad = RawLocationSample(latitude: 31, longitude: 121, timestamp: Date(timeIntervalSince1970: .nan),
                                    horizontalAccuracy: 5, source: .standard)
        XCTAssertEqual(gate.evaluate(bad, now: base, maximumAccuracy: 100, maximumAge: 120, futureTolerance: 5), .reject(.invalidTimestamp))
    }
}

@MainActor final class ApplicationStorageTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Storage state timeout"); throw NSError(domain: "timeout", code: 1) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func testFailedOpenLeavesContainerUnavailableAndRetryCanRecover() async throws {
        let attempts = StorageFactoryProbe()
        let storage = ApplicationStorage(retryDelay: 30)
        storage.configure(factory: { try attempts.open() })
        try await wait { storage.message != nil }
        XCTAssertNil(storage.container)
        XCTAssertEqual(storage.attempts, 1)
        storage.retryNow(); storage.retryNow()
        try await wait { storage.container != nil }
        XCTAssertEqual(storage.attempts, 2)
        XCTAssertNil(storage.message)
        storage.cancel()
    }
    func testBootstrapFailureReusesOpenedStoreRatherThanReplacingIt() async throws {
        let store = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let storage = ApplicationStorage(retryDelay: 30)
        var calls = 0
        storage.configure(factory: { store }, bootstrap: { _ in
            calls += 1
            if calls == 1 { throw NSError(domain: "recover", code: 1) }
        })
        try await wait { storage.message != nil }
        XCTAssertNil(storage.container)
        storage.retryNow()
        try await wait { storage.container != nil }
        XCTAssertTrue(storage.container === store)
        XCTAssertEqual(calls, 2)
        storage.cancel()
    }
    func testHealthKeepsSuccessfulDatesAcrossProcessSnapshotAndResetClearsThem() {
        let name = "Trace.HealthTest.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = RecordingHealthStore(defaults: defaults)
        var value = RecordingHealthSnapshot(); value.lastReceiptAt = Date(); value.lastSavedAt = Date()
        store.apply(value)
        store.apply(.init())
        XCTAssertEqual(store.snapshot.lastSavedAt, value.lastSavedAt)
        let reopened = RecordingHealthStore(defaults: defaults)
        XCTAssertEqual(reopened.snapshot.lastReceiptAt, value.lastReceiptAt)
        store.reset()
        XCTAssertNil(store.snapshot.lastReceiptAt)
    }
    func testPagedProjectionPreservesAccuracyAndHonorsCancellation() async throws {
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(),
            source: "gps", horizontalAccuracy: 80)))
        try context.save()
        let projection = try FootprintReadProjection.load(container: container)
        XCTAssertEqual(projection.rowCount, 1)
        XCTAssertFalse(try XCTUnwrap(projection.snapshots.first).connectionEligible)
        let task = Task.detached { () throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return try FootprintReadProjection.load(container: container).rowCount
        }
        do { _ = try await task.value; XCTFail("Cancelled history read must stop before fetching") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
    func testModernStreamOwnsOneTaskAndCancelsLateDelivery() async throws {
        let (stream, continuation) = AsyncThrowingStream<CLLocation, Error>.makeStream()
        var starts = 0, ends = 0, received = 0
        let adapter = ModernLocationAdapter(streamFactory: { stream }, sessionFactory: {
            starts += 1; return { ends += 1 }
        })
        adapter.reconcile(enabled: true, authorized: true, onLocation: { _ in received += 1 })
        adapter.reconcile(enabled: true, authorized: true)
        continuation.yield(CLLocation(latitude: 31, longitude: 121))
        try await wait { received == 1 }
        XCTAssertEqual(starts, 1)
        adapter.stop(); adapter.stop()
        continuation.yield(CLLocation(latitude: 32, longitude: 121))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(received, 1); XCTAssertEqual(ends, 1); XCTAssertFalse(adapter.active)
    }
    func testModernStreamFailureEndsSessionBeforeReportingFailure() async throws {
        let (stream, continuation) = AsyncThrowingStream<CLLocation, Error>.makeStream()
        var ended = false, failed = false
        let adapter = ModernLocationAdapter(streamFactory: { stream }, sessionFactory: { { ended = true } })
        adapter.reconcile(enabled: true, authorized: true, onFailure: { _ in failed = ended })
        continuation.finish(throwing: NSError(domain: "stream", code: 1))
        try await wait { failed }
        XCTAssertFalse(adapter.active)
    }
    func testModernAdapterDoesNotStartOrRequestPermissionWhenOptInIsOff() {
        let adapter = ModernLocationAdapter()
        adapter.reconcile(enabled: false, authorized: true)
        XCTAssertFalse(adapter.active)
        adapter.reconcile(enabled: true, authorized: false)
        XCTAssertFalse(adapter.active)
    }
}

private final class StorageFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var attempt = 0
    func open() throws -> ModelContainer {
        let value = lock.withLock { attempt += 1; return attempt }
        if value == 1 { throw NSError(domain: "disk", code: 1) }
        return try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
}
