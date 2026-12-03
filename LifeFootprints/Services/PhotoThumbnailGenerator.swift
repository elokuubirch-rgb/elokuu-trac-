import Foundation
import UIKit
import Photos
import PhotosUI
import SwiftData

struct PhotoAssetMetadata: Sendable {
    let width: Int
    let height: Int
    let isLivePhoto: Bool

    var aspectRatio: CGFloat {
        guard height > 0 else { return 0.75 }
        return CGFloat(width) / CGFloat(height)
    }
}

@MainActor
enum PhotoThumbnailGenerator {
    nonisolated private static let cacheEpochs = PhotoCacheEpochs()
    nonisolated private static let memoryCache = ThumbnailMemoryCache()

    nonisolated static func invalidateCachedImages(ids: Set<String>) {
        for id in ids {
            cacheEpochs.invalidate(id: id, url: cacheURL(localID: id))
            memoryCache.remove(id: id)
        }
    }

    nonisolated static func clearLocalCache() {
        memoryCache.removeAll()
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }

    nonisolated static func matchingIDs(_ localIDs: [String], filter: ReviewMediaFilter) -> [String] {
        guard filter != .all, !localIDs.isEmpty else { return localIDs }
        let requested = Set(localIDs)
        if filter == .selfie {
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .smartAlbum, subtype: .smartAlbumSelfPortraits, options: nil
            )
            guard let album = collections.firstObject else { return [] }
            let assets = PHAsset.fetchAssets(in: album, options: nil)
            var result: [String] = []
            assets.enumerateObjects { asset, _, _ in
                if requested.contains(asset.localIdentifier) { result.append(asset.localIdentifier) }
            }
            return result
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIDs, options: nil)
        var result: [String] = []
        assets.enumerateObjects { asset, _, _ in
            let matches = filter == .livePhoto
                ? asset.mediaSubtypes.contains(.photoLive)
                : asset.mediaSubtypes.contains(.photoScreenshot)
            if matches { result.append(asset.localIdentifier) }
        }
        return result
    }

    nonisolated static func metadata(localIDs: [String]) -> [String: PhotoAssetMetadata] {
        guard !localIDs.isEmpty else { return [:] }
        #if DEBUG
        var result = Dictionary(localIDs.compactMap { id -> (String, PhotoAssetMetadata)? in
            guard id.hasPrefix("seed-"), let index = Int(id.dropFirst(5)) else { return nil }
            let size: (Int, Int) = switch index % 3 {
            case 0: (420, 236)
            case 1: (236, 420)
            default: (300, 300)
            }
            return (id, PhotoAssetMetadata(width: size.0, height: size.1, isLivePhoto: false))
        }, uniquingKeysWith: { first, _ in first })
        let photosIDs = localIDs.filter { result[$0] == nil }
        guard !photosIDs.isEmpty else { return result }
        #else
        let photosIDs = localIDs
        var result: [String: PhotoAssetMetadata] = [:]
        #endif
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: photosIDs, options: nil)
        assets.enumerateObjects { asset, _, _ in
            result[asset.localIdentifier] = PhotoAssetMetadata(
                width: asset.pixelWidth,
                height: asset.pixelHeight,
                isLivePhoto: asset.mediaSubtypes.contains(.photoLive)
            )
        }
        return result
    }

    static func generateAllPending(in context: ModelContext) async {
        guard let token = LocalImportCoordinator.shared.capture() else { return }
        while true {
            guard LocalImportCoordinator.shared.isCurrent(token) else { return }
            let pending = PhotoStore.pendingThumbnails(in: context)
            guard !pending.isEmpty else { return }
            await generateBatch(pending, in: context)
        }
    }

    static func generateForPending(in context: ModelContext, progress: (Int, Int) -> Void) async {
        let pending = PhotoStore.pendingThumbnails(in: context)
        guard !pending.isEmpty else {
            appLog.info("[Thumb] 无待生成缩略图的照片")
            return
        }
        await generateBatch(pending, in: context)
    }

    private static func generateBatch(_ pending: [PhotoRecord], in context: ModelContext) async {
        guard let token = LocalImportCoordinator.shared.capture() else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var done = 0
        var unsaved = 0
        var saveContext: ModelContext?
        func flush() {
            guard unsaved > 0 else { return }
            do { try saveContext?.save() } catch {
                appLog.error("[Thumb] 缩略图状态保存失败：\(error.localizedDescription, privacy: .public)")
            }
            unsaved = 0
        }
        for record in pending {
            let revision = DataRevisionStore.snapshot().photo
            let localID = record.localIdentifier
            if let image = await fetchThumbnail(localID: localID, allowNetwork: false) {
                guard LocalImportCoordinator.shared.isCurrent(token), revision == DataRevisionStore.snapshot().photo else { return }
                let url = dir.appendingPathComponent("\(localID).jpg")
                if let path = await writeThumbnail(image, to: url) {
                    record.thumbnailPath = path
                }
            }
            guard LocalImportCoordinator.shared.isCurrent(token), revision == DataRevisionStore.snapshot().photo else { return }
            record.thumbState = 1
            saveContext = record.modelContext
            unsaved += 1
            if unsaved >= 20 { flush() }
            done += 1
        }
        flush()
        appLog.info("[Thumb] 缩略图生成批次：\(done) / \(pending.count)")
    }

    nonisolated private static func writeThumbnail(_ image: UIImage, to url: URL) async -> String? {
        guard let data = image.jpegData(compressionQuality: 0.75) else { return nil }
        do { try data.write(to: url) } catch { return nil }
        return url.path
    }

    nonisolated static func thumbnailImage(localID: String, path: String?) async -> UIImage? {
        let epoch = cacheEpochs.epoch(id: localID)
        if let cached = memoryCache.image(id: localID, epoch: epoch) { return cached }
        if let path, let image = UIImage(contentsOfFile: path) {
            let decoded = image.preparingForDisplay() ?? image
            memoryCache.store(decoded, id: localID, epoch: epoch)
            return decoded
        }
        guard let fetched = await fetchThumbnail(localID: localID, allowNetwork: true) else { return nil }
        if cacheEpochs.isCurrent(id: localID, epoch: epoch) {
            memoryCache.store(fetched, id: localID, epoch: epoch)
        }
        return fetched
    }

    nonisolated static func image(localID: String) async -> UIImage? {
        let epoch = cacheEpochs.epoch(id: localID)
        if let cached = memoryCache.image(id: localID, epoch: epoch) { return cached }
        let url = cacheURL(localID: localID)
        if let img = UIImage(contentsOfFile: url.path), cacheEpochs.isCurrent(id: localID, epoch: epoch) {
            let decoded = img.preparingForDisplay() ?? img
            memoryCache.store(decoded, id: localID, epoch: epoch)
            return decoded
        }
        guard let img = await fetchThumbnail(localID: localID, allowNetwork: true) else { return nil }
        guard cacheEpochs.isCurrent(id: localID, epoch: epoch) else { return nil }
        if let data = img.jpegData(compressionQuality: 0.75) {
            cacheEpochs.write(data, id: localID, epoch: epoch, url: url)
        }
        memoryCache.store(img, id: localID, epoch: epoch)
        return img
    }

    nonisolated static func previewImage(localID: String) async -> UIImage? {
        #if DEBUG
        if localID.hasPrefix("seed-"), let image = UIImage(contentsOfFile: cacheURL(localID: localID).path) {
            return image
        }
        #endif
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
        guard let asset = assets.firstObject else { return nil }
        let handle = ImageRequestHandle()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = true
                options.isSynchronous = false

                let lock = NSLock()
                var hasResumed = false

                let requestID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 1_200, height: 1_200),
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let isError = info?[PHImageErrorKey] != nil
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true

                    lock.lock()
                    defer { lock.unlock() }

                    guard !hasResumed else { return }

                    if isCancelled || isError {
                        hasResumed = true
                        continuation.resume(returning: nil)
                        return
                    }

                    if !isDegraded {
                        hasResumed = true
                        continuation.resume(returning: image)
                    }
                }
                handle.set(requestID)
            }
        } onCancel: {
            handle.cancel()
        }
    }

    nonisolated static func livePhoto(localID: String, targetSize: CGSize) async -> PHLivePhoto? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
        guard let asset = assets.firstObject,
              asset.mediaSubtypes.contains(.photoLive) else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHLivePhotoRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true

            let lock = NSLock()
            var hasResumed = false

            PHImageManager.default().requestLivePhoto(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { livePhoto, info in
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                let isError = info?[PHImageErrorKey] != nil
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true

                lock.lock()
                defer { lock.unlock() }

                guard !hasResumed else { return }

                if isCancelled || isError {
                    hasResumed = true
                    continuation.resume(returning: nil)
                    return
                }

                if !isDegraded {
                    hasResumed = true
                    continuation.resume(returning: livePhoto)
                }
            }
        }
    }

    nonisolated private static func cacheURL(localID: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thumbs", isDirectory: true)
            .appendingPathComponent("\(localID).jpg")
    }

    nonisolated private static func fetchThumbnail(localID: String, allowNetwork: Bool) async -> UIImage? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
        guard let asset = assets.firstObject else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = allowNetwork
            options.isSynchronous = false

            let lock = NSLock()
            var hasResumed = false

            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 500, height: 500),
                contentMode: .aspectFill,
                options: options) { image, info in
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                let isError = info?[PHImageErrorKey] != nil
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true

                lock.lock()
                defer { lock.unlock() }

                guard !hasResumed else { return }

                if isCancelled || isError {
                    hasResumed = true
                    continuation.resume(returning: nil)
                    return
                }

                if !isDegraded {
                    hasResumed = true
                    continuation.resume(returning: image)
                }
            }
        }
    }
}

private final class ImageRequestHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHImageRequestID?
    private var cancelled = false

    func set(_ id: PHImageRequestID) {
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled { return true }
            requestID = id
            return false
        }
        if shouldCancel { PHImageManager.default().cancelImageRequest(id) }
    }

    func cancel() {
        let id = lock.withLock { () -> PHImageRequestID? in
            cancelled = true
            return requestID
        }
        if let id { PHImageManager.default().cancelImageRequest(id) }
    }
}

private final class PhotoCacheEpochs: @unchecked Sendable {
    private let lock = NSLock()
    private var epochs: [String: Int] = [:]
    func epoch(id: String) -> Int { lock.withLock { epochs[id, default: 0] } }
    func isCurrent(id: String, epoch: Int) -> Bool { lock.withLock { epochs[id, default: 0] == epoch } }
    func write(_ data: Data, id: String, epoch: Int, url: URL) {
        lock.withLock {
            guard epochs[id, default: 0] == epoch else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
    func invalidate(id: String, url: URL) {
        lock.withLock {
            epochs[id, default: 0] += 1
            let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Thumbs", isDirectory: true).standardizedFileURL.path + "/"
            guard url.standardizedFileURL.path.hasPrefix(root) else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private final class ThumbnailMemoryCache: @unchecked Sendable {
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private let lock = NSLock()
    private var epochsByID: [String: Int] = [:]

    func image(id: String, epoch: Int) -> UIImage? {
        cache.object(forKey: Self.key(id, epoch))
    }

    func store(_ image: UIImage, id: String, epoch: Int) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        cache.setObject(image, forKey: Self.key(id, epoch), cost: Int(pixels) * 4)
        lock.withLock { epochsByID[id] = epoch }
    }

    func remove(id: String) {
        guard let epoch = lock.withLock({ epochsByID.removeValue(forKey: id) }) else { return }
        cache.removeObject(forKey: Self.key(id, epoch))
    }

    func removeAll() {
        cache.removeAllObjects()
        lock.withLock { epochsByID.removeAll() }
    }

    private static func key(_ id: String, _ epoch: Int) -> NSString { "\(id)#\(epoch)" as NSString }
}
