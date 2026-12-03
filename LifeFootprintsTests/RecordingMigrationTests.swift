import XCTest
import SwiftData
@testable import LifeFootprints

// Matches the previous shipping FootprintPoint fields and entity name. No
// recording relationship exists in this legacy schema.
private enum LegacyRecordingSchema {
    @Model final class FootprintPoint {
        var latitude: Double
        var longitude: Double
        var timestamp: Date
        var sourceRaw: String
        var trajectoryID: String?
        var sessionID: String?
        var segmentID: String?
        var altitude: Double?
        var horizontalAccuracy: Double?
        var speed: Double?
        var course: Double?
        var rawLatitude: Double?
        var rawLongitude: Double?
        var sourceCoordinateSystemRaw: String?
        var coordinateTransformVersion: Int?
        init() {
            latitude = 31.2; longitude = 121.4
            timestamp = Date(timeIntervalSince1970: 1_700_000_000)
            sourceRaw = "gps"; sessionID = "legacy-session"; segmentID = "legacy-segment"
            altitude = 12; horizontalAccuracy = 5; speed = 1.2
            sourceCoordinateSystemRaw = "wgs84"
        }
    }
}

@MainActor
final class RecordingMigrationTests: XCTestCase {
    private func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("migration-\(UUID())", isDirectory: true)
            .appendingPathComponent("model.store")
    }

    func testLegacyOnDiskStoreMigratesWithPointsAndSegmentsIntact() async throws {
        let url = url()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try autoreleasepool {
            let schema = Schema([LegacyRecordingSchema.FootprintPoint.self, PhotoRecord.self,
                WorkoutRecord.self, WorkoutRouteRecord.self, WorkoutRoutePoint.self])
            let old = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(old)
            context.insert(LegacyRecordingSchema.FootprintPoint())
            try context.save()
        }
        let schema = Schema([FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
                             WorkoutRouteRecord.self, WorkoutRoutePoint.self])
        let migrated = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let context = ModelContext(migrated)
        let legacy = try XCTUnwrap(context.fetch(FetchDescriptor<FootprintPoint>()).first)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FootprintPoint>()), 1)
        XCTAssertEqual(legacy.latitude, 31.2)
        XCTAssertEqual(legacy.longitude, 121.4)
        XCTAssertEqual(legacy.sessionID, "legacy-session")
        XCTAssertEqual(legacy.segmentID, "legacy-segment")
        XCTAssertEqual(legacy.altitude, 12)
        XCTAssertNil(legacy.recordingReceipt)
        var draft = FootprintDraft(latitude: 31.3, longitude: 121.5, timestamp: Date(), source: "gps")
        draft.recordingReceiptKey = "\(UUID())/\(UUID())/v1"
        let first = await FootprintStore.persistTrackBatch([draft], container: migrated)
        let repeated = await FootprintStore.persistTrackBatch([draft, draft], container: migrated)
        XCTAssertTrue(first && repeated)
        XCTAssertEqual(try ModelContext(migrated).fetchCount(FetchDescriptor<FootprintPoint>()), 2)
        XCTAssertEqual(try ModelContext(migrated).fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 1)
    }

    func testOnDiskReceiptSurvivesNewContainerAndCascadeDeletion() async throws {
        let url = url()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let schema = Schema([FootprintPoint.self])
        let original = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        var draft = FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(), source: "gps")
        draft.recordingReceiptKey = "\(UUID())/\(UUID())/v1"
        let first = await FootprintStore.persistTrackBatch([draft], container: original)
        XCTAssertTrue(first)
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
        let repeated = await FootprintStore.persistTrackBatch([draft], container: reopened)
        XCTAssertTrue(repeated)
        let context = ModelContext(reopened)
        let saved = try context.fetch(FetchDescriptor<FootprintPoint>())
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 1)
        context.delete(try XCTUnwrap(saved.first))
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 0)
    }
}
