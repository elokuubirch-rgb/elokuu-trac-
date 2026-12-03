import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class SchemaMigrationTests: XCTestCase {
    func testUnversionedFiveModelStoreKeepsFactHashesAcrossVersionedMigration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("five-model-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.store")
        let suite = "five-model-migration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let before = try seedFiveModelStore(url, directory: directory, defaults: defaults)
        let migrated = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let after = try TraceBackupValidation.validate(
            TraceBackupService.create(from: migrated, defaults: defaults, directory: directory))
        XCTAssertEqual(Array(before.sections.prefix(5)), Array(after.sections.prefix(5)))
        XCTAssertEqual(after.schemaVersion, 4)
        XCTAssertEqual(after.sections.suffix(3).map(\.recordCount), [0, 0, 0])
    }

    private func seedFiveModelStore(_ url: URL, directory: URL,
                                   defaults: UserDefaults) throws -> TraceBackupManifest {
        let container = try ModelContainer(for: FootprintPoint.self, PhotoRecord.self,
            WorkoutRecord.self, WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        context.insert(FootprintPoint(draft: .init(latitude: 31, longitude: 121,
            timestamp: time, source: "gps", sessionID: "session", segmentID: "segment",
            horizontalAccuracy: 5, captureID: UUID().uuidString, receivedAt: time,
            captureChannelRaw: "standard", observedSpeed: 1.5, verticalAccuracy: 3,
            processingVersion: "location-pipeline-v2", processingConfidence: 0.8)))
        context.insert(PhotoRecord(localIdentifier: "test-photo", latitude: 31,
            longitude: 121, timestamp: time, altitude: 3, hasLocation: true))
        context.insert(WorkoutRecord(healthKitUUID: "test-workout", workoutType: "walking",
            startDate: time, endDate: time.addingTimeInterval(60), duration: 60,
            distanceMeters: 80, caloriesKCal: 6, elevationGain: 3, routeAvailable: true))
        context.insert(WorkoutRouteRecord(routeID: "test-route", workoutID: "test-workout"))
        context.insert(WorkoutRoutePoint(workoutID: "test-workout", latitude: 31,
            longitude: 121, altitude: 3, timestamp: time, routeID: "test-route",
            segmentIndex: 0, pointIndex: 0, horizontalAccuracy: 5))
        try context.save()
        return try TraceBackupValidation.validate(
            TraceBackupService.create(from: container, defaults: defaults, directory: directory))
    }

    func testBaselineStoreOpensWithCurrentModelsWithoutLosingRecords() throws {
        let bundle = Bundle(for: Self.self)
        let fixture = try XCTUnwrap(bundle.url(forResource: "LegacyBaseline", withExtension: "store"))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workingStore = directory.appendingPathComponent("migration.store")
        try FileManager.default.copyItem(at: fixture, to: workingStore)

        let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: workingStore))
        let context = ModelContext(container)
        let points = try context.fetch(FetchDescriptor<FootprintPoint>())
        let photos = try context.fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points.first?.sourceRaw, "gps")
        XCTAssertEqual(points.first?.latitude, 31.23)
        XCTAssertEqual(points.first?.timestamp.timeIntervalSince1970, 1_600_000_000)
        XCTAssertNil(points.first?.receivedAt)
        XCTAssertNil(points.first?.captureChannelRaw)
        XCTAssertNil(points.first?.observedSpeed)
        XCTAssertNil(points.first?.verticalAccuracy)
        XCTAssertNil(points.first?.processingVersion)
        XCTAssertNil(points.first?.processingConfidence)
        XCTAssertEqual(photos.count, 1)
        XCTAssertEqual(photos.first?.localIdentifier, "legacy-located-photo")
        XCTAssertEqual(photos.first?.latitude, 31.24)
        XCTAssertTrue(photos.first?.hasLocation == true)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkoutRecord>()), 0)
    }
}
