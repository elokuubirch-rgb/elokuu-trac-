import CoreLocation
import XCTest
@testable import LifeFootprints

final class LiveTrackTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func candidate(_ index: Int, accuracy: Double = 5) -> TrackCandidate {
        TrackCandidate(coordinate: .init(latitude: 31, longitude: 121 + Double(index) * 0.0001),
            timestamp: base.addingTimeInterval(Double(index) * 3), horizontalAccuracy: accuracy,
            altitude: 0, systemSpeed: 3, derivedSpeed: 3, acceleration: nil, course: 90,
            source: .standard, motionState: .moving, realtimeConfidence: 0.9)
    }

    private func output(_ decision: RealtimeTrackDecision?, correction: TrackCorrectionOutput? = nil)
        -> LocationPipelineOutput {
        .init(displayLocation: nil, displayDecision: nil, displayRejection: nil, displayMotion: nil,
            realtimeDecision: decision, trackQualityRejection: nil, trackMotion: nil,
            postFilterOutput: correction, finalizedTrackPoints: correction?.finalizedPoints ?? [],
            segmentBreakReason: nil)
    }

    private func finalized(_ candidate: TrackCandidate) -> FinalizedTrackPoint {
        .init(candidateID: candidate.id, coordinate: candidate.coordinate, timestamp: candidate.timestamp,
            horizontalAccuracy: 5, altitude: 0, derivedSpeed: 3, course: 90, source: .standard,
            motionState: .moving, finalConfidence: 0.9)
    }

    func testFirstMeasurementsAreVisibleBeforeWindowOrPersistenceCompletes() {
        var pipeline = CoreLocationPipeline()
        for index in 0..<2 {
            let point = candidate(index)
            let raw = RawLocationSample(latitude: point.coordinate.latitude,
                longitude: point.coordinate.longitude, timestamp: point.timestamp,
                speed: 3, horizontalAccuracy: 5, source: .standard)
            let result = pipeline.process(raw, now: raw.timestamp, wantsDisplay: true, wantsTrack: true)
            XCTAssertTrue(result.finalizedTrackPoints.isEmpty)
            XCTAssertEqual(pipeline.liveTrackSnapshot.points.count, index + 1)
            XCTAssertEqual(pipeline.liveTrackSnapshot.points.last?.id, raw.observationID)
            XCTAssertEqual(pipeline.liveTrackSnapshot.points.last?.measurement.coordinate.longitude,
                           raw.longitude)
        }
    }

    func testRejectedOrDisplayOnlyLocationsCannotBecomeTrackAnchors() {
        var pipeline = CoreLocationPipeline()
        let good = RawLocationSample(latitude: 31, longitude: 121, timestamp: base,
            speed: 3, horizontalAccuracy: 5, source: .standard)
        let result = pipeline.process(good, now: base, wantsDisplay: true, wantsTrack: false)
        XCTAssertNotNil(result.displayLocation)
        XCTAssertTrue(pipeline.liveTrackSnapshot.points.isEmpty)
        let poor = RawLocationSample(latitude: 31, longitude: 121, timestamp: base,
            horizontalAccuracy: 180, source: .standard)
        _ = pipeline.process(poor, now: base, wantsDisplay: false, wantsTrack: true)
        XCTAssertTrue(pipeline.liveTrackSnapshot.points.isEmpty)
    }

    func testCorrectionReplacesAnAnchorEvenWhenCountDoesNotChange() {
        var buffer = LiveTrackBuffer()
        let a = candidate(0), spike = candidate(1), corrected = candidate(2)
        buffer.consume(output(.candidate(a)))
        buffer.consume(output(.candidate(spike)))
        let previous = buffer.snapshot
        buffer.consume(output(.candidate(corrected), correction: .removed(
            candidateIDs: [spike.id], reason: .triSpike)))
        XCTAssertEqual(buffer.snapshot.points.count, previous.points.count)
        XCTAssertGreaterThan(buffer.snapshot.revision, previous.revision)
        XCTAssertEqual(buffer.snapshot.points.map(\.id), [a.id, corrected.id])
    }

    func testRollingBufferIsBoundedAndRevisionAdvancesAtConstantCount() {
        var buffer = LiveTrackBuffer(maximumPoints: 8)
        var last: TrackCandidate?
        for index in 0..<1_000 {
            let point = candidate(index)
            buffer.consume(output(.candidate(point)))
            last = point
        }
        XCTAssertEqual(buffer.snapshot.points.count, 8)
        XCTAssertEqual(buffer.snapshot.revision, 1_000)
        XCTAssertEqual(buffer.snapshot.points.last?.id, last?.id)
        XCTAssertEqual(buffer.snapshot.points.first?.measurement.timestamp, candidate(992).timestamp)
    }

    func testFlushFinalizesExistingIDsAndDoesNotInventPoints() {
        var pipeline = CoreLocationPipeline()
        let raw = RawLocationSample(latitude: 31, longitude: 121, timestamp: base,
            speed: 3, horizontalAccuracy: 5, source: .standard)
        _ = pipeline.process(raw, now: base, wantsDisplay: true, wantsTrack: true)
        let before = pipeline.liveTrackSnapshot
        let points = pipeline.flushTrack()
        XCTAssertEqual(points.map(\.candidateID), before.points.map(\.id))
        XCTAssertEqual(pipeline.liveTrackSnapshot.points.map(\.id), before.points.map(\.id))
        XCTAssertTrue(pipeline.liveTrackSnapshot.points.allSatisfy(\.isFinalized))
        XCTAssertGreaterThan(pipeline.liveTrackSnapshot.revision, before.revision)
    }

    func testRestartAndUnreliableGapRemainSeparateSegments() {
        var buffer = LiveTrackBuffer()
        buffer.consume(output(.candidate(candidate(0))))
        buffer.startNewSegment()
        buffer.consume(output(.candidate(candidate(1))))
        buffer.consume(output(.newSegmentCandidate(candidate(2), .unreliableGap)))
        XCTAssertEqual(Set(buffer.snapshot.points.map(\.segment)).count, 3)
        buffer.reset()
        XCTAssertTrue(buffer.snapshot.points.isEmpty)
    }

    func testCommittedHistoryRetainsOneSeamWithTheSameRoadAnchor() throws {
        var buffer = LiveTrackBuffer()
        let a = candidate(0), b = candidate(1), c = candidate(2)
        for point in [a, b, c] { buffer.consume(output(.candidate(point))) }
        buffer.finalize([finalized(a), finalized(b)])
        let snapshot = buffer.snapshot
        let roadAnchor = CoordinateValue(latitude: 31.00001, longitude: 121.00009)
        let history = [snapshot.points[0].key: CoordinateValue(latitude: 31, longitude: 121),
                       snapshot.points[1].key: roadAnchor]
        let handedOff = snapshot.handingOff(to: history)
        XCTAssertEqual(handedOff.points.map(\.id), [b.id, c.id])
        XCTAssertTrue(try XCTUnwrap(handedOff.points.first).isHistoryAnchor)
        XCTAssertEqual(handedOff.points.first?.presentationCoordinate, roadAnchor)
        XCTAssertFalse(try XCTUnwrap(handedOff.points.last).isHistoryAnchor)
        // Until the map commits history, all measured anchors remain visible.
        XCTAssertEqual(snapshot.handingOff(to: [:]), snapshot)
    }

    func testHistoryCannotClaimPendingPointsOrJoinDifferentSegments() {
        var buffer = LiveTrackBuffer()
        let a = candidate(0), b = candidate(1)
        buffer.consume(output(.candidate(a)))
        buffer.consume(output(.newSegmentCandidate(b, .locationRestart)))
        buffer.finalize([finalized(a)])
        let snapshots = buffer.snapshot
        let history = [snapshots.points[0].key: CoordinateValue(latitude: 31, longitude: 121),
                       snapshots.points[1].key: CoordinateValue(latitude: 31, longitude: 121.0001)]
        XCTAssertEqual(snapshots.handingOff(to: history).points.map(\.id), [b.id])
        XCTAssertFalse(snapshots.handingOff(to: history).points[0].isHistoryAnchor)
    }

    func testTimeSelectionDoesNotLeakNewMeasurementsIntoPastView() {
        var buffer = LiveTrackBuffer()
        for index in 0..<4 { buffer.consume(output(.candidate(candidate(index)))) }
        XCTAssertEqual(buffer.snapshot.selecting { $0 < base.addingTimeInterval(6) }.points.count, 2)
    }

    func testRecordingStateDistinguishesQuietStationaryFromMissingMovingSignal() {
        let latest = LiveTrackPoint(measurement: candidate(0), segment: 0, isFinalized: false)
        func state(enabled: Bool = true, full: Bool = true, paused: Bool = false,
                   point: LiveTrackPoint? = latest, moving: Bool = true, age: Double = 0) -> LiveRecordingState {
            .evaluate(enabled: enabled, fullAccuracy: full, paused: paused, latest: point,
                      moving: moving, now: base.addingTimeInterval(age))
        }
        XCTAssertEqual(state(enabled: false), .off)
        XCTAssertEqual(state(point: nil), .waiting)
        XCTAssertEqual(state(full: false, point: nil), .weakSignal)
        XCTAssertEqual(state(), .recording)
        XCTAssertEqual(state(full: false), .weakSignal)
        XCTAssertEqual(state(paused: true), .weakSignal)
        XCTAssertEqual(state(age: 21), .weakSignal)
        XCTAssertEqual(state(moving: false, age: 120), .recording)
    }
}
