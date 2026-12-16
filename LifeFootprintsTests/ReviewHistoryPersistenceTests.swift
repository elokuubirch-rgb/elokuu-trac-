import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor final class ReviewHistoryPersistenceTests: XCTestCase {
    private func fixture() throws -> (ModelContainer, UserDefaults, String) {
        let suite = "review-history-\(UUID().uuidString)"
        return (try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true)),
                try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    func testQueuedReviewsAreFlushedInOneBatchWithCounts() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        ReviewHistoryStore.configure(container: container, defaults: defaults)
        defer { ReviewHistoryStore.configure(container: nil) }
        XCTAssertTrue(ReviewHistoryStore.recordReviewed(photoIDs: ["a"], at: Date(timeIntervalSince1970: 10)))
        XCTAssertTrue(ReviewHistoryStore.recordReviewed(photoIDs: ["a", "b"], at: Date(timeIntervalSince1970: 20)))
        XCTAssertTrue(ReviewHistoryStore.flushNow())
        let history = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
        XCTAssertEqual(history["a"], ReviewHistoryEntry(lastReviewedAt: 20, reviewCount: 2))
        XCTAssertEqual(history["b"], ReviewHistoryEntry(lastReviewedAt: 20, reviewCount: 1))
    }

    func testQueuedHistoryCannotBeFlushedAcrossReset() async throws {
        let (container, defaults, suite) = try fixture()
        ReviewHistoryStore.configure(container: container, defaults: defaults)
        defer {
            ReviewHistoryStore.configure(container: nil)
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(ReviewHistoryStore.recordReviewed(photoIDs: ["queued"], at: Date()))
        let gate = LocalImportCoordinator.shared
        let token = try gate.beginReset()
        defer { gate.finishReset(token) }
        await gate.waitForActiveWrites()
        await ReviewHistoryStore.flushInBackground()
        XCTAssertFalse(ReviewHistoryStore.flushNow())
        XCTAssertTrue(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults).isEmpty)
        ReviewHistoryStore.reset()
    }

    func testLegacyMigrationRetainsCountsAndRunsOnceAcrossNewContexts() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = ["available": ReviewHistoryEntry(lastReviewedAt: 123, reviewCount: 7),
                       "no-longer-visible": ReviewHistoryEntry(lastReviewedAt: 99, reviewCount: 2)]
        defaults.set(try JSONEncoder().encode(history), forKey: ReviewHistoryPersistence.legacyKey)
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults), history)
        try ReviewHistoryPersistence.record(photoIDs: ["available", "available"],
            at: Date(timeIntervalSince1970: 200), in: container, defaults: defaults)
        let after = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
        XCTAssertEqual(after["available"], ReviewHistoryEntry(lastReviewedAt: 200, reviewCount: 8))
        XCTAssertEqual(after["no-longer-visible"], history["no-longer-visible"])
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()), 1)
        defaults.set(try JSONEncoder().encode(["available": ReviewHistoryEntry(reviewCount: 900)]),
                     forKey: ReviewHistoryPersistence.legacyKey)
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults), after)
    }

    func testInvalidMigrationPreservesSourceAndRetriesAfterRepair() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let damaged = Data("broken-history".utf8)
        defaults.set(damaged, forKey: ReviewHistoryPersistence.legacyKey)
        XCTAssertThrowsError(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults))
        XCTAssertEqual(defaults.data(forKey: ReviewHistoryPersistence.legacyKey), damaged)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<ReviewHistoryRecord>()), 0)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()), 0)
        let repaired = ["photo": ReviewHistoryEntry(lastReviewedAt: 100, reviewCount: 4)]
        defaults.set(try JSONEncoder().encode(repaired), forKey: ReviewHistoryPersistence.legacyKey)
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults), repaired)
    }

    func testMigrationMergesExistingRowsWithoutAddingLegacyCounts() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let context = ModelContext(container)
        context.insert(ReviewHistoryRecord(localIdentifier: "photo", lastReviewedAt: 300, reviewCount: 8))
        try context.save()
        defaults.set(try JSONEncoder().encode(["photo": ReviewHistoryEntry(lastReviewedAt: 200, reviewCount: 4)]),
                     forKey: ReviewHistoryPersistence.legacyKey)
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults),
                       ["photo": ReviewHistoryEntry(lastReviewedAt: 300, reviewCount: 8)])
    }

    func testEmptyRestoredHistoryNeverReimportsOldPreferences() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(["old": ReviewHistoryEntry(reviewCount: 4)]),
                     forKey: ReviewHistoryPersistence.legacyKey)
        let context = ModelContext(container)
        try ReviewHistoryPersistence.replace([:], in: context)
        try context.save()
        XCTAssertTrue(try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults).isEmpty)
    }

    func testFailedSaveDoesNotCompleteMigrationAndWritableRetryKeepsCounts() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("review-save-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "review-save-retry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.store")
        try autoreleasepool {
            let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
            try ModelContext(container).save()
        }
        let source = try JSONEncoder().encode(["photo": ReviewHistoryEntry(reviewCount: 7)])
        defaults.set(source, forKey: ReviewHistoryPersistence.legacyKey)
        try autoreleasepool {
            let readonly = try TraceModelContainer.make(configuration: ModelConfiguration(url: url, allowsSave: false))
            XCTAssertThrowsError(try ReviewHistoryPersistence.snapshot(in: readonly, defaults: defaults))
            XCTAssertEqual(try ModelContext(readonly).fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()), 0)
        }
        XCTAssertEqual(defaults.data(forKey: ReviewHistoryPersistence.legacyKey), source)
        let writable = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        try ReviewHistoryPersistence.record(photoIDs: ["photo"], at: Date(timeIntervalSince1970: 100),
                                            in: writable, defaults: defaults)
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: writable, defaults: defaults),
                       ["photo": ReviewHistoryEntry(lastReviewedAt: 100, reviewCount: 8)])
    }

    func testResetSaveRetainsEmptyCheckpointAgainstInFlightLegacySnapshots() throws {
        let (container, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(["legacy": ReviewHistoryEntry(reviewCount: 7)]),
                     forKey: ReviewHistoryPersistence.legacyKey)
        _ = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
        let context = ModelContext(container)
        let started = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let result = HistorySnapshotResult()
        try ReviewHistoryPersistence.reset(in: context) {
            DispatchQueue.global().async {
                started.signal()
                result.value = Result { try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults) }
                completed.signal()
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(completed.wait(timeout: .now() + 0.02), .timedOut,
                           "A migration-capable snapshot must wait for the reset save")
        }
        XCTAssertEqual(completed.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(try XCTUnwrap(result.value).get().isEmpty)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()), 1)
    }

    func testVersionThreeStoreMigratesAndReopensWithHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("review-v4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "review-v4-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("v3.store")
        try autoreleasepool {
            let old = try ModelContainer(for: Schema(versionedSchema: TraceSchemaV3.self),
                                         configurations: [ModelConfiguration(url: url)])
            let context = ModelContext(old)
            context.insert(PhotoRecord(localIdentifier: "fact", latitude: 0, longitude: 0,
                                       timestamp: Date(timeIntervalSince1970: 123), hasLocation: false))
            try context.save()
        }
        defaults.set(try JSONEncoder().encode(["fact": ReviewHistoryEntry(reviewCount: 5)]),
                     forKey: ReviewHistoryPersistence.legacyKey)
        try autoreleasepool {
            let current = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
            try ReviewHistoryPersistence.record(photoIDs: ["fact"], at: Date(timeIntervalSince1970: 456),
                                                in: current, defaults: defaults)
        }
        let reopened = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        XCTAssertEqual(try ReviewHistoryPersistence.snapshot(in: reopened, defaults: defaults),
                       ["fact": ReviewHistoryEntry(lastReviewedAt: 456, reviewCount: 6)])
        XCTAssertEqual(try ModelContext(reopened).fetchCount(FetchDescriptor<PhotoRecord>()), 1)
    }
}

private final class HistorySnapshotResult: @unchecked Sendable {
    var value: Result<[String: ReviewHistoryEntry], Error>?
}
