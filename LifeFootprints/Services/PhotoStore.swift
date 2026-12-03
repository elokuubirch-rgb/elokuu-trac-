import Foundation
import SwiftData
import CoreLocation
import Photos
import QuartzCore

/// 照片扫描元数据（不含缩略图）
struct PhotoInfo: Sendable {
    var localIdentifier: String
    var latitude: Double
    var longitude: Double
    var timestamp: Date
}

/// 照片仓储：入库去重、按行政区筛选/分组、同级候选、区域质心。
/// P0-3：查询全部走内存索引——全量 fetch 只发生在「首次使用」与「数据变更」两个时刻。
@MainActor
enum PhotoStore {

    enum SystemPhotoDeletionError: LocalizedError {
        case permissionDenied
        case assetsUnavailable

        var errorDescription: String? {
            switch self {
            case .permissionDenied: return "没有照片删除权限，请前往系统设置允许访问照片。"
            case .assetsUnavailable: return "未能在系统照片库中找到这些照片。"
            }
        }
    }

    nonisolated private static let hiddenPhotoIDsKey = "hiddenPhotoLocalIdentifiers"

    // MARK: - 区域元数据投影与按需模型读取

    private static var modelIndexContainer: ModelContainer?
    private static var indexBuilt = false
    private static var regionIndex: PhotoRegionIndex?
    private static var regionIndexContainer: ModelContainer?
    private static var indexedAll: [PhotoRecord] = []
    private static var indexedByID: [String: PhotoRecord] = [:]

    static func rebuildIndex(in context: ModelContext) {
        #if DEBUG
        let startedAt = CACurrentMediaTime()
        #endif
        let hidden = hiddenPhotoIDs()
        let all = allIncludingHidden(in: context).filter { !hidden.contains($0.localIdentifier) }
        indexedAll = all
        indexedByID = Dictionary(uniqueKeysWithValues: all.map { ($0.localIdentifier, $0) })
        if regionIndex == nil || regionIndexContainer !== context.container {
            regionIndex = try? PhotoRegionIndex.build(records: all, hidden: [])
            regionIndexContainer = context.container
        }
        modelIndexContainer = context.container
        indexBuilt = true
        #if DEBUG
        MapDebugLog.log("PhotoStore 索引重建: \(all.count) 张照片 \(String(format: "%.1f", (CACurrentMediaTime() - startedAt) * 1000))ms")
        #endif
    }

    static func installRegionIndex(_ prepared: PhotoRegionIndex, container: ModelContainer, revision: Int) {
        guard revision == DataRevisionStore.snapshot().photo else { return }
        indexedAll.removeAll(keepingCapacity: false)
        indexedByID.removeAll(keepingCapacity: false)
        indexBuilt = false
        regionIndex = prepared
        regionIndexContainer = container
    }

    static func invalidateIndex() {
        regionIndex = nil
        regionIndexContainer = nil
        modelIndexContainer = nil
        indexBuilt = false
    }

    static func resetLocalState() {
        UserDefaults.standard.removeObject(forKey: hiddenPhotoIDsKey)
        indexedAll.removeAll(keepingCapacity: false)
        indexedByID.removeAll(keepingCapacity: false)
        regionIndex = nil
        regionIndexContainer = nil
        modelIndexContainer = nil
        indexBuilt = false
    }

    private static func ensureIndex(_ context: ModelContext) {
        guard !indexBuilt || modelIndexContainer !== context.container else { return }
        rebuildIndex(in: context)
    }

    /// 用户在回忆浏览中移除的照片。只隐藏足迹记录，不删除系统相册原图。
    nonisolated static func hiddenPhotoIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenPhotoIDsKey) ?? [])
    }

    static func hide(ids: Set<String>, in context: ModelContext) {
        guard !ids.isEmpty else { return }
        var hidden = hiddenPhotoIDs()
        hidden.formUnion(ids)
        UserDefaults.standard.set(Array(hidden), forKey: hiddenPhotoIDsKey)
        for record in allIncludingHidden(in: context) where ids.contains(record.localIdentifier) {
            context.delete(record)
        }
        do { try context.save() } catch { return }
        invalidateIndex()
        DataRevisionStore.commit([.photo, .stats], reason: "PhotoStore.hide")
    }

    /// 请求读写权限并交由系统确认删除。iCloud 照片会同步到所有设备，系统会保留在“最近删除”。
    nonisolated static func deleteFromSystemLibrary(ids: Set<String>) async throws {
        guard !ids.isEmpty else { return }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw SystemPhotoDeletionError.permissionDenied
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        guard assets.count > 0 else { throw SystemPhotoDeletionError.assetsUnavailable }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    nonisolated private static func allIncludingHidden(in context: ModelContext) -> [PhotoRecord] {
        (try? context.fetch(FetchDescriptor<PhotoRecord>())) ?? []
    }

    /// 按 localIdentifier 去重入库，返回新增数量
    static func upsert(_ infos: [PhotoInfo], in context: ModelContext) -> Int {
        let existing = Set((try? context.fetch(FetchDescriptor<PhotoRecord>()))?.map(\.localIdentifier) ?? [])
        let hidden = hiddenPhotoIDs()
        var added = 0
        for info in infos {
            guard !existing.contains(info.localIdentifier), !hidden.contains(info.localIdentifier) else { continue }
            let record = PhotoRecord(localIdentifier: info.localIdentifier,
                                     latitude: info.latitude,
                                     longitude: info.longitude,
                                     timestamp: info.timestamp)
            context.insert(record)
            added += 1
        }
        do { try context.save() } catch { return 0 }
        if added > 0 {
            invalidateIndex()
            DataRevisionStore.commit([.photo, .stats], reason: "PhotoStore.upsert")
        }
        return added
    }

    /// Serialized storage; callers capture the token before permission/scanning.
    static func upsertInBackground(_ infos: [PhotoInfo], container: ModelContainer) async -> Int {
        await importPhotos(infos, container: container).added
    }

    static func importPhotos(_ infos: [PhotoInfo], container: ModelContainer,
                             token suppliedToken: LocalImportCoordinator.Token? = nil) async -> LocalImportResult {
        let coordinator = LocalImportCoordinator.shared
        guard let token = suppliedToken ?? coordinator.capture() else {
            return LocalImportResult(status: .cancelled)
        }
        do {
            let result = try await coordinator.run(token: token) {
                let bg = ModelContext(container)
                bg.autosaveEnabled = false
                let records = try bg.fetch(FetchDescriptor<PhotoRecord>())
                var existing: [String: PhotoRecord] = [:]
                for record in records { existing[record.localIdentifier] = record }
                let hidden = hiddenPhotoIDs()
                var result = LocalImportResult()
                for (index, info) in infos.enumerated() {
                    if index.isMultiple(of: 256), !coordinator.isCurrent(token) {
                        throw LocalImportCoordinator.Failure.invalidated
                    }
                    guard GeoMath.isValid(latitude: info.latitude, longitude: info.longitude),
                          info.timestamp.timeIntervalSince1970.isFinite else {
                        result.invalid += 1
                        continue
                    }
                    guard !hidden.contains(info.localIdentifier) else {
                        result.duplicates += 1
                        continue
                    }
                    if let record = existing[info.localIdentifier] {
                        if record.latitude != info.latitude || record.longitude != info.longitude
                            || record.timestamp != info.timestamp {
                            record.latitude = info.latitude
                            record.longitude = info.longitude
                            record.timestamp = info.timestamp
                            record.countryName = nil
                            record.provinceName = nil
                            record.cityName = nil
                            record.districtName = nil
                            record.regionState = 0
                            result.updated += 1
                        } else { result.duplicates += 1 }
                    } else {
                        let record = PhotoRecord(localIdentifier: info.localIdentifier,
                                                 latitude: info.latitude, longitude: info.longitude,
                                                 timestamp: info.timestamp)
                        bg.insert(record)
                        existing[info.localIdentifier] = record
                        result.added += 1
                    }
                }
                guard coordinator.isCurrent(token) else {
                    throw LocalImportCoordinator.Failure.invalidated
                }
                try bg.save()
                if result.added + result.updated > 0 {
                    DataRevisionStore.commit([.photo, .stats], reason: "PhotoStore.importPhotos")
                }
                return result
            }
            if coordinator.isCurrent(token), result.added + result.updated > 0 {
                invalidateIndex()
            }
            return result
        } catch {
            return LocalImportResult(status: coordinator.isCurrent(token) ? .failed : .cancelled)
        }
    }

    static func all(in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return indexedAll
    }

    /// 按 localIdentifier 批量取照片；冷索引只读取请求的 IDs。
    static func records(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        if indexBuilt, modelIndexContainer === context.container { return ids.compactMap { indexedByID[$0] } }
        // Opening a small review group must not build the entire regional index.
        return recordsInBackground(ids: ids, in: context)
    }

    /// 某层级区域下的照片，使用预计算的时间顺序。
    static func photos(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        if regionIndex == nil || regionIndexContainer !== context.container { rebuildIndex(in: context) }
        return records(ids: regionIndex?.photoIDs[level]?[regionName] ?? [], in: context)
    }

    /// 某层级下所有有照片的区域（名称 + 数量 + 质心坐标）——内存索引 O(1)
    static func regions(level: String, in context: ModelContext) -> [(name: String, count: Int, lat: Double, lon: Double)] {
        if regionIndex == nil || regionIndexContainer !== context.container { rebuildIndex(in: context) }
        return (regionIndex?.regions[level] ?? []).map { ($0.name, $0.count, $0.latitude, $0.longitude) }
    }

    /// 点击某坐标：从最细层级开始找有照片的区域（文档 §12）
    static func finestRegionWithPhotos(region: RegionInfo, in context: ModelContext) -> (level: String, name: String)? {
        for level in [RegionLevel.district, RegionLevel.city, RegionLevel.province, RegionLevel.country] {
            guard let name = region.name(at: level) else { continue }
            if !photos(level: level, regionName: name, in: context).isEmpty {
                return (level, name)
            }
        }
        return nil
    }

    /// 同级随机候选：排除当前区域与最近浏览区域（文档 §18/§22/§23）
    static func randomRegion(level: String, excluding: String, recent: [String], in context: ModelContext) -> String? {
        let candidates = regions(level: level, in: context).map(\.name)
        return randomCandidate(candidates, excluding: excluding, recent: recent)
    }

    /// 区域质心（用于地图相机移动）
    static func centroid(level: String, regionName: String, in context: ModelContext) -> CLLocationCoordinate2D? {
        let regions = regions(level: level, in: context)
        guard let r = regions.first(where: { $0.name == regionName }) else { return nil }
        return CLLocationCoordinate2D(latitude: r.lat, longitude: r.lon)
    }

    /// 待逆地理的照片（限 60 条/批，避免触发 Apple 限流）。
    static func pendingGeocode(in context: ModelContext) -> [PhotoRecord] {
        let hidden = hiddenPhotoIDs()
        var descriptor = FetchDescriptor<PhotoRecord>(predicate: #Predicate { $0.regionState == 0 })
        descriptor.fetchLimit = 60 + hidden.count
        return Array(((try? context.fetch(descriptor)) ?? []).filter { !hidden.contains($0.localIdentifier) }.prefix(60))
    }

    /// 待生成缩略图的照片，最多 200 条/批。
    static func pendingThumbnails(in context: ModelContext) -> [PhotoRecord] {
        let hidden = hiddenPhotoIDs()
        var descriptor = FetchDescriptor<PhotoRecord>(predicate: #Predicate { $0.thumbState == 0 })
        descriptor.fetchLimit = 200 + hidden.count
        return Array(((try? context.fetch(descriptor)) ?? []).filter { !hidden.contains($0.localIdentifier) }.prefix(200))
    }

    // MARK: - 后台直查（不经内存索引：SwiftData 模型不可跨线程使用）

    /// 后台线程专用：按 id 批量取照片（openShelf 等 detached 路径使用）
    nonisolated static func recordsInBackground(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        guard !ids.isEmpty else { return [] }
        let hidden = hiddenPhotoIDs()
        var byID: [String: PhotoRecord] = [:]
        let uniqueIDs = Array(Set(ids))
        for start in stride(from: 0, to: uniqueIDs.count, by: 400) {
            let batch = Array(uniqueIDs[start..<min(start + 400, uniqueIDs.count)])
            let descriptor = FetchDescriptor<PhotoRecord>(
                predicate: #Predicate { batch.contains($0.localIdentifier) })
            guard let rows = try? context.fetch(descriptor) else { return [] }
            for row in rows { byID[row.localIdentifier] = row }
        }
        return ids.filter { !hidden.contains($0) }.compactMap { byID[$0] }
    }

    /// 后台线程专用：某层级区域下的照片（按时间排序）
    nonisolated static func photosInBackground(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        allIncludingHidden(in: context)
            .filter { !hiddenPhotoIDs().contains($0.localIdentifier) && $0.regionName(at: level) == regionName }
            .sorted { $0.timestamp < $1.timestamp }
    }
}
