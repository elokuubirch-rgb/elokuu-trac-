import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class InstalledSchemaCompatibilityTests: XCTestCase {
    func testInstalledVersionFiveStoreOpensWithoutDroppingHistoricalRecords() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("installed-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("v5.store")
        let suite = "installed-schema-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try seedInstalledStore(at: url)

        // Exercise the same startup entry as the real app, not just the schema API.
        let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: url),
                                                  defaults: defaults)
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<FootprintPoint>()), 1)
        let point = try XCTUnwrap(context.fetch(FetchDescriptor<FootprintPoint>()).first)
        XCTAssertEqual(point.captureID, "75F3E4A0-739A-4D80-845B-A8CBC9009A10")
        let history = try XCTUnwrap(context.fetch(FetchDescriptor<ReviewHistoryRecord>()).first)
        XCTAssertEqual(history.localIdentifier, "synthetic-photo")
        XCTAssertEqual(history.lastReviewedAt, 1_800_000_000)
        XCTAssertEqual(history.reviewCount, 7)
        let checkpoint = try XCTUnwrap(
            context.fetch(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()).first)
        XCTAssertEqual(checkpoint.key, "synthetic-checkpoint")
        let record = try XCTUnwrap(context.fetch(FetchDescriptor<DayUserRecord>()).first)
        XCTAssertEqual(record.recordID, "synthetic-day-record")
        XCTAssertEqual(record.payload, Data("retained-opaque-fixture".utf8))
        XCTAssertEqual(record.start.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(record.end.timeIntervalSince1970, 1_800_000_060)
        XCTAssertEqual(record.createdAt.timeIntervalSince1970, 1_800_000_100)
    }

    private func seedInstalledStore(at url: URL) throws {
        let container = try ModelContainer(for: Schema(versionedSchema: InstalledSchemaV5.self),
                                           configurations: [ModelConfiguration(url: url)])
        let context = ModelContext(container)
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        context.insert(FootprintPoint(draft: .init(latitude: 31, longitude: 121,
            timestamp: time, source: "gps", captureID: "75F3E4A0-739A-4D80-845B-A8CBC9009A10")))
        context.insert(ReviewHistoryRecord(localIdentifier: "synthetic-photo",
                                          lastReviewedAt: time.timeIntervalSince1970, reviewCount: 7))
        context.insert(ReviewHistoryMigrationCheckpoint(key: "synthetic-checkpoint", completedAt: time))
        context.insert(DayUserRecord(recordID: "synthetic-day-record", start: time,
            end: time.addingTimeInterval(60), createdAt: time.addingTimeInterval(100),
            payload: Data("retained-opaque-fixture".utf8)))
        try context.save()
    }

    func testArchiveAndRestoreRetainInstalledHistoryAndDayRecords() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retained-record-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "retained-record-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let value = DayRecordValue(id: "43DAC9DA-92DF-4F40-9E5A-8F40C7D159B4",
            start: time, end: time.addingTimeInterval(60), createdAt: time,
            content: .systemVisit(.init(latitude: 31, longitude: 121, accuracy: 5,
                                       arrival: time, departure: time.addingTimeInterval(60))))
        context.insert(try DayUserRecord(value))
        context.insert(ReviewHistoryRecord(localIdentifier: "synthetic-photo",
                                          lastReviewedAt: time.timeIntervalSince1970, reviewCount: 7))
        context.insert(ReviewHistoryMigrationCheckpoint(completedAt: time))
        try context.save()
        let archive = try TraceBackupService.create(from: container, defaults: defaults, directory: directory)
        let prepared = try TraceRestorePreparation.prepare(archive, in: directory)
        XCTAssertEqual(prepared.manifest.schemaVersion, 4)
        let restored = ModelContext(prepared.container)
        XCTAssertEqual(try restored.fetch(FetchDescriptor<DayUserRecord>()).first?.value(), value)
        let history = try XCTUnwrap(restored.fetch(FetchDescriptor<ReviewHistoryRecord>()).first)
        XCTAssertEqual(history.localIdentifier, "synthetic-photo")
        XCTAssertEqual(history.reviewCount, 7)
        XCTAssertEqual(history.lastReviewedAt, time.timeIntervalSince1970)
    }
}

// Snapshot of the schema in the most recently installed worktree build.
private enum InstalledSchemaV5: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(5, 0, 0) }
    static var models: [any PersistentModel.Type] {
        TraceSchemaV3.models + [ReviewHistoryRecord.self,
                               ReviewHistoryMigrationCheckpoint.self, DayUserRecord.self]
    }
}
