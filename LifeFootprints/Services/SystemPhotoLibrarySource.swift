import Foundation
import Photos

/// PhotoKit objects never cross the scan seam. One lock serializes change callbacks
/// and metadata scans; notifications only schedule work after releasing that lock.
final class SystemPhotoLibrarySource: NSObject, PhotoLibrarySource,
                                      PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var assets: PHFetchResult<PHAsset>?
    private var selfieAlbums: PHFetchResult<PHAssetCollection>?
    private var selfies: PHFetchResult<PHAsset>?
    private var access: PhotoLibraryAccess?
    private var revision = 0
    private var needsFullScan = true
    private var changedIDs: Set<String> = []
    private var removedIDs: Set<String> = []
    private var observing = false
    private var callback: (@Sendable () -> Void)?
    var onChange: (@Sendable () -> Void)? {
        get { lock.withLock { callback } }
        set { lock.withLock { callback = newValue } }
    }

    static func currentAccess() -> PhotoLibraryAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        default: .unavailable
        }
    }

    func startObserving() {
        let start = lock.withLock { () -> Bool in
            guard !observing else { return false }; observing = true; return true
        }
        if start { PHPhotoLibrary.shared().register(self) }
    }
    func stopObserving() {
        let stop = lock.withLock { () -> Bool in
            guard observing else { return false }; observing = false; return true
        }
        if stop { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }
    deinit { if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) } }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        let notify = lock.withLock { () -> (@Sendable () -> Void)? in
            revision += 1
            if let assets, let changes = changeInstance.changeDetails(for: assets) {
                self.assets = changes.fetchResultAfterChanges
                if changes.hasIncrementalChanges {
                    changedIDs.formUnion(changes.insertedObjects.map(\.localIdentifier))
                    changedIDs.formUnion(changes.changedObjects.map(\.localIdentifier))
                    removedIDs.formUnion(changes.removedObjects.map(\.localIdentifier))
                } else { needsFullScan = true }
            } else { needsFullScan = true }
            if let selfies, changeInstance.changeDetails(for: selfies) != nil { needsFullScan = true }
            if let selfieAlbums, changeInstance.changeDetails(for: selfieAlbums) != nil { needsFullScan = true }
            return callback
        }
        notify?()
    }

    func scan(forceFull: Bool, shouldContinue: @escaping @Sendable () -> Bool,
              progress: @escaping @Sendable (Int, Int) -> Void) throws -> PhotoLibrarySnapshot {
        try lock.withLock {
            guard shouldContinue() else { throw CancellationError() }
            let currentAccess = Self.currentAccess()
            if currentAccess == .unavailable {
                access = currentAccess; assets = nil; selfies = nil; selfieAlbums = nil
                return .init(access: .unavailable, infos: [], visibleIDs: [], revision: revision)
            }
            let full = forceFull || needsFullScan || access != currentAccess || assets == nil
            access = currentAccess
            if full {
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                assets = PHAsset.fetchAssets(with: .image, options: options)
                if currentAccess == .full {
                    selfieAlbums = PHAssetCollection.fetchAssetCollections(
                        with: .smartAlbum, subtype: .smartAlbumSelfPortraits, options: nil)
                    selfies = selfieAlbums?.firstObject.map { PHAsset.fetchAssets(in: $0, options: nil) }
                } else { selfieAlbums = nil; selfies = nil }
            }
            var selfieIDs: Set<String>? = currentAccess == .full ? [] : nil
            selfies?.enumerateObjects { asset, _, _ in selfieIDs?.insert(asset.localIdentifier) }
            let scanned = full ? assets! : PHAsset.fetchAssets(withLocalIdentifiers: Array(changedIDs), options: nil)
            var visible: Set<String>? = full ? [] : nil
            var infos: [PhotoInfo] = []
            var cancelled = false
            scanned.enumerateObjects { asset, index, stop in
                guard shouldContinue() else { cancelled = true; stop.pointee = true; return }
                visible?.insert(asset.localIdentifier)
                if index.isMultiple(of: 300) { progress(index, scanned.count) }
                if let info = PhotoScanner.info(for: asset, selfieIDs: selfieIDs) { infos.append(info) }
            }
            guard !cancelled, shouldContinue(), Self.currentAccess() == currentAccess else {
                throw CancellationError()
            }
            progress(scanned.count, scanned.count)
            return .init(access: currentAccess, infos: infos, visibleIDs: visible,
                         removedIDs: removedIDs.subtracting(Set(infos.map(\.localIdentifier))), revision: revision)
        }
    }

    func isCurrent(_ snapshot: PhotoLibrarySnapshot) -> Bool {
        lock.withLock { snapshot.revision == revision && snapshot.access == Self.currentAccess() }
    }
    func didPublish(_ snapshot: PhotoLibrarySnapshot) {
        lock.withLock {
            guard snapshot.revision == revision else { return }
            changedIDs.removeAll(); removedIDs.removeAll(); needsFullScan = false
        }
    }
}
