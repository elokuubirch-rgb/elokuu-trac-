import XCTest
import SwiftData
import MapKit
@testable import LifeFootprints

final class MapPhotoLayerLoaderTests: XCTestCase {
    @MainActor
    func testDeletionAndRegionUpdateReuseAssociationsWithoutReadingTrajectories() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let first = photo("first", latitude: 31.2)
        let second = photo("second", latitude: 32.2)
        context.insert(first)
        context.insert(second)
        try context.save()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PhotoTrajectoryAssociationStore(url: directory.appendingPathComponent("associations.plist"))
        let safety = DataRevisionStore.displaySafetyRevision()
        var trajectoryReads = 0
        func load() throws -> MapPhotoLayerLoader.Result {
            try MapPhotoLayerLoader.load(container: container, scope: .all,
                trajectoryRevision: DataRevisionStore.snapshot().trajectory, safetyRevision: safety,
                associations: store, loadResolution: {
                    trajectoryReads += 1
                    return TrajectoryConflictResolver.resolve([])
                })
        }
        XCTAssertEqual(try load().photoCount, 2)
        XCTAssertEqual(trajectoryReads, 1)
        context.delete(second)
        first.provinceName = "更新后的省份"
        try context.save()
        let updated = try load()
        XCTAssertEqual(updated.photoCount, 1)
        XCTAssertEqual(updated.index.province.map(\.name), ["更新后的省份"])
        XCTAssertEqual(trajectoryReads, 1, "Photo-only edits must not reenter the trajectory reader")
        context.delete(first)
        try context.save()
        XCTAssertEqual(try load().photoCount, 0)
        XCTAssertEqual(trajectoryReads, 1)
    }

    @MainActor
    func testNewPhotoRetainsExactMatcherAndFilteredCacheHitsSkipTrajectoryReads() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let record = photo("new", latitude: 31.2)
        context.insert(record)
        try context.save()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PhotoTrajectoryAssociationStore(url: directory.appendingPathComponent("associations.plist"))
        let point = TrajectorySample(id: "route-point", source: .healthWorkout,
            sourceIdentifier: "watch", sessionID: "workout", segmentID: "segment",
            latitude: 31.2001, longitude: 121,
            timestamp: record.timestamp, horizontalAccuracy: 5)
        let endpoint = TrajectorySample(id: "route-end", source: .healthWorkout,
            sourceIdentifier: "watch", sessionID: "workout", segmentID: "segment",
            latitude: 31.2002, longitude: 121,
            timestamp: record.timestamp.addingTimeInterval(5), horizontalAccuracy: 5)
        let resolution = TrajectoryConflictResolver.resolve(TrajectoryBuilder.build(samples: [point, endpoint]))
        XCTAssertEqual(resolution.points.count, 2)
        let safety = DataRevisionStore.displaySafetyRevision()
        var reads = 0
        let loaded = try MapPhotoLayerLoader.load(container: container, scope: .all,
            trajectoryRevision: 0, safetyRevision: safety, associations: store,
            loadResolution: { reads += 1; return resolution })
        let exactPoints = resolution.points.filter { $0.suppressedByTrajectoryID == nil }.map {
            TrailPoint(lat: $0.point.latitude, lon: $0.point.longitude,
                t: $0.point.timestamp.timeIntervalSince1970, source: $0.source,
                trajectoryID: $0.trajectoryID, sessionID: $0.sessionID, segmentID: $0.segmentID,
                horizontalAccuracy: $0.point.horizontalAccuracy, confidence: $0.confidence,
                originalPointID: $0.point.id)
        }
        let expected = ClusterIndex.build(records: [record], trails: TrailIndex(points: exactPoints))
        XCTAssertEqual(loaded.exact, 1, "New photos must retain exact binding rather than use raw GPS")
        XCTAssertEqual(loaded.index.spot.map(\.id), expected.spot.map(\.id))
        XCTAssertEqual(loaded.index.spot.map(\.lat), expected.spot.map(\.lat))
        XCTAssertEqual(loaded.index.spot.map(\.lon), expected.spot.map(\.lon))
        XCTAssertEqual(reads, 1)
        let year = Calendar.current.component(.year, from: record.timestamp)
        let cached = try MapPhotoLayerLoader.load(container: container, scope: .year(year),
            trajectoryRevision: 0, safetyRevision: safety, associations: store,
            loadResolution: { reads += 1; return resolution })
        XCTAssertEqual(cached.photoCount, 1)
        XCTAssertEqual(cached.index.spot.map(\.id), expected.spot.map(\.id))
        XCTAssertEqual(reads, 1)
    }

    @MainActor
    func testChangingTimeScopeDoesNotEvictAssociationsOutsideTheVisibleYear() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let first = photo("2023", latitude: 31.2)
        let second = photo("2022", latitude: 32.2)
        second.timestamp = first.timestamp.addingTimeInterval(-366 * 86_400)
        context.insert(first)
        context.insert(second)
        try context.save()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PhotoTrajectoryAssociationStore(url: directory.appendingPathComponent("associations.plist"))
        let safety = DataRevisionStore.displaySafetyRevision()
        var reads = 0
        func load(_ scope: MapTimeScope) throws -> MapPhotoLayerLoader.Result {
            try MapPhotoLayerLoader.load(container: container, scope: scope,
                trajectoryRevision: 0, safetyRevision: safety, associations: store,
                loadResolution: { reads += 1; return TrajectoryConflictResolver.resolve([]) })
        }
        XCTAssertEqual(try load(.all).photoCount, 2)
        let firstYear = Calendar.current.component(.year, from: first.timestamp)
        let secondYear = Calendar.current.component(.year, from: second.timestamp)
        XCTAssertNotEqual(firstYear, secondYear)
        XCTAssertEqual(try load(.year(firstYear)).photoCount, 1)
        XCTAssertEqual(try load(.year(secondYear)).photoCount, 1)
        XCTAssertEqual(try load(.all).photoCount, 2)
        XCTAssertEqual(reads, 1)
    }

    func testLODCooperativeCancellationFallsBackToUnmodifiedPoints() {
        let points = (0..<10_000).map { MKMapPoint(x: Double($0), y: sin(Double($0))) }
        var checks = 0
        let result = ZoomAwareRouteGeometry.simplify(points, tolerance: 0.1, shouldContinue: {
            checks += 1
            return checks < 3
        })
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(result.count, points.count)
        XCTAssertEqual(result.first?.x, points.first?.x)
        XCTAssertEqual(result.last?.x, points.last?.x)
    }

    @MainActor
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: PhotoRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func photo(_ id: String, latitude: Double) -> PhotoRecord {
        let record = PhotoRecord(localIdentifier: id, latitude: latitude, longitude: 121,
                                 timestamp: Date(timeIntervalSince1970: 1_700_000_000))
        record.countryName = "中国"
        record.provinceName = "上海市"
        record.cityName = "上海市"
        record.regionState = 1
        return record
    }
}
