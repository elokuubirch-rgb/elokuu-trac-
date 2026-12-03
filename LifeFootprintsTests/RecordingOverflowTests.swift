import XCTest
import SwiftData
import SQLite3
@testable import LifeFootprints

private final class ReceiptAvailability: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ value: Bool) { lock.withLock { self.value = value } }
    func isReady() -> Bool { lock.withLock { value } }
}

@MainActor final class RecordingOverflowTests: XCTestCase {
    private func samples(_ count: Int) -> [RawLocationSample] {
        let start = Date().addingTimeInterval(-300)
        return (0..<count).map { index in
            .init(latitude: 31, longitude: 121 + Double(index) * 4 / 95000,
                timestamp: start.addingTimeInterval(Double(index) * 0.2), speed: 20,
                horizontalAccuracy: 5, source: .standard, sampleID: UUID())
        }
    }
    private func settle(_ engine: RecordingRecoveryCoordinator, journal: LocationJournal) async throws {
        try await engine.recover(); engine.flush(); try await engine.recover()
        let deadline = ContinuousClock.now + .seconds(5)
        while try !journal.pendingDrafts().isEmpty {
            guard ContinuousClock.now < deadline else { XCTFail("Outbox did not settle"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func test1024SamplesCommitBeforeOverflowReturnsAndReplayWithoutDuplicates() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        let values = samples(1024)
        let start = ContinuousClock.now
        let result = engine.ingest(values)
        let duration = start.duration(to: .now)
        print("[ReceiptTiming] 1024 sample synchronous commit: \(duration)")
        XCTAssertEqual(result.durableSamples, 1024); XCTAssertEqual(result.refusedSamples, 0)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 2000).count, 1024)
        try await settle(engine, journal: journal)
        let saved = try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>())
        engine.ingest(values); try await settle(engine, journal: journal)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 2000).count, 1024)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), saved)
        await writer.discardPendingAndWait()
    }
    func testUnavailableStorageRetainsBoundedRetryAndReportsUnreceivedRemainder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ready = ReceiptAvailability()
        let writer = TrackPointBatchWriter()
        let engine = RecordingRecoveryCoordinator(writer: writer) {
            guard ready.isReady() else { throw NSError(domain: "unavailable", code: 1) }
            return try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        }
        let result = engine.ingest(samples(300))
        XCTAssertEqual(result.durableSamples, 0)
        XCTAssertEqual(result.queuedSamples, 256)
        XCTAssertEqual(result.refusedSamples, 44)
        let health = try await engine.healthSnapshot()
        XCTAssertEqual(health.queueHighWater, 256)
        ready.set(true)
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        writer.configure(container: container)
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        try await settle(engine, journal: journal)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 1000).count, 256)
        await writer.discardPendingAndWait()
    }
    func testFailedSecondChunkRetainsOnlyUncommittedTailAndRecoversOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overflow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(journal.url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let trigger = "CREATE TRIGGER fail_second_chunk BEFORE INSERT ON raw_sample WHEN (SELECT COUNT(*) FROM raw_sample)>=128 BEGIN SELECT RAISE(ABORT,'synthetic chunk failure'); END"
        XCTAssertEqual(sqlite3_exec(db, trigger, nil, nil, nil), SQLITE_OK)
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        let result = engine.ingest(samples(300))
        XCTAssertEqual(result.durableSamples, 128)
        XCTAssertEqual(result.queuedSamples, 172)
        XCTAssertEqual(result.refusedSamples, 0)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_second_chunk", nil, nil, nil), SQLITE_OK)
        try await settle(engine, journal: journal)
        let raw = try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 1000)
        XCTAssertEqual(raw.count, 300)
        XCTAssertEqual(Set(raw.compactMap { $0.envelope.sample.sampleID }).count, 300)
        await writer.discardPendingAndWait()
    }
}
