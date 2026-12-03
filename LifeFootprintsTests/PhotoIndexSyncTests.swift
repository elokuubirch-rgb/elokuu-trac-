import XCTest
import SwiftData
@testable import LifeFootprints

@MainActor
final class PhotoIndexSyncTests: XCTestCase {
    func testSyncMakesNoLocationScreenshotAvailableToReviewButNotMap() async throws {
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        let source = FixturePhotoLibrary(snapshot: .init(access: .full, infos: [
            .init(localIdentifier: "sync-screenshot", latitude: 0, longitude: 0,
                  timestamp: Date(timeIntervalSince1970: 100), hasLocation: false,
                  isScreenshot: true)
        ], visibleIDs: ["sync-screenshot"]))
        let sync = PhotoIndexSyncService(container: container, source: source)
        let result = await sync.synchronize()
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(awaitIDs(container, filter: .screenshot), ["sync-screenshot"])
        XCTAssertTrue(PhotoStore.mapPhotosInBackground(in: ModelContext(container)).isEmpty)
    }

    private func awaitIDs(_ container: ModelContainer, filter: ReviewMediaFilter) -> [String] {
        PhotoStore.reviewIDsInBackground(filter: filter, in: ModelContext(container))
    }

    func testLimitedSelectionHidesButPreservesHistoryAndFullAccessRestoresIt() async throws {
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        let first = PhotoInfo(localIdentifier: "sync-first", latitude: 31, longitude: 121,
                              timestamp: Date(timeIntervalSince1970: 100))
        let second = PhotoInfo(localIdentifier: "sync-second", latitude: 32, longitude: 122,
                               timestamp: Date(timeIntervalSince1970: 200))
        let source = FixturePhotoLibrary(snapshot: .init(access: .full, infos: [first, second],
                                                        visibleIDs: [first.localIdentifier, second.localIdentifier]))
        let sync = PhotoIndexSyncService(container: container, source: source)
        _ = await sync.synchronize()
        source.snapshot = .init(access: .limited, infos: [first], visibleIDs: [first.localIdentifier])
        _ = await sync.synchronize()
        XCTAssertEqual(awaitIDs(container, filter: .all), [first.localIdentifier])
        let limited = ModelContext(container)
        XCTAssertEqual(PhotoStore.historicalPhotosInBackground(in: limited).count, 2)
        XCTAssertEqual(PhotoStore.libraryVisibility(id: second.localIdentifier, in: limited), .outsideLimitedSelection)
        source.snapshot = .init(access: .full, infos: [first, second],
                                visibleIDs: [first.localIdentifier, second.localIdentifier])
        _ = await sync.synchronize()
        XCTAssertEqual(Set(awaitIDs(container, filter: .all)), [first.localIdentifier, second.localIdentifier])
    }

    func testCancelledScanDoesNotPublishPartialRecords() async throws {
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        let started = expectation(description: "external scan started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let source = FixturePhotoLibrary(snapshot: .init(access: .full, infos: [
            .init(localIdentifier: "cancelled-photo", latitude: 31, longitude: 121, timestamp: Date())
        ], visibleIDs: ["cancelled-photo"]))
        source.afterScan = { started.fulfill(); _ = release.wait(timeout: .now() + 3) }
        let sync = PhotoIndexSyncService(container: container, source: source)
        let operation = Task { await sync.synchronize() }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        release.signal()
        let result = await operation.value
        XCTAssertEqual(result.status, .cancelled)
        XCTAssertTrue(awaitIDs(container, filter: .all).isEmpty)
        XCTAssertTrue(PhotoStore.historicalPhotosInBackground(in: ModelContext(container)).isEmpty)
    }

    func testSystemEditInvalidatesOldThumbnailWithoutChangingMeasuredTime() async throws {
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        var info = PhotoInfo(localIdentifier: "edited-photo", latitude: 31, longitude: 121,
                             timestamp: Date(timeIntervalSince1970: 100), modificationDate: Date(timeIntervalSince1970: 200))
        let source = FixturePhotoLibrary(snapshot: .init(access: .full, infos: [info], visibleIDs: [info.localIdentifier]))
        let sync = PhotoIndexSyncService(container: container, source: source)
        _ = await sync.synchronize()
        let seed = ModelContext(container)
        let row = try XCTUnwrap(seed.fetch(FetchDescriptor<PhotoRecord>()).first)
        row.thumbnailPath = "/synthetic/old-thumbnail.jpg"; row.thumbState = 1
        try seed.save()
        info.modificationDate = Date(timeIntervalSince1970: 300)
        source.snapshot = .init(access: .full, infos: [info], visibleIDs: [info.localIdentifier])
        _ = await sync.synchronize()
        let fresh = try XCTUnwrap(PhotoStore.records(ids: [info.localIdentifier], in: ModelContext(container)).first)
        XCTAssertNil(fresh.thumbnailPath)
        XCTAssertEqual(fresh.thumbState, 0)
        XCTAssertEqual(fresh.timestamp, Date(timeIntervalSince1970: 100))
    }

    func testIncompleteDeltaCannotAdvanceUnbuiltIndex() async throws {
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        let source = FixturePhotoLibrary(snapshot: .init(access: .full, infos: [
            .init(localIdentifier: "delta-only", latitude: 31, longitude: 121, timestamp: Date())
        ], visibleIDs: nil))
        let result = await PhotoIndexSyncService(container: container, source: source).synchronize(forceFull: false)
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(PhotoStore.historicalPhotosInBackground(in: ModelContext(container)).isEmpty)
        XCTAssertEqual(PhotoIndexSyncService.indexVersion(in: ModelContext(container)), 0)
    }
}

private final class FixturePhotoLibrary: PhotoLibrarySource, @unchecked Sendable {
    var snapshot: PhotoLibrarySnapshot
    var afterScan: @Sendable () -> Void = { }
    init(snapshot: PhotoLibrarySnapshot) { self.snapshot = snapshot }
    func scan(forceFull: Bool, shouldContinue: @escaping @Sendable () -> Bool,
              progress: @escaping @Sendable (Int, Int) -> Void) throws -> PhotoLibrarySnapshot {
        guard shouldContinue() else { throw CancellationError() }
        afterScan()
        return snapshot
    }
    func isCurrent(_ snapshot: PhotoLibrarySnapshot) -> Bool { true }
    func didPublish(_ snapshot: PhotoLibrarySnapshot) { }
}
