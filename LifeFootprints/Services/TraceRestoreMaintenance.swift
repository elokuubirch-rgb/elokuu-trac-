import Foundation

@MainActor
enum TraceRestoreMaintenance {
    static func finish() throws {
        guard PersistentTrackSpool.shared.removeAll() else { throw CocoaError(.fileWriteUnknown) }
        HealthKitService.resetLocalSyncState()
        PhotoThumbnailGenerator.clearLocalCache()
        PersistentTrajectoryCache.shared.clear()
        MapDisplaySnapshotStore.shared.clear()
        StatsSnapshotStore.shared.clear()
        PhotoTrajectoryAssociationStore.shared.clear()
        PersistentRouteLODCache.shared.clear()
        TrajectoryResolutionCache.shared.invalidate()
        SnapshotCache.reset()
        PhotoStore.invalidateIndex()
        DataRevisionStore.commit([.trajectory, .photo, .place, .stats, .evidence], reason: "Trace.restore")
    }
}
