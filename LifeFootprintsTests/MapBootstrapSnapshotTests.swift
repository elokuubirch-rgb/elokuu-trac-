import XCTest
import SwiftData
@testable import LifeFootprints

@MainActor final class MapBootstrapSnapshotTests: XCTestCase {
    private func store() throws -> ModelContainer {
        try ModelContainer(for: FootprintPoint.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func testDateQueryUsesHalfOpenIntervalAndDoesNotReadOldRows() throws {
        let container = try store(), context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for seconds in [-100.0, -1, 0, 1, 59, 60, 100] {
            context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31, longitude: 121,
                timestamp: start.addingTimeInterval(seconds), source: "manual")))
        }
        try context.save()
        let result = try FootprintReadProjection.load(container: container,
            interval: DateInterval(start: start, duration: 60))
        XCTAssertEqual(result.rowCount, 3)
        XCTAssertEqual(result.snapshots.map(\.t), [0.0, 1, 59].map { start.addingTimeInterval($0) })
    }

    func testScopedReadMatchesFullResolutionAcrossMidnightAndSourceOverlap() throws {
        let container = try store(), context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for index in 0..<12 {
            let time = start.addingTimeInterval(Double(index * 20 - 40))
            let lon = 121 + Double(index) * 0.0001
            context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31, longitude: lon,
                timestamp: time, source: "gps", sessionID: "night", segmentID: "night:segment-v2:0",
                horizontalAccuracy: 5, speed: 3)))
            context.insert(WorkoutRoutePoint(workoutID: "night-workout", latitude: 31, longitude: lon,
                altitude: 1, timestamp: time, routeID: "route-night", pointIndex: index,
                horizontalAccuracy: 5, speed: 3))
        }
        for index in 0..<1000 {
            context.insert(WorkoutRoutePoint(workoutID: "old", latitude: 32, longitude: 122,
                altitude: 1, timestamp: start.addingTimeInterval(Double(index) - 86400),
                routeID: "route-old", pointIndex: index))
        }
        try context.save()
        let interval = DateInterval(start: start, duration: 86400)
        let repository = TrajectoryRepository(container: container)
        let full = TrajectoryConflictResolver.resolve(try repository.load())
        let scoped = try repository.loadResolved(overlapping: interval)
        XCTAssertEqual(Set(scoped.trajectories.map(\.sessionID)), ["night", "night-workout"])
        let expected = ResolvedFootprintProjection.load(from: full.points.filter {
            $0.point.timestamp >= interval.start && $0.point.timestamp < interval.end
        }, matching: []).snapshots
        let actual = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        let ordered: ([FootprintSnapshot]) -> [FootprintSnapshot] = { points in
            points.sorted { $0.t == $1.t ? $0.source < $1.source : $0.t < $1.t }
        }
        XCTAssertEqual(ordered(actual.points), ordered(expected))
        XCTAssertTrue(actual.points.contains { $0.source == "gps" && $0.isSuppressedDuplicate })
        XCTAssertEqual(Set(actual.points.filter { $0.source == "health" }.compactMap(\.segmentID)),
                       Set(expected.filter { $0.source == "health" }.compactMap(\.segmentID)))
    }

    func testLegacyWorkoutWithoutSummaryOrRouteInventoryIsIncluded() throws {
        let container = try store(), context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for index in 0..<4 {
            context.insert(WorkoutRoutePoint(workoutID: "legacy", latitude: 31,
                longitude: 121 + Double(index) * 0.0001, altitude: 1,
                timestamp: start.addingTimeInterval(Double(index * 10)), horizontalAccuracy: 5))
        }
        try context.save()
        let result = try MapBootstrapSnapshotLoader.load(container: container,
            interval: DateInterval(start: start, duration: 60))
        XCTAssertEqual(result.points.count, 4)
        XCTAssertTrue(result.points.allSatisfy { $0.source == "health" })
        XCTAssertEqual(Set(result.points.compactMap(\.segmentID)).count, 1)
    }

    func testSparseCSVRemainsAPlaceInsteadOfAnInventedRoute() throws {
        let container = try store(), context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for seconds in [-86400.0, 1] {
            context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31, longitude: 121,
                timestamp: start.addingTimeInterval(seconds), source: "csv")))
        }
        try context.save()
        let result = try MapBootstrapSnapshotLoader.load(container: container,
            interval: DateInterval(start: start, duration: 60))
        XCTAssertEqual(result.points.count, 1)
        let layers = try MapScreen.computeDerivedLayers(snapshots: result.points, cutoff: nil, scope: .all,
            showLines: true, showWorkouts: true, presentationSystem: .wgs84,
            usesPersistentLODCache: false, matchedSegments: [:])
        XCTAssertTrue(layers.routes.isEmpty)
    }

    func testMergeReplacesOnlyCoveredPreviewWindowAndPreservesRecentExactPoints() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let before = FootprintSnapshot(lat: 31, lon: 121, t: start.addingTimeInterval(-1), source: "gps")
        let stale = FootprintSnapshot(lat: 32, lon: 122, t: start, source: "gps")
        let fresh = FootprintSnapshot(lat: 33, lon: 123, t: start, source: "gps")
        let after = FootprintSnapshot(lat: 34, lon: 124, t: start.addingTimeInterval(60), source: "gps")
        let recent = MapBootstrapSnapshotLoader.Result(interval: .init(start: start, duration: 60),
            points: [fresh], footprintRows: 1, trajectories: 1)
        XCTAssertEqual(MapBootstrapSnapshotLoader.merging(recent, into: [before, stale, after]),
                       [before, fresh, after])
    }

    func testBootstrapWindowIncludesYesterdayAndTodayAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 3, day: 8, hour: 12)))
        let recent = MapBootstrapSnapshotLoader.interval(scope: .all, now: now, calendar: calendar)
        XCTAssertEqual(recent.duration, 47 * 3600)
        let today = MapBootstrapSnapshotLoader.interval(scope: .today, now: now, calendar: calendar)
        XCTAssertEqual(today.duration, 23 * 3600)
        XCTAssertEqual(today.start, calendar.startOfDay(for: now))
        let older = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 3, day: 1)))
        let explicit = MapBootstrapSnapshotLoader.interval(scope: .day(older), now: now, calendar: calendar)
        XCTAssertEqual(explicit.duration, 24 * 3600)
        XCTAssertEqual(explicit.start, older)
    }
}
