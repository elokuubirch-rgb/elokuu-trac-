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
    var hasLocation: Bool = true
    var isScreenshot: Bool = false
    var isLivePhoto: Bool = false
    /// nil means the system did not expose selfie album membership (e.g. limited).
    var isSelfie: Bool? = nil
    var modificationDate: Date? = nil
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

    // MARK: - 内存索引（P0-3：点击路径零 DB I/O）

    private static var indexBuilt = false
    private static var indexedContainer: ModelContainer?
    private static var indexContext: ModelContext?
    private static var indexedRevision = -1
    private static var indexedAll: [PhotoRecord] = []
    private static var indexedByID: [String: PhotoRecord] = [:]
    /// level -> 区域名 -> 按时间排序的照片
    private static var indexedByRegion: [String: [String: [PhotoRecord]]] = [:]
    /// level -> 区域列表（按照片数降序，含质心）
    private static var indexedRegionList: [String: [(name: String, count: Int, lat: Double, lon: Double)]] = [:]

    static func rebuildIndex(in context: ModelContext) {
        #if DEBUG
        let startedAt = CACurrentMediaTime()
        #endif
        let fresh = ModelContext(context.container)
        fresh.autosaveEnabled = false
        indexContext = fresh
        indexedContainer = context.container
        indexedRevision = DataRevisionStore.snapshot().photo
        let all = availableInBackground(in: fresh)
        indexedAll = all
        indexedByID = Dictionary(uniqueKeysWithValues: all.map { ($0.localIdentifier, $0) })
        var byRegion: [String: [String: [PhotoRecord]]] = [:]
        var regionList: [String: [(name: String, count: Int, lat: Double, lon: Double)]] = [:]
        for level in [RegionLevel.country, RegionLevel.province, RegionLevel.city, RegionLevel.district] {
            var groups: [String: [PhotoRecord]] = [:]
            for record in all where ReviewLocationLogic.canNavigate(
                hasLocation: record.hasLocation, latitude: record.latitude, longitude: record.longitude) {
                if let name = record.regionName(at: level) { groups[name, default: []].append(record) }
            }
            byRegion[level] = groups.mapValues { $0.sorted { $0.timestamp < $1.timestamp } }
            regionList[level] = groups.map { name, photos in
                (name: name, count: photos.count,
                 lat: photos.reduce(0) { $0 + $1.latitude } / Double(photos.count),
                 lon: photos.reduce(0) { $0 + $1.longitude } / Double(photos.count))
            }.sorted { $0.count > $1.count }
        }
        indexedByRegion = byRegion
        indexedRegionList = regionList
        indexBuilt = true
        #if DEBUG
        MapDebugLog.log("PhotoStore 索引重建: \(all.count) 张照片 \(String(format: "%.1f", (CACurrentMediaTime() - startedAt) * 1000))ms")
        #endif
    }

    static func invalidateIndex() {
        indexBuilt = false
        indexContext = nil
        indexedContainer = nil
    }

    static func resetLocalState() {
        UserDefaults.standard.removeObject(forKey: hiddenPhotoIDsKey)
        indexedAll.removeAll(keepingCapacity: false)
        indexedByID.removeAll(keepingCapacity: false)
        indexedByRegion.removeAll(keepingCapacity: false)
        indexedRegionList.removeAll(keepingCapacity: false)
        indexBuilt = false
    }

    private static func ensureIndex(_ context: ModelContext) {
        guard !indexBuilt || indexedContainer !== context.container
                || indexedRevision != DataRevisionStore.snapshot().photo else { return }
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
                                     timestamp: info.timestamp,
                                     hasLocation: info.hasLocation)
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
                             token suppliedToken: LocalImportCoordinator.Token? = nil,
                             librarySnapshot: PhotoLibrarySnapshot? = nil,
                             ticket: PhotoSyncTicket? = nil,
                             sourceIsCurrent: @escaping @Sendable () -> Bool = { true }) async -> LocalImportResult {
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
                    if index.isMultiple(of: 256),
                       !coordinator.isCurrent(token) || ticket?.isCurrent == false {
                        throw CancellationError()
                    }
                    guard info.timestamp.timeIntervalSince1970.isFinite,
                          (!info.hasLocation || GeoMath.isValid(
                            latitude: info.latitude, longitude: info.longitude)) else {
                        result.invalid += 1
                        continue
                    }
                    guard !hidden.contains(info.localIdentifier) else {
                        result.duplicates += 1
                        continue
                    }
                    if let record = existing[info.localIdentifier] {
                        if record.latitude != info.latitude || record.longitude != info.longitude
                            || record.timestamp != info.timestamp || record.hasLocation != info.hasLocation {
                            record.latitude = info.latitude
                            record.longitude = info.longitude
                            record.timestamp = info.timestamp
                            record.hasLocation = info.hasLocation
                            record.countryName = nil
                            record.provinceName = nil
                            record.cityName = nil
                            record.districtName = nil
                            record.regionState = info.hasLocation ? 0 : 2
                            result.updated += 1
                        } else { result.duplicates += 1 }
                    } else {
                        let record = PhotoRecord(localIdentifier: info.localIdentifier,
                                                 latitude: info.latitude, longitude: info.longitude,
                                                 timestamp: info.timestamp,
                                                 hasLocation: info.hasLocation)
                        bg.insert(record)
                        existing[info.localIdentifier] = record
                        result.added += 1
                    }
                }
                guard coordinator.isCurrent(token) else {
                    throw LocalImportCoordinator.Failure.invalidated
                }
                let indexChange = try reconcileLibrary(librarySnapshot, records: existing, in: bg)
                let publish = {
                    guard coordinator.isCurrent(token), sourceIsCurrent() else { throw CancellationError() }
                    try bg.save()
                    PhotoThumbnailGenerator.invalidateCachedImages(ids: indexChange.invalidatedThumbnails)
                    if result.added + result.updated > 0 || indexChange.changed {
                        DataRevisionStore.commit([.photo, .stats], reason: "PhotoStore.importPhotos")
                    }
                }
                if let ticket { try ticket.publish(publish) } else { try publish() }
                return result
            }
            if coordinator.isCurrent(token) { invalidateIndex() }
            return result
        } catch {
            return LocalImportResult(status: error is CancellationError || !coordinator.isCurrent(token)
                                     ? .cancelled : .failed)
        }
    }

    nonisolated private static func reconcileLibrary(_ snapshot: PhotoLibrarySnapshot?,
        records: [String: PhotoRecord], in context: ModelContext) throws -> (changed: Bool, invalidatedThumbnails: Set<String>) {
        guard let snapshot else { return (false, []) }
        var invalidated: Set<String> = []
        let entries = try context.fetch(FetchDescriptor<PhotoLibraryIndexEntry>())
        var byID: [String: PhotoLibraryIndexEntry] = [:]
        for entry in entries { byID[entry.localIdentifier] = entry }
        let infos = Dictionary(snapshot.infos.map { ($0.localIdentifier, $0) },
                               uniquingKeysWith: { _, last in last })
        for id in records.keys {
            let entry = byID[id] ?? PhotoLibraryIndexEntry(id: id)
            if byID[id] == nil { context.insert(entry) }
            let visibility: PhotoLibraryVisibility?
            if let visible = snapshot.visibleIDs {
                visibility = visible.contains(id) ? .available : missingVisibility(snapshot.access)
            } else if snapshot.removedIDs.contains(id) {
                visibility = missingVisibility(snapshot.access)
            } else { visibility = nil }
            if let visibility, entry.visibilityRaw != visibility.rawValue {
                entry.visibilityRaw = visibility.rawValue
            }
            if let info = infos[id] {
                if byID[id] != nil, entry.modificationDate != info.modificationDate {
                    records[id]?.thumbnailPath = nil
                    records[id]?.thumbState = 0
                    invalidated.insert(id)
                }
                if entry.visibilityRaw != PhotoLibraryVisibility.available.rawValue {
                    entry.visibilityRaw = PhotoLibraryVisibility.available.rawValue
                }
                if entry.isScreenshot != info.isScreenshot { entry.isScreenshot = info.isScreenshot }
                if entry.isLivePhoto != info.isLivePhoto { entry.isLivePhoto = info.isLivePhoto }
                if entry.isSelfie != info.isSelfie { entry.isSelfie = info.isSelfie }
                if entry.modificationDate != info.modificationDate { entry.modificationDate = info.modificationDate }
            }
        }
        if snapshot.visibleIDs != nil {
            let checkpoints = try context.fetch(FetchDescriptor<PhotoLibraryIndexCheckpoint>())
            if let checkpoint = checkpoints.first {
                if checkpoint.version != 1 { checkpoint.version = 1 }
                if checkpoint.accessRaw != snapshot.access.rawValue { checkpoint.accessRaw = snapshot.access.rawValue }
            } else { context.insert(PhotoLibraryIndexCheckpoint(version: 1, access: snapshot.access)) }
        }
        return (context.hasChanges, invalidated)
    }

    nonisolated private static func missingVisibility(_ access: PhotoLibraryAccess) -> PhotoLibraryVisibility {
        switch access {
        case .full: .absentFromFullLibrary // absence is not proof of irreversible deletion
        case .limited: .outsideLimitedSelection
        case .unavailable: .permissionUnavailable
        }
    }

    nonisolated static func historicalPhotosInBackground(in context: ModelContext) -> [PhotoRecord] {
        allIncludingHidden(in: context)
    }

    nonisolated static func libraryVisibility(id: String, in context: ModelContext) -> PhotoLibraryVisibility? {
        guard context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" })
        else { return nil }
        var descriptor = FetchDescriptor<PhotoLibraryIndexEntry>(predicate: #Predicate { $0.localIdentifier == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor).first).flatMap { PhotoLibraryVisibility(rawValue: $0.visibilityRaw) }
    }

    nonisolated static func reviewIDsInBackground(filter: ReviewMediaFilter,
                                                  in context: ModelContext) -> [String] {
        let rows = availableInBackground(in: context)
        guard !Task.isCancelled else { return [] }
        guard filter != .all else { return rows.map(\.localIdentifier) }
        guard context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" })
        else { return [] }
        let entries = (try? context.fetch(FetchDescriptor<PhotoLibraryIndexEntry>())) ?? []
        guard !Task.isCancelled else { return [] }
        let allowed = Set(entries.filter {
            switch filter {
            case .all: true
            case .screenshot: $0.isScreenshot
            case .livePhoto: $0.isLivePhoto
            case .selfie: $0.isSelfie == true
            }
        }.map(\.localIdentifier))
        return rows.filter { allowed.contains($0.localIdentifier) }.map(\.localIdentifier)
    }

    nonisolated static func availableInBackground(in context: ModelContext) -> [PhotoRecord] {
        let hidden = hiddenPhotoIDs()
        let rows = allIncludingHidden(in: context).filter { !hidden.contains($0.localIdentifier) }
        guard context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" })
        else { return rows }
        let entries = (try? context.fetch(FetchDescriptor<PhotoLibraryIndexEntry>())) ?? []
        let unavailable = Set(entries.filter {
            $0.visibilityRaw != PhotoLibraryVisibility.available.rawValue
        }.map(\.localIdentifier))
        return rows.filter { !unavailable.contains($0.localIdentifier) }
    }

    nonisolated static func mapPhotosInBackground(in context: ModelContext) -> [PhotoRecord] {
        availableInBackground(in: context).filter {
            ReviewLocationLogic.canNavigate(hasLocation: $0.hasLocation,
                                           latitude: $0.latitude, longitude: $0.longitude)
        }
    }

    static func all(in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return indexedAll
    }

    /// 按 localIdentifier 批量取照片（地点级聚合点击用）——内存索引 O(ids)
    static func records(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return ids.compactMap { indexedByID[$0] }
    }

    /// 某层级区域下的照片（按时间排序）——内存索引 O(1)
    static func photos(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return indexedByRegion[level]?[regionName] ?? []
    }

    /// 某层级下所有有照片的区域（名称 + 数量 + 质心坐标）——内存索引 O(1)
    static func regions(level: String, in context: ModelContext) -> [(name: String, count: Int, lat: Double, lon: Double)] {
        ensureIndex(context)
        return indexedRegionList[level] ?? []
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

    /// 待逆地理的照片（限 60 条/批，避免触发 Apple 限流）——内存索引
    static func pendingGeocode(in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return Array(indexedAll.filter {
            $0.regionState == 0 && ReviewLocationLogic.canNavigate(
                hasLocation: $0.hasLocation, latitude: $0.latitude, longitude: $0.longitude)
        }.prefix(60))
    }

    /// 待生成缩略图的照片——内存索引
    static func pendingThumbnails(in context: ModelContext) -> [PhotoRecord] {
        ensureIndex(context)
        return Array(indexedAll.filter { $0.thumbState == 0 }.prefix(200))
    }

    // MARK: - 后台直查（不经内存索引：SwiftData 模型不可跨线程使用）

    /// 后台线程专用：按 id 批量取照片（openShelf 等 detached 路径使用）
    nonisolated static func recordsInBackground(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        let idSet = Set(ids)
        return availableInBackground(in: context).filter { idSet.contains($0.localIdentifier) }
    }

    /// 后台线程专用：某层级区域下的照片（按时间排序）
    nonisolated static func photosInBackground(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        mapPhotosInBackground(in: context)
            .filter { $0.regionName(at: level) == regionName }
            .sorted { $0.timestamp < $1.timestamp }
    }
}
