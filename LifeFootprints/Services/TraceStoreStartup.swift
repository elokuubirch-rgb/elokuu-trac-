import Foundation
import SwiftData

enum TraceStoreStartup {
    static func transactionDirectory(for store: URL) -> URL {
        store.deletingLastPathComponent()
            .appendingPathComponent("Trace-restore-transaction", isDirectory: true)
    }

    static func open(configuration: ModelConfiguration = ModelConfiguration(),
                     defaults: UserDefaults = .standard,
                     finalizeRestore: () throws -> Void = {}) throws -> ModelContainer {
        if !configuration.isStoredInMemoryOnly {
            reclaimSpaceIfNeeded(store: configuration.url, defaults: defaults)
            return try TraceRestoreCoordinator.open(configuration: configuration,
                                                    defaults: defaults, finalize: finalizeRestore)
        }
        return try TraceModelContainer.make(configuration: configuration)
    }

    static func reclaimSpaceIfNeeded(store: URL, defaults: UserDefaults) {
        guard defaults.bool(forKey: WorkoutRouteCompaction.vacuumPendingKey) else { return }
        let files = FileManager.default
        guard files.fileExists(atPath: store.path),
              !files.fileExists(atPath: transactionDirectory(for: store).path),
              !files.fileExists(atPath: TraceRestoreRequest.directory(for: store).path) else { return }
        let available = (try? store.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        let outcome = SQLiteStoreMaintenance.vacuumIfWorthwhile(
            at: store, availableBytes: available)
        switch outcome {
        case .vacuumed(let before, let after):
            defaults.set(false, forKey: WorkoutRouteCompaction.vacuumPendingKey)
            appLog.info("[Store] 已回收空间 \(before.fileBytes) -> \(after.fileBytes) 字节")
            RecordingDiagnostics.shared.record(
                "storeVacuum",
                values: ["beforeBytes": Double(before.fileBytes), "afterBytes": Double(after.fileBytes)])
        case .skippedNotWorthwhile:
            defaults.set(false, forKey: WorkoutRouteCompaction.vacuumPendingKey)
        case .skippedInsufficientSpace(let footprint):
            appLog.info("[Store] 磁盘空间不足，暂不回收 \(footprint.reclaimableBytes) 字节")
        case .failed(let reason):
            appLog.error("[Store] 回收空间失败 \(reason)")
        }
    }
}
