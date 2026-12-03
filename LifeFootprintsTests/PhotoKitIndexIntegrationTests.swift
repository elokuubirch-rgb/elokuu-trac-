import XCTest
import SwiftData
import Photos
import UIKit
@testable import LifeFootprints

@MainActor final class PhotoKitIndexIntegrationTests: XCTestCase {
    func testRealPhotoKitScanAndLocationChange() async throws {
        #if targetEnvironment(simulator)
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        print("PhotoKit integration authorization=\(authorization.rawValue) host=\(Bundle.main.bundleIdentifier ?? "none")")
        guard authorization == .authorized else {
            throw XCTSkip("Requires isolated simulator Photos permission; never requests device permission")
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { c in
            UIColor.systemBlue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let id = LockedPhotoID()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
            request.creationDate = Date(timeIntervalSince1970: 1_800_000_000)
            id.set(request.placeholderForCreatedAsset?.localIdentifier)
        }
        let localID = try XCTUnwrap(id.value)
        // System-confirmed deletion is exercised by PhotoIndexUITests, not by this
        // unit runner (which cannot confirm the system dialog). Keep this synthetic
        // 24x24 tile hidden after the metadata test; no existing assets are changed.
        addTeardownBlock {
            if let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).isHidden = true }
            }
        }
        let source = SystemPhotoLibrarySource()
        source.startObserving()
        defer { source.stopObserving() }
        let container = try TraceModelContainer.make(configuration: .init(isStoredInMemoryOnly: true))
        let sync = PhotoIndexSyncService(container: container, source: source)
        let initial = await sync.synchronize()
        XCTAssertEqual(initial.status, .completed)
        XCTAssertTrue(PhotoStore.reviewIDsInBackground(filter: .all, in: ModelContext(container)).contains(localID))
        XCTAssertFalse(PhotoStore.mapPhotosInBackground(in: ModelContext(container)).contains { $0.localIdentifier == localID })
        let changed = expectation(description: "PhotoKit change notification")
        changed.assertForOverFulfill = false
        source.onChange = { changed.fulfill() }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
        let asset = try XCTUnwrap(assets.firstObject)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).location = CLLocation(latitude: 31, longitude: 121)
        }
        await fulfillment(of: [changed], timeout: 5)
        let updated = await sync.synchronize(forceFull: false)
        XCTAssertEqual(updated.status, .completed)
        XCTAssertTrue(PhotoStore.mapPhotosInBackground(in: ModelContext(container)).contains { $0.localIdentifier == localID })
        #else
        throw XCTSkip("Synthetic photo writes are simulator-only")
        #endif
    }
}

private final class LockedPhotoID: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    var value: String? { lock.withLock { id } }
    func set(_ value: String?) { lock.withLock { id = value } }
}
