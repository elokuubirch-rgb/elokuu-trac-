#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import SwiftData
import Photos
import UIKit

/// An explicitly selected, in-memory UI-test surface. Never compiled into a
/// physical-device build. Only its own newly created tile can be edited/deleted.
struct PhotoKitIndexFixtureView: View {
    let container: ModelContainer
    @State private var source = SystemPhotoLibrarySource()
    @State private var id: String?
    @State private var status = "ready"
    @State private var busy = false
    var body: some View {
        VStack(spacing: 20) {
            Text(status).accessibilityIdentifier("photo-kit-fixture-status")
            Button("Create synthetic photo") { run { try await create() } }
                .accessibilityIdentifier("photo-kit-fixture-create").disabled(busy || id != nil)
            Button("Change synthetic location") { run { try await move() } }
                .accessibilityIdentifier("photo-kit-fixture-move").disabled(busy || id == nil)
            Button("Delete synthetic photo", role: .destructive) { run { try await remove() } }
                .accessibilityIdentifier("photo-kit-fixture-delete").disabled(busy || id == nil)
        }
        .padding()
    }
    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            do { try await operation() } catch { status = "failed" }
            busy = false
        }
    }
    private func create() async throws {
        let grant = await PhotoScanner.requestAccess()
        guard grant == .authorized else { status = "permission-unavailable"; return }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { c in
            UIColor.systemBlue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let box = PhotoFixtureID()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
            request.creationDate = Date(timeIntervalSince1970: 1_800_000_000)
            box.set(request.placeholderForCreatedAsset?.localIdentifier)
        }
        id = box.value
        source.startObserving()
        await synchronize()
    }
    private func move() async throws {
        guard let id, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).location = CLLocation(latitude: 31, longitude: 121)
        }
        await synchronize()
    }
    private func remove() async throws {
        guard let id else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        guard assets.count == 1 else { status = "failed"; return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
        await synchronize()
        source.stopObserving()
    }
    private func synchronize() async {
        guard let id else { status = "failed"; return }
        let sync = PhotoIndexSyncService(container: container, source: source)
        let result = await sync.synchronize()
        guard result.status == .completed else { status = "failed"; return }
        let context = ModelContext(container)
        let available = PhotoStore.reviewIDsInBackground(filter: .all, in: context).contains(id)
        let located = PhotoStore.mapPhotosInBackground(in: context).contains { $0.localIdentifier == id }
        let retained = PhotoStore.historicalPhotosInBackground(in: context).contains { $0.localIdentifier == id }
        status = available ? (located ? "located" : "review-only") : (retained ? "history-preserved" : "failed")
    }
}

private final class PhotoFixtureID: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    var value: String? { lock.withLock { id } }
    func set(_ value: String?) { lock.withLock { id = value } }
}
#endif
