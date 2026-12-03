import Foundation
import SwiftData

extension Notification.Name {
    static let localDataReset = Notification.Name("localDataReset")
}

@MainActor
enum DataManagementService {
    static func resetAllLocalData(in context: ModelContext,
                                  recording: RecordingRecoveryCoordinator? = RecordingServices.coordinator) async throws {
        let imports = LocalImportCoordinator.shared
        let resetToken = try imports.beginReset()
        defer { imports.finishReset(resetToken) }
        try await recording?.beginReset()
        await LocationService.shared.prepareForLocalDataReset()
        await HealthKitSyncCoordinator.shared.prepareForLocalDataReset()
        await imports.waitForActiveWrites()

        do {
            try context.delete(model: WorkoutRoutePoint.self)
            try context.delete(model: WorkoutRouteRecord.self)
            try context.delete(model: WorkoutRecord.self)
            try context.delete(model: PhotoRecord.self)
            try context.delete(model: FootprintPoint.self)
            try context.delete(model: RecordingCommitReceipt.self)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }

        RecordingHealthStore.shared.reset()
        ReviewHistoryStore.reset()
        ReviewSessionPersistence.reset()
        PhotoStore.resetLocalState()
        HealthKitService.resetLocalSyncState()
        MapSourceStore.reset()
        UserDefaults.standard.set("standard", forKey: "mapType")
        UserDefaults.standard.removeObject(forKey: "reviewGroupSize")

        PhotoThumbnailGenerator.clearLocalCache()
        PersistentTrajectoryCache.shared.clear()
        MapDisplaySnapshotStore.shared.clear()
        StatsSnapshotStore.shared.clear()
        PhotoTrajectoryAssociationStore.shared.clear()
        PersistentRouteLODCache.shared.clear()
        TrajectoryResolutionCache.shared.invalidate()
        SnapshotCache.reset()
        await StatsClusterRevisionCache.shared.reset()

        DataRevisionStore.commit([.trajectory, .photo, .place, .stats],
                                 reason: "DataManagementService.resetAllLocalData")
        try await recording?.finishReset()
        NotificationCenter.default.post(name: .localDataReset, object: nil)
    }
}
