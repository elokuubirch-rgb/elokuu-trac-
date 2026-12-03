import XCTest
import SwiftData
import MapKit
@testable import LifeFootprints

final class Performance245Tests: XCTestCase {
    func testGeometryBoundsCoverRawPointsIncludingEmptyAndDegenerateRoutes() {
        let empty = ZoomAwareRouteGeometry(coordinates: [])
        XCTAssertTrue(empty.boundingMapRect.isNull)
        for coordinates in [
            [CLLocationCoordinate2D(latitude: 31, longitude: 121)],
            [CLLocationCoordinate2D(latitude: 31, longitude: 121),
             CLLocationCoordinate2D(latitude: 32, longitude: 122),
             CLLocationCoordinate2D(latitude: 30, longitude: 120)]
        ] {
            let geometry = ZoomAwareRouteGeometry(coordinates: coordinates)
            for point in geometry.rawPoints {
                XCTAssertGreaterThanOrEqual(point.x, geometry.boundingMapRect.minX)
                XCTAssertLessThanOrEqual(point.x, geometry.boundingMapRect.maxX)
                XCTAssertGreaterThanOrEqual(point.y, geometry.boundingMapRect.minY)
                XCTAssertLessThanOrEqual(point.y, geometry.boundingMapRect.maxY)
            }
            XCTAssertGreaterThanOrEqual(geometry.boundingMapRect.width, 1)
            XCTAssertGreaterThanOrEqual(geometry.boundingMapRect.height, 1)
        }
    }

    func testWorkoutReuseRequiresCompleteChangeHistory() throws {
        let name = "Performance245Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertNil(DataRevisionStore.changedGPSSessions(after: 0, through: 1, defaults: defaults))
        DataRevisionStore.commit(.trajectory, reason: "health", workoutTrajectoriesOnly: true,
                                 defaults: defaults, publish: false)
        XCTAssertEqual(DataRevisionStore.changedGPSSessions(after: 0, through: 1, defaults: defaults), [])
        DataRevisionStore.commit(.trajectory, reason: "gps", defaults: defaults, publish: false)
        DataRevisionStore.commit(.trajectory, reason: "health", workoutTrajectoriesOnly: true,
                                 defaults: defaults, publish: false)
        XCTAssertNil(DataRevisionStore.changedGPSSessions(after: 0, through: 3, defaults: defaults))
        XCTAssertEqual(DataRevisionStore.changedGPSSessions(after: 2, through: 3, defaults: defaults), [])
        XCTAssertNil(DataRevisionStore.changedGPSSessions(after: 1, through: 2, defaults: defaults))
        for _ in 0..<130 {
            DataRevisionStore.commit(.trajectory, reason: "health", workoutTrajectoriesOnly: true,
                                     defaults: defaults, publish: false)
        }
        XCTAssertNil(DataRevisionStore.changedGPSSessions(after: 2, through: 133, defaults: defaults))
        XCTAssertEqual(DataRevisionStore.changedGPSSessions(after: 132, through: 133, defaults: defaults), [])
    }

    func testPhotoRangeReadPreservesTemporalAndSpatialCandidatesAndSkipsUnrelatedChunk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PersistentTrajectoryCache(fileURL: directory.appendingPathComponent("cache.bin"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func samples(_ session: String, lat: Double, lon: Double, offset: TimeInterval) -> [TrajectorySample] {
            (0..<5).map { i in
                TrajectorySample(id: "\(session)-\(i)", source: .healthWorkout,
                    sourceIdentifier: session, sessionID: session, routeID: session,
                    latitude: lat + Double(i) * 0.0001, longitude: lon,
                    timestamp: base.addingTimeInterval(offset + Double(i) * 30), horizontalAccuracy: 5)
            }
        }
        let resolution = TrajectoryConflictResolver.resolve(TrajectoryBuilder.build(samples:
            samples("spatial", lat: 31, lon: 121, offset: 0)
            + samples("temporal", lat: 40, lon: 100, offset: 300)
            + samples("unrelated", lat: 10, lon: 20, offset: 900)))
        XCTAssertTrue(cache.save(resolution, dataRevision: 7))
        let query = PersistentTrajectoryCache.PhotoQuery(latitude: 31.0002, longitude: 121,
                                                         timestamp: base.addingTimeInterval(330))
        let selected = try XCTUnwrap(cache.loadForPhotoMatching(dataRevision: 7, queries: [query]))
        XCTAssertEqual(Set(selected.trajectories.map(\.sessionID)), ["spatial", "temporal"])
        let selectedIDs = Set(selected.trajectories.map(\.id))
        XCTAssertEqual(selected.points, resolution.points.filter { selectedIDs.contains($0.trajectoryID) })
        XCTAssertNil(cache.loadForPhotoMatching(dataRevision: 8, queries: [query]))
        let root = directory.appendingPathComponent("trajectory-resolution-v3")
        let manifestData = try Data(contentsOf: root.appendingPathComponent("manifest-v3.plist"))
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any])
        let chunks = try XCTUnwrap(manifest["chunks"] as? [[String: Any]])
        let irrelevantID = try XCTUnwrap(resolution.trajectories.first { $0.sessionID == "unrelated" }?.id)
        let fileName = try XCTUnwrap(chunks.first { $0["trajectoryID"] as? String == irrelevantID }?["fileName"] as? String)
        try FileManager.default.removeItem(at: root.appendingPathComponent("trajectory").appendingPathComponent(fileName))
        XCTAssertEqual(cache.loadForPhotoMatching(dataRevision: 7, queries: [query]), selected)
        XCTAssertNil(cache.load(dataRevision: 7))
    }

    func testPhotoRangeReadRetainsConflictDependenciesAndFallsBackForBroadRequests() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PersistentTrajectoryCache(fileURL: directory.appendingPathComponent("cache.bin"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func route(_ source: TrajectorySource, _ session: String, _ latitude: Double) -> Trajectory {
            TrajectoryBuilder.build(samples: (0..<5).map { i in
                TrajectorySample(id: "\(session)-\(i)", source: source,
                    sourceIdentifier: session, sessionID: session, routeID: session,
                    latitude: latitude + Double(i) * 0.0001, longitude: 121,
                    timestamp: base.addingTimeInterval(Double(i) * 30), horizontalAccuracy: 5)
            })[0]
        }
        let loser = route(.coreLocation, "loser", 31)
        let winner = route(.healthWorkout, "winner", 40)
        let irrelevant = route(.healthWorkout, "irrelevant", 10)
        // Persisted suppression metadata is authoritative even if its winner does
        // not intersect the photo's spatial query. Both identities must survive.
        let conflict = TrajectoryConflict(winnerTrajectoryID: winner.id,
            suppressedTrajectoryID: loser.id, startTime: base,
            endTime: base.addingTimeInterval(120), overlapRatio: 1,
            matchingPointRatio: 1, medianDistanceMeters: 0)
        let full = TrajectoryConflictResolver.materialize([loser, winner, irrelevant],
            conflicts: [conflict], comparedPairCount: 1)
        XCTAssertTrue(cache.save(full, dataRevision: 3))
        let query = PersistentTrajectoryCache.PhotoQuery(latitude: 31.0002, longitude: 121,
                                                         timestamp: base.addingTimeInterval(1_000))
        let local = try XCTUnwrap(cache.loadForPhotoMatching(dataRevision: 3, queries: [query]))
        XCTAssertEqual(Set(local.trajectories.map(\.id)), [loser.id, winner.id])
        XCTAssertEqual(local.points, full.points.filter { $0.trajectoryID != irrelevant.id })
        XCTAssertNil(cache.loadForPhotoMatching(dataRevision: 3, queries: Array(repeating: query, count: 65)))
        let invalidGPS = PersistentTrajectoryCache.PhotoQuery(latitude: .nan, longitude: .nan,
                                                              timestamp: base.addingTimeInterval(60))
        XCTAssertEqual(cache.loadForPhotoMatching(dataRevision: 3, queries: [invalidGPS])?.points, full.points)
    }

    func testPathCacheReusesOnlyMatchingGeometryCoordinateSpaceAndBoundsMemory() {
        let cache = RouteGeometryPathCache()
        var builds = 0
        func make() -> CGPath {
            builds += 1
            let path = CGMutablePath()
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: builds, y: builds))
            return path
        }
        let originalKey = RouteGeometryPathCache.Key(tolerance: 0, coordinateSpace: [0, 1])
        let original = cache.path(key: originalKey, build: make)
        XCTAssertTrue(cache.path(key: originalKey, build: make) === original)
        XCTAssertEqual(builds, 1)
        _ = cache.path(key: .init(tolerance: 0, coordinateSpace: [1, 1]), build: make)
        XCTAssertEqual(builds, 2)
        for i in 1...12 { _ = cache.path(key: .init(tolerance: UInt64(i), coordinateSpace: [0, 1]), build: make) }
        XCTAssertFalse(cache.path(key: originalKey, build: make) === original)
        XCTAssertEqual(builds, 15)
    }

    func testIncrementalConflictResolutionMatchesFullResolutionAfterEditAndDeletion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func samples(_ source: TrajectorySource, _ session: String, _ latitude: Double) -> [TrajectorySample] {
            (0..<5).map { i in
                TrajectorySample(id: "\(session)-\(i)", source: source,
                    sourceIdentifier: session, sessionID: session, routeID: session,
                    latitude: latitude + Double(i) * 0.0001, longitude: 121,
                    timestamp: base.addingTimeInterval(Double(i) * 30), horizontalAccuracy: 5)
            }
        }
        let old = TrajectoryConflictResolver.resolve(TrajectoryBuilder.build(samples:
            samples(.healthWorkout, "w1", 31) + samples(.coreLocation, "g1", 31)
            + samples(.healthWorkout, "w2", 32) + samples(.coreLocation, "g2", 32)))
        XCTAssertEqual(old.conflicts.count, 2)
        let changed = TrajectoryBuilder.build(samples: samples(.coreLocation, "g2", 33))
        let current = old.trajectories.filter { $0.sessionID != "g2" } + changed
        let full = TrajectoryConflictResolver.resolve(current)
        let incremental = TrajectoryConflictResolver.resolve(current,
            reusingConflicts: old.conflicts, changedTrajectoryIDs: Set(changed.map(\.id)))
        XCTAssertEqual(incremental.conflicts, full.conflicts)
        XCTAssertEqual(incremental.points, full.points)
        XCTAssertLessThan(incremental.comparedPairCount, full.comparedPairCount)
        let remaining = current.filter { $0.sessionID != "w1" }
        let deleted = TrajectoryConflictResolver.resolve(remaining,
            reusingConflicts: incremental.conflicts, changedTrajectoryIDs: [])
        XCTAssertEqual(deleted.points, TrajectoryConflictResolver.resolve(remaining).points)
        XCTAssertEqual(deleted.conflicts, TrajectoryConflictResolver.resolve(remaining).conflicts)
    }

    @MainActor
    func testGPSSessionAppendRebuildsExactSessionAndUnknownEditFallsBack() throws {
        let name = "GPSJournalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let container = try ModelContainer(for: FootprintPoint.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func insert(_ session: String, _ index: Int, _ offset: Double) {
            context.insert(FootprintPoint(draft: FootprintDraft(
                latitude: 31 + Double(index) * 0.0001, longitude: 121,
                timestamp: base.addingTimeInterval(offset + Double(index) * 30), source: "gps",
                sessionID: session, segmentID: "\(session)-segment", horizontalAccuracy: 5)))
        }
        for i in 0..<3 { insert("a", i, 0); insert("b", i, 86_400) }
        try context.save()
        let repository = TrajectoryRepository(container: container)
        let original = TrajectoryConflictResolver.resolve(try repository.load())
        let stale = StaleTrajectoryCacheSnapshot(trajectories: original.trajectories,
            dataRevision: 0, createdAt: base, conflicts: original.conflicts)
        insert("a", 3, 0)
        try context.save()
        DataRevisionStore.commit(.trajectory, reason: "gps", changedGPSSessions: ["a"], defaults: defaults, publish: false)
        let appended = try XCTUnwrap(repository.loadIncremental(from: stale, revisionDefaults: defaults))
        let expected = TrajectoryConflictResolver.resolve(try repository.load())
        XCTAssertEqual(appended.trajectories, expected.trajectories)
        XCTAssertEqual(appended.points, expected.points)
        XCTAssertEqual(DataRevisionStore.changedGPSSessions(after: 0, through: 1, defaults: defaults), ["a"])
        let b = try XCTUnwrap(context.fetch(FetchDescriptor<FootprintPoint>()).first { $0.sessionID == "b" })
        b.latitude += 0.01
        try context.save()
        DataRevisionStore.commit(.trajectory, reason: "unknown-edit", defaults: defaults, publish: false)
        XCTAssertNil(DataRevisionStore.changedGPSSessions(after: 0, through: 2, defaults: defaults))
        let refreshed = try XCTUnwrap(repository.loadIncremental(from: stale, revisionDefaults: defaults))
        XCTAssertEqual(refreshed.points, TrajectoryConflictResolver.resolve(try repository.load()).points)
    }

    @MainActor
    func testBackgroundReviewPlansAndRegionIndexPreserveSelectionAndOrder() async throws {
        let container = try ModelContainer(for: PhotoRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        for i in 0..<12 {
            let photo = PhotoRecord(localIdentifier: "photo-\(i)", latitude: Double(i), longitude: 100,
                                    timestamp: Date(timeIntervalSince1970: Double(12 - i)))
            photo.countryName = "Country"
            photo.cityName = i.isMultiple(of: 2) ? "Even" : "Odd"
            context.insert(photo)
        }
        try context.save()
        let loaded = try await Task.detached {
            try ReviewSessionLoader.load(container: container, filter: .all, history: [:],
                excludeIDs: ["photo-0", "photo-1"], recentInterval: nil, groupSize: 3, now: 100)
        }.value
        XCTAssertEqual(loaded.count, 3)
        let ids = loaded.flatMap(\.photoIDs)
        XCTAssertEqual(ids.count, 9)
        XCTAssertEqual(Set(ids).count, 9)
        XCTAssertFalse(ids.contains("photo-0"))
        XCTAssertFalse(ids.contains("photo-1"))
        let prepared = try await Task.detached {
            let background = ModelContext(container)
            return try PhotoRegionIndex.build(records: background.fetch(FetchDescriptor<PhotoRecord>()), hidden: ["photo-0"])
        }.value
        PhotoStore.invalidateIndex()
        PhotoStore.installRegionIndex(prepared, container: container, revision: DataRevisionStore.snapshot().photo)
        XCTAssertEqual(PhotoStore.photos(level: RegionLevel.city, regionName: "Even", in: context).map(\.localIdentifier),
                       ["photo-10", "photo-8", "photo-6", "photo-4", "photo-2"])
        let region = try XCTUnwrap(PhotoStore.regions(level: RegionLevel.country, in: context).first)
        XCTAssertEqual(region.count, 11)
        XCTAssertEqual(region.lat, 6, accuracy: 0.000001)
        XCTAssertEqual(PhotoStore.records(ids: ["photo-4", "missing", "photo-2"], in: context).map(\.localIdentifier),
                       ["photo-4", "photo-2"])
        PhotoStore.invalidateIndex()
    }
}
