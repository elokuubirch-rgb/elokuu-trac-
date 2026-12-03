import Foundation
import SwiftData
import MapKit

/// Photo-only refreshes read photo records and reuse associations. They never
/// rebuild footprint snapshots, statistics, road matching, or derived route layers.
enum MapPhotoLayerLoader {
    struct Result {
        let index: ClusterIndex
        let region: MKCoordinateRegion?
        let regions: PhotoRegionIndex
        let photoCount: Int
        let regionCount: Int
        let exact: Int
        let snapped: Int
        let interpolated: Int
        let kept: Int
    }

    static func load(container: ModelContainer, scope: MapTimeScope,
                     trajectoryRevision: Int, safetyRevision: Int,
                     resolution suppliedResolution: TrajectoryResolution? = nil,
                     fallbackSnapshots: [FootprintSnapshot] = [],
                     associations store: PhotoTrajectoryAssociationStore = .shared,
                     loadResolution: (() throws -> TrajectoryResolution)? = nil) throws -> Result {
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let rows = try context.fetch(FetchDescriptor<PhotoRecord>())
        let photos = rows.filter { scope.contains($0.timestamp) }
        let allMatchable = rows.filter { $0.regionState == 1 }
        let matchable = photos.filter { $0.regionState == 1 }
        let photoByID = Dictionary(uniqueKeysWithValues: matchable.map { ($0.localIdentifier, $0) })
        try Task.checkCancellation()
        // Keep valid associations outside the selected time range as well. Switching
        // years must not evict them and force another full trajectory cache decode.
        let lookup = store.lookup(photos: allMatchable, safetyRevision: safetyRevision)
        let missingPhotoIDs = lookup.missingPhotoIDs.intersection(photoByID.keys)
        var records = lookup.reusableRecords
        let trails: TrailIndex?
        if missingPhotoIDs.isEmpty {
            trails = nil
            #if DEBUG
            PerformanceDiagnostics.count("PhotoAssociation.cacheHit", by: matchable.count)
            #endif
        } else {
            // New/changed photos retain exact accuracy, confidence and source priority.
            // A removal or a region-name update with reusable associations skips this.
            let resolution = suppliedResolution ?? (try? (loadResolution ?? {
                let queries = missingPhotoIDs.compactMap { id -> PersistentTrajectoryCache.PhotoQuery? in
                    guard let photo = photoByID[id] else { return nil }
                    return .init(latitude: photo.latitude, longitude: photo.longitude, timestamp: photo.timestamp)
                }
                if let local = PersistentTrajectoryCache.shared.loadForPhotoMatching(
                    dataRevision: trajectoryRevision, queries: queries) { return local }
                return try TrajectoryRepository(container: container).loadResolved()
            })())
            try Task.checkCancellation()
            var points: [TrailPoint] = []
            if let resolution {
                points.reserveCapacity(resolution.points.count)
                for (offset, resolved) in resolution.points.enumerated() {
                    if offset.isMultiple(of: 1_024) { try Task.checkCancellation() }
                    guard resolved.suppressedByTrajectoryID == nil else { continue }
                    points.append(TrailPoint(
                        lat: resolved.point.latitude, lon: resolved.point.longitude,
                        t: resolved.point.timestamp.timeIntervalSince1970,
                        source: resolved.source, trajectoryID: resolved.trajectoryID,
                        sessionID: resolved.sessionID, segmentID: resolved.segmentID,
                        horizontalAccuracy: resolved.point.horizontalAccuracy,
                        confidence: resolved.confidence, originalPointID: resolved.point.id))
                }
            } else {
                for (offset, snapshot) in fallbackSnapshots.enumerated() {
                    if offset.isMultiple(of: 1_024) { try Task.checkCancellation() }
                    let source: TrajectorySource
                    if snapshot.source == FootprintSource.health.rawValue { source = .healthWorkout }
                    else if snapshot.source == FootprintSource.csv.rawValue,
                            snapshot.trajectoryID != nil { source = .imported }
                    else if snapshot.source == FootprintSource.gps.rawValue { source = .coreLocation }
                    else { continue }
                    points.append(TrailPoint(lat: snapshot.lat, lon: snapshot.lon,
                        t: snapshot.t.timeIntervalSince1970, source: source,
                        trajectoryID: snapshot.trajectoryID, sessionID: snapshot.sessionID,
                        segmentID: snapshot.segmentID))
                }
            }
            try Task.checkCancellation()
            #if DEBUG
            trails = PerformanceDiagnostics.measure("TrailIndex.build", metadata: "points=\(points.count)") {
                TrailIndex(points: points)
            }
            PerformanceDiagnostics.count("PhotoAssociation.cacheMiss", by: missingPhotoIDs.count)
            #else
            trails = TrailIndex(points: points)
            #endif
        }
        TrajectoryResolutionCache.shared.discardTransientValue(for: trajectoryRevision)
        try Task.checkCancellation()
        var exact = 0, snapped = 0, interpolated = 0, kept = 0
        func count(_ match: TrailSnapResult) {
            switch match.kind {
            case .exact: exact += 1
            case .snapped: snapped += 1
            case .interpolated: interpolated += 1
            case .kept: kept += 1
            }
        }
        func capture(_ photoID: String, _ match: TrailSnapResult) {
            guard let photo = photoByID[photoID] else { return }
            records[photoID] = PhotoTrajectoryAssociationRecord(photo: photo, result: match)
        }
        let index: ClusterIndex
        #if DEBUG
        index = try PerformanceDiagnostics.measure("PhotoCluster.generation", metadata: "photos=\(photos.count)") {
            try ClusterIndex.buildCancellable(records: photos, trails: trails,
                associations: lookup.matches, onSnap: count, onAssociation: capture)
        }
        #else
        index = try ClusterIndex.buildCancellable(records: photos, trails: trails,
            associations: lookup.matches, onSnap: count, onAssociation: capture)
        #endif
        try Task.checkCancellation()
        _ = store.save(records: records, safetyRevision: safetyRevision)
        let regions = try PhotoRegionIndex.build(records: rows, hidden: PhotoStore.hiddenPhotoIDs())
        let photoRegion = MapScreen.boundsRegion(index.single.map { FootprintSnapshot(lat: $0.lat, lon: $0.lon, t: Date()) })
        return Result(index: index, region: photoRegion, regions: regions, photoCount: photos.count, regionCount: matchable.count,
                      exact: exact, snapped: snapped, interpolated: interpolated, kept: kept)
    }
}
