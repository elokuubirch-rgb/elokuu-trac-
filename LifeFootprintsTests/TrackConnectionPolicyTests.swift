import XCTest
@testable import LifeFootprints

final class TrackConnectionPolicyTests: XCTestCase {
    func testHistoricalSegmentSplitsWithoutLosingPoints() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let samples = [
            TrajectorySample(id: "a", source: .coreLocation, sessionID: "s", segmentID: "old",
                             latitude: 31, longitude: 121, timestamp: date),
            TrajectorySample(id: "b", source: .coreLocation, sessionID: "s", segmentID: "old",
                             latitude: 31.001, longitude: 121, timestamp: date.addingTimeInterval(120))
        ]
        let trajectory = try XCTUnwrap(TrajectoryBuilder.build(samples: samples).first)
        XCTAssertEqual(trajectory.segments.count, 2)
        XCTAssertEqual(trajectory.segments.flatMap(\.points).count, 2)
        XCTAssertEqual(samples.map(\.segmentID), ["old", "old"])
    }

    func testEvidenceAwareSegmentIsNotSplitAgainByLegacyThirtySecondRule() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let segmentID = "auto:1:session:segment-v2:0"
        let samples = [
            TrajectorySample(id: "a", source: .coreLocation, sessionID: "s",
                             segmentID: segmentID, latitude: 31, longitude: 121,
                             timestamp: date),
            TrajectorySample(id: "b", source: .coreLocation, sessionID: "s",
                             segmentID: segmentID, latitude: 31.001, longitude: 121,
                             timestamp: date.addingTimeInterval(75))
        ]
        let trajectory = try XCTUnwrap(TrajectoryBuilder.build(samples: samples).first)
        XCTAssertEqual(trajectory.segments.count, 1)
        XCTAssertEqual(trajectory.segments.first?.points.count, 2)
    }

    func testSparseSamplesAreNotContinuousRoutes() {
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(source: .standard, elapsed: 120, distance: 1_000))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(source: .visit, elapsed: 10, distance: 100))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(source: .significantChange, elapsed: 10, distance: 100))
    }

    func testContinuousHighSpeedHasNoFixedSpeedCap() {
        XCTAssertTrue(TrackConnectionPolicy.permitsConnection(source: .standard, elapsed: 10, distance: 2_000))
        XCTAssertTrue(TrackConnectionPolicy.permitsConnection(source: .standard, elapsed: 30, distance: 5_000))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(source: .standard, elapsed: 30.1, distance: 10))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(source: .standard, elapsed: 10, distance: .nan))
    }

    func testAccurateMovingEvidenceAllowsBoundedAdaptiveGap() {
        let walking = TrackConnectionPolicy.Evidence(
            previousAccuracy: 5, currentAccuracy: 8,
            systemSpeed: 1.4, derivedSpeed: 1.5, motionState: .moving)
        XCTAssertTrue(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 75, distance: 110, evidence: walking))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 91, distance: 130, evidence: walking))

        let driving = TrackConnectionPolicy.Evidence(
            previousAccuracy: 5, currentAccuracy: 6,
            systemSpeed: 15, derivedSpeed: 14, motionState: .moving)
        XCTAssertTrue(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 45, distance: 630, evidence: driving))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 46, distance: 640, evidence: driving))
    }

    func testAdaptiveGapRequiresReliableStandardMovingEvidence() {
        let poor = TrackConnectionPolicy.Evidence(
            previousAccuracy: 5, currentAccuracy: 50,
            systemSpeed: 1.5, derivedSpeed: 1.5, motionState: .moving)
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 45, distance: 60, evidence: poor))
        let stationary = TrackConnectionPolicy.Evidence(
            previousAccuracy: 5, currentAccuracy: 5,
            systemSpeed: 1.5, derivedSpeed: 1.5, motionState: .stationary)
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(
            source: .standard, elapsed: 45, distance: 60, evidence: stationary))
        XCTAssertFalse(TrackConnectionPolicy.permitsConnection(
            source: .significantChange, elapsed: 20, distance: 20,
            evidence: stationary))
    }

    func testPhotoInterpolationIsBoundedAndDoesNotExtrapolate() {
        let index = TrailIndex(points: [TrailPoint(lat: 31, lon: 121, t: 100),
                                       TrailPoint(lat: 31.001, lon: 121, t: 220)])
        XCTAssertNotNil(index.interpolate(at: 160))
        XCTAssertNil(index.interpolate(at: 99))
        XCTAssertNil(index.interpolate(at: 221))
        let sparse = TrailIndex(points: [TrailPoint(lat: 31, lon: 121, t: 100),
                                        TrailPoint(lat: 31.001, lon: 121, t: 221)])
        XCTAssertNil(sparse.interpolate(at: 160))
    }
}
