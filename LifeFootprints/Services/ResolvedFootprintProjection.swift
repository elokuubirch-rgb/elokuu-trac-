import Foundation

/// Shared by exact full-history and recent-window reads. Display source and
/// suppression semantics must not change between startup and the final map.
enum ResolvedFootprintProjection {
    static func load(from points: [ResolvedTrajectoryPoint], matching originals: Set<String>) -> (
        snapshots: [FootprintSnapshot], matchedOriginalIDs: Set<String>, metadataCount: Int
    ) {
        var pool = FootprintSnapshotMetadataPool()
        var snapshots: [FootprintSnapshot] = []
        snapshots.reserveCapacity(points.count)
        var matched = Set<String>()
        for resolved in points {
            if originals.contains(resolved.point.id) { matched.insert(resolved.point.id) }
            let source: String
            switch resolved.source {
            case .healthWorkout: source = FootprintSource.health.rawValue
            case .coreLocation: source = FootprintSource.gps.rawValue
            case .imported: source = FootprintSource.csv.rawValue
            case .inferred: source = FootprintSource.manual.rawValue
            }
            let metadata = pool.metadata(source: source, trajectoryID: resolved.trajectoryID,
                sessionID: resolved.sessionID, segmentID: resolved.segmentID,
                isSuppressedDuplicate: resolved.suppressedByTrajectoryID != nil,
                suppressedBySource: resolved.suppressedBySource?.rawValue,
                connectionEligible: resolved.point.horizontalAccuracy.map {
                    $0.isFinite && $0 >= 0 && $0 <= TrackConnectionPolicy.maximumConnectionAccuracy
                } ?? true)
            snapshots.append(FootprintSnapshot(lat: resolved.point.latitude,
                lon: resolved.point.longitude, t: resolved.point.timestamp, metadata: metadata))
        }
        return (snapshots, matched, pool.count)
    }
}
