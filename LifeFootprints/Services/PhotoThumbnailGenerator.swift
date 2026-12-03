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

    nonisolated static func clearLocalCache() {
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
        var result = Dictionary(uniqueKeysWithValues: localIDs.compactMap { id -> (String, PhotoAssetMetadata)? in
            guard id.hasPrefix("seed-"), let index = Int(id.dropFirst(5)) else { return nil }
            let size: (Int, Int) = switch index % 3 {
            case 0: (420, 236)
            case 1: (236, 420)
            default: (300, 300)
            }
            return (id, PhotoAssetMetadata(width: size.0, height: size.1, isLivePhoto: false))
        })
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
        for record in pending {
            if let image = await fetchThumbnail(localID: record.localIdentifier, allowNetwork: false) {
                guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                let url = dir.appendingPathComponent("\(record.localIdentifier).jpg")
                if let data = image.jpegData(compressionQuality: 0.75) {
                    try? data.write(to: url)
                    record.thumbnailPath = url.path
                }
            }
            guard LocalImportCoordinator.shared.isCurrent(token) else { return }
            record.thumbState = 1
            try? context.save()
            done += 1
        }
        appLog.info("[Thumb] 缩略图生成批次：\(done) / \(pending.count)")
    }

    nonisolated static func thumbnailImage(for record: PhotoRecord) async -> UIImage? {
        if let path = record.thumbnailPath, let image = UIImage(contentsOfFile: path) {
            return image
        }
        return await fetchThumbnail(localID: record.localIdentifier, allowNetwork: true)
    }

    nonisolated static func image(localID: String) async -> UIImage? {
        let url = cacheURL(localID: localID)
        if let img = UIImage(contentsOfFile: url.path) {
            return img
        }
        guard let img = await fetchThumbnail(localID: localID, allowNetwork: true) else { return nil }
        if let data = img.jpegData(compressionQuality: 0.75) {
            try? data.write(to: url)
        }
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
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            options.isSynchronous = false

            let lock = NSLock()
            var hasResumed = false

            PHImageManager.default().requestImage(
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
