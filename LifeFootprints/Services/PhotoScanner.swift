import Foundation
import Photos

struct PhotoScanResult {
    var photoInfos: [PhotoInfo]
}

enum PhotoScanner {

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
            guard let location = asset.location, let date = asset.creationDate else { return }
            let lat = location.coordinate.latitude
            let lon = location.coordinate.longitude
            infos.append(PhotoInfo(localIdentifier: asset.localIdentifier, latitude: lat, longitude: lon, timestamp: date))
        }
        if shouldContinue() { progress(total, total) }
        appLog.info("[Scan] 含位置照片数: \(infos.count)")
        return PhotoScanResult(photoInfos: infos)
    }
}
