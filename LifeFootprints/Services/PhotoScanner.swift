import Foundation
import Photos

/// 扫描结果：照片地理元数据。
/// 照片位置只属于 PhotoRecord，不能再生成轨迹/足迹采样点。
struct PhotoScanResult {
    var photoInfos: [PhotoInfo]
}

/// 相册扫描：索引全部照片，并保留其可选 GPS 状态。
enum PhotoScanner {

    static func info(for asset: PHAsset, selfieIDs: Set<String>?) -> PhotoInfo? {
        guard let date = asset.creationDate else { return nil }
        let coordinate = asset.location?.coordinate
        return PhotoInfo(localIdentifier: asset.localIdentifier,
            latitude: coordinate?.latitude ?? 0, longitude: coordinate?.longitude ?? 0,
            timestamp: date, hasLocation: coordinate != nil,
            isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
            isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
            isSelfie: selfieIDs.map { $0.contains(asset.localIdentifier) },
            modificationDate: asset.modificationDate)
    }

    /// 请求相册权限（支持「选中的照片」受限模式）。
    /// 先同步查询当前状态：已授权时直接返回，避免系统异步回调挂起。
    static func requestAccess() async -> PHAuthorizationStatus {
        appLog.info("[Perm] 进入 requestAccess")
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        appLog.info("[Perm] 当前状态: \(current.rawValue)")
        if current == .authorized || current == .limited {
            return current
        }
        appLog.info("[Perm] 发起系统请求")
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                appLog.info("[Perm] 系统回调: \(status.rawValue)")
                continuation.resume(returning: status)
            }
        }
    }

    /// 扫描相册照片（仅读取元数据，不解码图片），
    /// 只产出照片地理元数据；不再把照片坐标写入 FootprintPoint。
    static func scanWithPhotos(shouldContinue: @escaping () -> Bool = { true },
                               progress: @escaping (Int, Int) -> Void) -> PhotoScanResult {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        let total = assets.count
        appLog.info("[Scan] 相册照片总数: \(total)")
        var infos: [PhotoInfo] = []
        infos.reserveCapacity(total)
        assets.enumerateObjects { asset, index, stop in
            guard shouldContinue() else { stop.pointee = true; return }
            if index.isMultiple(of: 300) { progress(index, total) }
            guard let date = asset.creationDate else { return }
            let coordinate = asset.location?.coordinate
            infos.append(PhotoInfo(
                localIdentifier: asset.localIdentifier,
                latitude: coordinate?.latitude ?? 0,
                longitude: coordinate?.longitude ?? 0,
                timestamp: date,
                hasLocation: coordinate != nil
            ))
        }
        if shouldContinue() { progress(total, total) }
        appLog.info("[Scan] 已索引照片数: \(infos.count)，含位置: \(infos.lazy.filter(\.hasLocation).count)")
        return PhotoScanResult(photoInfos: infos)
    }
}
