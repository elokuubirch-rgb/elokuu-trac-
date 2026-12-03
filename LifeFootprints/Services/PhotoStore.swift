import Foundation
import SwiftData
import CoreLocation
import Photos
import QuartzCore

struct PhotoInfo: Sendable {
    var localIdentifier: String
    var latitude: Double
    var longitude: Double
    var timestamp: Date
    var hasLocation: Bool = true
    var isScreenshot: Bool = false
    var isLivePhoto: Bool = false
    var isSelfie: Bool? = nil
    var modificationDate: Date? = nil
}

struct PendingGeocodePhoto: Sendable {
    var id: String
    var latitude: Double
    var longitude: Double
}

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

    private static var modelIndexContainer: ModelContainer?
    private static var indexBuilt = false
    private static var regionIndex: PhotoRegionIndex?
    private static var regionIndexContainer: ModelContainer?
    private static var regionIndexRevision = -1
    private static var modelIndexRevision = -1
    private static var indexedAll: [PhotoRecord] = []
    private static var indexedByID: [String: PhotoRecord] = [:]
    private static var indexRebuild: Task<Void, Never>?

    nonisolated private static func buildRegionIndex(container: ModelContainer) -> PhotoRegionIndex? {
        let fresh = ModelContext(container)
        fresh.autosaveEnabled = false
        return try? PhotoRegionIndex.build(records: mapPhotosInBackground(in: fresh), hidden: [])
    }

    static func rebuildIndex(in context: ModelContext) {
        #if DEBUG
        let startedAt = CACurrentMediaTime()
        #endif
        indexRebuild?.cancel()
        indexRebuild = nil
        let revision = DataRevisionStore.snapshot().photo
        let all = availableInBackground(in: context)
        indexedAll = all
        indexedByID = Dictionary(all.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        if !regionIndexIsCurrent(context.container) {
            regionIndex = try? PhotoRegionIndex.build(records: all.filter {
                ReviewLocationLogic.canNavigate(hasLocation: $0.hasLocation,
                                               latitude: $0.latitude, longitude: $0.longitude)
            }, hidden: [])
            regionIndexContainer = context.container
            regionIndexRevision = revision
        }
        modelIndexContainer = context.container
        modelIndexRevision = revision
        indexBuilt = true
        #if DEBUG
        MapDebugLog.log("PhotoStore 索引重建: \(all.count) 张照片 \(String(format: "%.1f", (CACurrentMediaTime() - startedAt) * 1000))ms")
        #endif
    }

    private static func regionIndexIsCurrent(_ container: ModelContainer) -> Bool {
        regionIndex != nil && regionIndexContainer === container
            && regionIndexRevision == DataRevisionStore.snapshot().photo
    }

    static func prepareIndex(in context: ModelContext) async {
        refreshIndexInBackground(in: context)
        await indexRebuild?.value
    }

    static func refreshIndexInBackground(in context: ModelContext) {
        let container = context.container
        let revision = DataRevisionStore.snapshot().photo
        if regionIndexIsCurrent(container) { return }
        indexRebuild?.cancel()
        indexRebuild = Task {
            let prepared = await Task.detached(priority: .userInitiated) {
                buildRegionIndex(container: container)
            }.value
            guard !Task.isCancelled, revision == DataRevisionStore.snapshot().photo,
                  let prepared else { return }
            installRegionIndex(prepared, container: container, revision: revision)
            indexRebuild = nil
        }
    }

    static func installRegionIndex(_ prepared: PhotoRegionIndex, container: ModelContainer, revision: Int) {
        guard revision == DataRevisionStore.snapshot().photo else { return }
        indexedAll.removeAll(keepingCapacity: false)
        indexedByID.removeAll(keepingCapacity: false)
        indexBuilt = false
        regionIndex = prepared
        regionIndexContainer = container
        regionIndexRevision = revision
    }

    static func invalidateIndex() {
        regionIndex = nil
        regionIndexContainer = nil
        modelIndexContainer = nil
        indexBuilt = false
    }

    static func resetLocalState() {
        indexRebuild?.cancel()
        indexRebuild = nil
        UserDefaults.standard.removeObject(forKey: hiddenPhotoIDsKey)
        indexedAll.removeAll(keepingCapacity: false)
        indexedByID.removeAll(keepingCapacity: false)
        regionIndex = nil
        regionIndexContainer = nil
        modelIndexContainer = nil
        indexBuilt = false
    }

    private static func ensureIndex(_ context: ModelContext) {
        guard !indexBuilt || modelIndexContainer !== context.container
                || modelIndexRevision != DataRevisionStore.snapshot().photo else { return }
        rebuildIndex(in: context)
    }

    nonisolated static func hiddenPhotoIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: hiddenPhotoIDsKey) ?? [])
    }

    static func hide(ids: Set<String>, in context: ModelContext) {
        guard !ids.isEmpty else { return }
        var hidden = hiddenPhotoIDs()
        hidden.formUnion(ids)
        UserDefaults.standard.set(Array(hidden), forKey: hiddenPhotoIDsKey)
        let idList = Array(ids)
        for start in stride(from: 0, to: idList.count, by: 500) {
            let chunk = Array(idList[start..<min(start + 500, idList.count)])
            let rows = (try? context.fetch(FetchDescriptor<PhotoRecord>(
                predicate: #Predicate { chunk.contains($0.localIdentifier) }))) ?? []
            for record in rows { context.delete(record) }
        }
        do { try context.save() } catch { return }
        invalidateIndex()
        DataRevisionStore.commit([.photo, .stats], reason: "PhotoStore.hide")
    }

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
        case .full: .absentFromFullLibrary
        case .limited: .outsideLimitedSelection
        case .unavailable: .permissionUnavailable
        }
    }

    nonisolated static func pendingGeocodeInBackground(container: ModelContainer,
                                                       limit: Int) -> [PendingGeocodePhoto] {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<PhotoRecord>(predicate: #Predicate { $0.regionState == 0 && $0.hasLocation })
        descriptor.fetchLimit = limit
        guard let rows = try? context.fetch(descriptor), !rows.isEmpty else { return [] }
        let hidden = hiddenPhotoIDs()
        var unavailable: Set<String> = []
        if context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" }) {
            let available = PhotoLibraryVisibility.available.rawValue
            let entries = (try? context.fetch(FetchDescriptor<PhotoLibraryIndexEntry>(
                predicate: #Predicate { $0.visibilityRaw != available }))) ?? []
            unavailable = Set(entries.map(\.localIdentifier))
        }
        return rows.compactMap { row in
            guard !hidden.contains(row.localIdentifier), !unavailable.contains(row.localIdentifier),
                  ReviewLocationLogic.canNavigate(hasLocation: row.hasLocation,
                                                  latitude: row.latitude, longitude: row.longitude)
            else { return nil }
            return PendingGeocodePhoto(id: row.localIdentifier, latitude: row.latitude,
                                       longitude: row.longitude)
        }
    }

    nonisolated static func applyRegionInBackground(country: String?, province: String?, city: String?,
                                                    district: String?, state: Int, ids: [String],
                                                    container: ModelContainer) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            let rows = (try? context.fetch(FetchDescriptor<PhotoRecord>(
                predicate: #Predicate { chunk.contains($0.localIdentifier) }))) ?? []
            for row in rows {
                if state == 1 {
                    row.countryName = country
                    row.provinceName = province
                    row.cityName = city
                    row.districtName = district
                }
                row.regionState = state
            }
        }
        do { try context.save() } catch {
            appLog.error("[Region] 地区结果保存失败：\(error.localizedDescription, privacy: .public)")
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

    nonisolated private static func unavailablePhotoIDs(in context: ModelContext) -> Set<String> {
        guard context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" })
        else { return [] }
        let available = PhotoLibraryVisibility.available.rawValue
        let entries = (try? context.fetch(FetchDescriptor<PhotoLibraryIndexEntry>(
            predicate: #Predicate { $0.visibilityRaw != available }))) ?? []
        return Set(entries.map(\.localIdentifier))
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

    static func records(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        if indexBuilt, modelIndexContainer === context.container,
           modelIndexRevision == DataRevisionStore.snapshot().photo { return ids.compactMap { indexedByID[$0] } }
        return recordsInBackground(ids: ids, in: context)
    }

    static func photos(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        if !regionIndexIsCurrent(context.container) { rebuildIndex(in: context) }
        return records(ids: regionIndex?.photoIDs[level]?[regionName] ?? [], in: context)
    }

    static func regions(level: String, in context: ModelContext) -> [(name: String, count: Int, lat: Double, lon: Double)] {
        if !regionIndexIsCurrent(context.container) { rebuildIndex(in: context) }
        return (regionIndex?.regions[level] ?? []).map { ($0.name, $0.count, $0.latitude, $0.longitude) }
    }

    static func finestRegionWithPhotos(region: RegionInfo, in context: ModelContext) -> (level: String, name: String)? {
        for level in [RegionLevel.district, RegionLevel.city, RegionLevel.province, RegionLevel.country] {
            guard let name = region.name(at: level) else { continue }
            if !photos(level: level, regionName: name, in: context).isEmpty {
                return (level, name)
            }
        }
        return nil
    }

    static func randomRegion(level: String, excluding: String, recent: [String], in context: ModelContext) -> String? {
        let candidates = regions(level: level, in: context).map(\.name)
        return randomCandidate(candidates, excluding: excluding, recent: recent)
    }

    static func centroid(level: String, regionName: String, in context: ModelContext) -> CLLocationCoordinate2D? {
        let regions = regions(level: level, in: context)
        guard let r = regions.first(where: { $0.name == regionName }) else { return nil }
        return CLLocationCoordinate2D(latitude: r.lat, longitude: r.lon)
    }

    static func pendingGeocode(in context: ModelContext) -> [PhotoRecord] {
        let hidden = hiddenPhotoIDs().union(unavailablePhotoIDs(in: context))
        var descriptor = FetchDescriptor<PhotoRecord>(predicate: #Predicate { $0.regionState == 0 })
        descriptor.fetchLimit = 60 + hidden.count
        return Array(((try? context.fetch(descriptor)) ?? []).filter {
            !hidden.contains($0.localIdentifier) && ReviewLocationLogic.canNavigate(
                hasLocation: $0.hasLocation, latitude: $0.latitude, longitude: $0.longitude)
        }.prefix(60))
    }

    static func pendingThumbnails(in context: ModelContext) -> [PhotoRecord] {
        let hidden = hiddenPhotoIDs()
        var descriptor = FetchDescriptor<PhotoRecord>(predicate: #Predicate { $0.thumbState == 0 })
        descriptor.fetchLimit = 200 + hidden.count
        return Array(((try? context.fetch(descriptor)) ?? []).filter { !hidden.contains($0.localIdentifier) }.prefix(200))
    }

    nonisolated static func recordsInBackground(ids: [String], in context: ModelContext) -> [PhotoRecord] {
        guard !ids.isEmpty else { return [] }
        let hidden = hiddenPhotoIDs().union(unavailablePhotoIDs(in: context))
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

    nonisolated static func photosInBackground(level: String, regionName: String, in context: ModelContext) -> [PhotoRecord] {
        mapPhotosInBackground(in: context)
            .filter { $0.regionName(at: level) == regionName }
            .sorted { $0.timestamp < $1.timestamp }
    }
}
