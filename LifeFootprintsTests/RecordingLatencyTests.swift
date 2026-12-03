import XCTest
import SwiftData
import UIKit
@testable import LifeFootprints

@MainActor private final class PendingSaveProvider: BackgroundTaskProviding {
    var expiration: (@MainActor @Sendable () -> Void)?
    var endCount = 0
    func beginBackgroundTask(withName taskName: String?, expirationHandler handler: (@MainActor @Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
        expiration = handler
        return UIBackgroundTaskIdentifier(rawValue: 43)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) { endCount += 1 }
}

@MainActor final class RecordingLatencyTests: XCTestCase {
    func testDurablePendingCorrectionKeepsFiniteExecutionUntilTailSettles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pending-save-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        let provider = PendingSaveProvider()
        let lease = BackgroundExecutionLease(name: "received-location", provider: provider)
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: Date(), horizontalAccuracy: 5, source: .standard)
        engine.ingest([sample], lease: lease)
        try await engine.recover()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: journal.state().epoch).count, 1)
        let pending = try await engine.healthSnapshot().pendingWindow
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(provider.endCount, 0, "Already received tail must not lose its finite execution assertion before correction finalization")
        engine.flush(); try await engine.recover()
        let deadline = ContinuousClock.now + .seconds(2)
        while try (provider.endCount == 0 || journal.pendingDrafts().isEmpty == false), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(provider.endCount, 1)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), 1)
        await writer.discardPendingAndWait()
    }
    private func setup() throws -> (URL, LocationJournal, ModelContainer, TrackPointBatchWriter, RecordingRecoveryCoordinator) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pending-save-" + UUID().uuidString)
        let journal = try LocationJournal(url: folder.appendingPathComponent("journal.sqlite"))
        let container = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = TrackPointBatchWriter(); writer.configure(container: container)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
        return (folder, journal, container, writer, engine)
    }
    private func waitSaved(_ journal: LocationJournal, container: ModelContainer) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()) == 0 || !journal.pendingDrafts().isEmpty {
            guard ContinuousClock.now < deadline else { XCTFail("Pending tail did not save"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private func sample() -> RawLocationSample {
        .init(latitude: 31, longitude: 121, timestamp: Date(), horizontalAccuracy: 5, source: .standard)
    }
    func testPendingDeadlineSavesWithoutAnotherLocationAndReleasesLease() async throws {
        let (folder, journal, container, writer, engine) = try setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        var configuration = LocationFilterConfiguration(); configuration.postFilter.maximumPendingDuration = 0.05
        let provider = PendingSaveProvider()
        engine.ingest([sample()], configuration: configuration,
            lease: BackgroundExecutionLease(name: "tail", provider: provider))
        try await engine.recover()
        XCTAssertEqual(provider.endCount, 0)
        try await waitSaved(journal, container: container)
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(provider.endCount, 1)
        await writer.discardPendingAndWait()
    }
    func testExpirationFlushesDurableTailAndCannotRunTwice() async throws {
        let (folder, journal, container, writer, engine) = try setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = PendingSaveProvider()
        var expirations = 0
        let lease = BackgroundExecutionLease(name: "tail", provider: provider, onExpiration: {
            expirations += 1
            engine.flush()
        })
        engine.ingest([sample()], lease: lease)
        try await engine.recover()
        provider.expiration?(); provider.expiration?()
        try await engine.recover()
        try await waitSaved(journal, container: container)
        XCTAssertEqual(expirations, 1)
        XCTAssertEqual(provider.endCount, 1)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), 1)
        await writer.discardPendingAndWait()
    }
    func testResetReleasesPendingLeaseAndOldPointCannotReturn() async throws {
        let (folder, journal, container, writer, engine) = try setup()
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = PendingSaveProvider()
        engine.ingest([sample()], lease: BackgroundExecutionLease(name: "tail", provider: provider))
        try await engine.recover()
        try await engine.beginReset(); try await engine.finishReset()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(provider.endCount, 1)
        XCTAssertTrue(try journal.pendingRaw(after: 0, epoch: journal.state().epoch).isEmpty)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), 0)
        await writer.discardPendingAndWait()
    }

}
