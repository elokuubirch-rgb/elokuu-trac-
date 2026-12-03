import XCTest
import SwiftData
import MapKit
@testable import LifeFootprints

/// Explicit Release-only comparative benchmark. Fixtures and preparation are not timed.
@MainActor
final class PerformanceComparisonTests: XCTestCase {
    private func enabled() throws {
        guard ProcessInfo.processInfo.environment["FP_RUN_PERF_COMPARISON"] == "1" else {
            throw XCTSkip("Run the TracePerformanceComparison scheme explicitly")
        }
    }

    private func compare<T>(_ name: String, units: Int, before: () throws -> T,
                            after: () throws -> T, consume: (T) -> Int) throws {
        var old: [Double] = [], new: [Double] = []
        var checksum = 0
        func run(_ operation: () throws -> T) throws -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try operation()
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            checksum &+= consume(result)
            return elapsed
        }
        _ = try run(before); _ = try run(after)
        for iteration in 0..<9 {
            if iteration.isMultiple(of: 2) {
                old.append(try run(before)); new.append(try run(after))
            } else {
                new.append(try run(after)); old.append(try run(before))
            }
        }
        let baseline = old.sorted()[old.count / 2], candidate = new.sorted()[new.count / 2]
        let row: [String: Any] = ["scenario": name, "units": units,
            "beforeMedianMs": baseline, "afterMedianMs": candidate,
            "reductionPercent": (baseline - candidate) / baseline * 100,
            "speedup": baseline / candidate, "beforeSamplesMs": old,
            "afterSamplesMs": new, "checksum": checksum]
        let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        print("PERF_COMPARISON \(String(decoding: data, as: UTF8.self))")
    }

    func testRouteBoundsPreparationComparison() throws {
        try enabled()
        let routes = (0..<100).map { route in
            ZoomAwareRouteGeometry(coordinates: (0..<2_000).map { index in
                CLLocationCoordinate2D(latitude: 31 + Double(route) * 0.01 + Double(index) * 0.00001,
                                       longitude: 121 + Double(index) * 0.00001)
            })
        }
        func legacyBounds(_ geometry: ZoomAwareRouteGeometry) -> MKMapRect {
            guard let first = geometry.rawPoints.first else { return .null }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for point in geometry.rawPoints.dropFirst() {
                minX = min(minX, point.x); maxX = max(maxX, point.x)
                minY = min(minY, point.y); maxY = max(maxY, point.y)
            }
            return MKMapRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
        }
        for route in routes { XCTAssertTrue(MKMapRectEqualToRect(legacyBounds(route), route.boundingMapRect)) }
        try compare("routeBoundsCommit", units: 200_000,
            before: { routes.map(legacyBounds) }, after: { routes.map(\.boundingMapRect) },
            consume: { Int($0.reduce(0) { $0 + $1.width }) })
    }

    func testColdPhotoGroupComparison() throws {
        try enabled()
        let container = try ModelContainer(for: PhotoRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        for i in 0..<10_000 {
            let photo = PhotoRecord(localIdentifier: "benchmark-\(i)", latitude: 31, longitude: 121,
                                    timestamp: Date(timeIntervalSince1970: Double(i)))
            photo.countryName = "Country"
            photo.provinceName = "Province-\(i % 10)"
            photo.cityName = "City-\(i % 100)"
            photo.districtName = "District-\(i % 1_000)"
            writer.insert(photo)
        }
        try writer.save()
        let requested = (0..<20).map { "benchmark-\($0 * 431)" }
        func legacy() throws -> [String] {
            let context = ModelContext(container)
            let all = try context.fetch(FetchDescriptor<PhotoRecord>())
            let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.localIdentifier, $0) })
            var aggregate = 0.0
            for level in [RegionLevel.country, RegionLevel.province, RegionLevel.city, RegionLevel.district] {
                var groups: [String: [PhotoRecord]] = [:]
                for record in all {
                    if let name = record.regionName(at: level) { groups[name, default: []].append(record) }
                }
                let sorted = groups.mapValues { $0.sorted { $0.timestamp < $1.timestamp } }
                let regions = sorted.map { name, photos in
                    (name, photos.count, photos.reduce(0) { $0 + $1.latitude } / Double(photos.count),
                     photos.reduce(0) { $0 + $1.longitude } / Double(photos.count))
                }.sorted { $0.1 > $1.1 }
                aggregate += regions.reduce(0) { $0 + $1.2 + $1.3 }
            }
            XCTAssertGreaterThan(aggregate, 0)
            return requested.compactMap { byID[$0]?.localIdentifier }
        }
        func current() -> [String] {
            PhotoStore.recordsInBackground(ids: requested, in: ModelContext(container)).map(\.localIdentifier)
        }
        XCTAssertEqual(try legacy(), current())
        try compare("coldPhotoGroup20", units: 10_000, before: legacy, after: current, consume: { $0.count })
    }

    func testGPSSessionAppendComparison() throws {
        try enabled()
        let container = try ModelContainer(for: FootprintPoint.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func insert(_ session: Int, _ point: Int) {
            writer.insert(FootprintPoint(draft: FootprintDraft(
                latitude: 31 + Double(session) * 0.01 + Double(point) * 0.000001, longitude: 121,
                timestamp: base.addingTimeInterval(Double(session * 86_400 + point)), source: "gps",
                sessionID: "session-\(session)", segmentID: "segment-\(session)", horizontalAccuracy: 5)))
        }
        for session in 0..<50 {
            for point in 0..<1_000 { insert(session, point) }
        }
        try writer.save()
        let repository = TrajectoryRepository(container: container)
        let original = TrajectoryConflictResolver.resolve(try repository.load())
        let stale = StaleTrajectoryCacheSnapshot(trajectories: original.trajectories,
            dataRevision: 0, createdAt: Date(), conflicts: original.conflicts)
        for point in 1_000..<1_010 { insert(49, point) }
        try writer.save()
        let name = "PerformanceComparison.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        DataRevisionStore.commit(.trajectory, reason: "benchmark", changedGPSSessions: ["session-49"],
                                 defaults: defaults, publish: false)
        func legacy() throws -> TrajectoryResolution { TrajectoryConflictResolver.resolve(try repository.load()) }
        func current() throws -> TrajectoryResolution {
            try XCTUnwrap(repository.loadIncremental(from: stale, revisionDefaults: defaults))
        }
        XCTAssertEqual(try legacy().points, try current().points)
        try compare("gpsAppend10", units: 50_010, before: legacy, after: current, consume: { $0.points.count })
    }

    func testPhotoCacheRangeComparison() throws {
        try enabled()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PersistentTrajectoryCache(fileURL: directory.appendingPathComponent("cache.bin"))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var samples: [TrajectorySample] = []
        for session in 0..<200 {
            for point in 0..<1_000 {
                samples.append(TrajectorySample(id: "\(session)-\(point)", source: .healthWorkout,
                    sourceIdentifier: "\(session)", sessionID: "\(session)", routeID: "\(session)",
                    latitude: 20 + Double(session) * 0.1 + Double(point) * 0.000001, longitude: 121,
                    timestamp: base.addingTimeInterval(Double(session * 86_400 + point)), horizontalAccuracy: 5))
            }
        }
        let original = TrajectoryConflictResolver.resolve(TrajectoryBuilder.build(samples: samples))
        XCTAssertTrue(cache.save(original, dataRevision: 1))
        let query = PersistentTrajectoryCache.PhotoQuery(latitude: 20.0005, longitude: 121,
                                                         timestamp: base.addingTimeInterval(500))
        func legacy() throws -> TrajectoryResolution { try XCTUnwrap(cache.load(dataRevision: 1)) }
        func current() throws -> TrajectoryResolution {
            try XCTUnwrap(cache.loadForPhotoMatching(dataRevision: 1, queries: [query]))
        }
        let selected = try current()
        XCTAssertEqual(selected.trajectories.count, 1)
        XCTAssertEqual(selected.points, original.points.filter { $0.sessionID == "0" })
        try compare("photoCacheRead1", units: 200_000, before: legacy, after: current, consume: { $0.points.count })
    }
}
