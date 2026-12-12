import Foundation
import SwiftData

extension Notification.Name {
    static let localDataReset = Notification.Name("localDataReset")
}

@MainActor
enum DataManagementService {
    nonisolated private static let deleteBatchSize = 5_000

    nonisolated private static func deleteInBatches<Model: PersistentModel>(
        _ type: Model.Type, container: ModelContainer
    ) throws {
        while true {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var descriptor = FetchDescriptor<Model>()
            descriptor.fetchLimit = deleteBatchSize
            let rows = try context.fetch(descriptor)
            if rows.isEmpty { return }
            for row in rows { context.delete(row) }
            do { try context.save() } catch { context.rollback(); throw error }
        }
    }

    static func resetAllLocalData(in context: ModelContext,
                                  recording: RecordingRecoveryCoordinator? = RecordingServices.coordinator) async throws {
        let imports = LocalImportCoordinator.shared
        let resetToken = try imports.beginReset()
        defer { imports.finishReset(resetToken) }
        try await recording?.beginReset()
        await LocationService.shared.prepareForLocalDataReset()
        await HealthKitSyncCoordinator.shared.prepareForLocalDataReset()
        PhotoIndexSyncService.shared?.stopAutomaticSync()
        await imports.waitForActiveWrites()

        if let configuration = context.container.configurations.first, !configuration.isStoredInMemoryOnly {
            try TraceRestoreRequest.cancel(for: configuration.url)
        }

        let container = context.container
        let names = Set(container.schema.entities.map(\.name))
        try await Task.detached(priority: .userInitiated) {
            try deleteInBatches(WorkoutRoutePoint.self, container: container)
            if names.contains("WorkoutRouteTrack") {
                try deleteInBatches(WorkoutRouteTrack.self, container: container)
            }
            try deleteInBatches(FootprintPoint.self, container: container)
            try deleteInBatches(RecordingCommitReceipt.self, container: container)
            if names.contains("LocationObservation") {
                try deleteInBatches(LocationProcessingDecision.self, container: container)
                try deleteInBatches(LocationObservation.self, container: container)
            }
            if names.contains("PhotoLibraryIndexEntry") {
                try deleteInBatches(PhotoLibraryIndexEntry.self, container: container)
            }
        }.value

        do {
            try ReviewHistoryPersistence.reset(in: context) {
                if context.container.schema.entities.contains(where: { $0.name == "DayUserRecord" }) {
                    try context.delete(model: DayUserRecord.self)
                }
                if context.container.schema.entities.contains(where: { $0.name == "PhotoLibraryIndexEntry" }) {
                    try context.delete(model: PhotoLibraryIndexEntry.self)
                    try context.delete(model: PhotoLibraryIndexCheckpoint.self)
                }
                if context.container.schema.entities.contains(where: { $0.name == "LocationObservation" }) {
                    try context.delete(model: LocationProcessingDecision.self)
                    try context.delete(model: LocationObservation.self)
                    try context.delete(model: ObservationCapacityLedger.self)
                }
                if context.container.schema.entities.contains(where: { $0.name == "WorkoutRouteTrack" }) {
                    try context.delete(model: WorkoutRouteTrack.self)
                }
                try context.delete(model: WorkoutRoutePoint.self)
                try context.delete(model: WorkoutRouteRecord.self)
                try context.delete(model: WorkoutRecord.self)
                try context.delete(model: PhotoRecord.self)
                try context.delete(model: FootprintPoint.self)
                try context.delete(model: RecordingCommitReceipt.self)
            }
        } catch {
            context.rollback()
            throw error
        }

        ObservationEvidenceStore.shared.didReset()
        RecordingHealthStore.shared.reset()
        ReviewHistoryStore.reset()
        ReviewSessionPersistence.reset()
        UserDefaults.standard.removeObject(forKey: "dayReviewSession.v1")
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

        DataRevisionStore.commit([.trajectory, .photo, .place, .stats, .evidence],
                                 reason: "DataManagementService.resetAllLocalData")
        try await recording?.finishReset()
        NotificationCenter.default.post(name: .localDataReset, object: nil)
    }
}
