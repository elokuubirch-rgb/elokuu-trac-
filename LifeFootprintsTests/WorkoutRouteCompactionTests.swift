import XCTest
import SwiftData
@testable import LifeFootprints

final class WorkoutRouteCompactionTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: WorkoutRecord.self, WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            WorkoutRouteTrack.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func seedRoute(_ container: ModelContainer, routeID: String, workoutID: String, count: Int) throws {
        let context = ModelContext(container)
        context.insert(WorkoutRouteRecord(routeID: routeID, workoutID: workoutID, sourceIdentifier: "src"))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<count {
            context.insert(WorkoutRoutePoint(
                workoutID: workoutID, latitude: 31.2 + Double(index) * 0.00001,
                longitude: 121.4 + Double(index) * 0.00001, altitude: 10 + Double(index % 5),
                timestamp: start.addingTimeInterval(Double(index)), routeID: routeID,
                segmentIndex: 0, pointIndex: index,
                horizontalAccuracy: 5, speed: index % 2 == 0 ? 1.5 : nil, sourceIdentifier: "src"))
        }
        try context.save()
    }

    func testCompactionMovesPointsIntoOneTrackAndIsIdempotent() throws {
        let defaults = UserDefaults(suiteName: "route-compaction-\(UUID().uuidString)")!
        let container = try makeContainer()
        try seedRoute(container, routeID: "r1", workoutID: "w1", count: 120)
        try seedRoute(container, routeID: "r2", workoutID: "w2", count: 80)

        let first = WorkoutRouteCompaction.runIfNeeded(
            container: container, defaults: defaults, pauseBetweenRoutes: 0)
        XCTAssertEqual(first.compactedRoutes, 2)
        XCTAssertEqual(first.failedRoutes, 0)
        XCTAssertEqual(first.pointsRemoved, 200)

        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkoutRoutePoint>()), 0)
        let tracks = try context.fetch(FetchDescriptor<WorkoutRouteTrack>())
        XCTAssertEqual(tracks.map(\.pointCount).sorted(), [80, 120])
        let track = try XCTUnwrap(WorkoutRouteStore.track(routeID: "r1", in: context))
        let decoded = try XCTUnwrap(WorkoutRouteStore.decode(track))
        XCTAssertEqual(decoded.count, 120)
        XCTAssertEqual(decoded[7].pointIndex, 7)
        XCTAssertNil(decoded[1].speed)
        XCTAssertEqual(decoded[2].speed, 1.5)

        let second = WorkoutRouteCompaction.runIfNeeded(
            container: container, defaults: defaults, pauseBetweenRoutes: 0)
        XCTAssertEqual(second.compactedRoutes, 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkoutRouteTrack>()), 2)
    }

    func testRepositoryReadsTracksTheSameAsPoints() throws {
        let defaults = UserDefaults(suiteName: "route-compaction-\(UUID().uuidString)")!
        let container = try makeContainer()
        try seedRoute(container, routeID: "r1", workoutID: "w1", count: 60)
        let repository = TrajectoryRepository(container: container, persistentCache: PersistentTrajectoryCache.shared)
        let before = try repository.loadWorkoutSnapshotsFallback()
        WorkoutRouteCompaction.runIfNeeded(container: container, defaults: defaults, pauseBetweenRoutes: 0)
        let after = try repository.loadWorkoutSnapshotsFallback()
        XCTAssertEqual(before.count, after.count)
        for (lhs, rhs) in zip(before, after) {
            XCTAssertEqual(lhs.lat, rhs.lat, accuracy: 1e-7)
            XCTAssertEqual(lhs.lon, rhs.lon, accuracy: 1e-7)
            XCTAssertEqual(lhs.t.timeIntervalSince(rhs.t), 0, accuracy: 0.001)
        }
    }
}
