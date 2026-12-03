import Foundation
import SwiftData

enum TraceStoreStartup {
    static func transactionDirectory(for store: URL) -> URL {
        store.deletingLastPathComponent()
            .appendingPathComponent("Trace-restore-transaction", isDirectory: true)
    }

    @MainActor
    static func open(configuration: ModelConfiguration = ModelConfiguration(),
                     defaults: UserDefaults = .standard,
                     finalizeRestore: () throws -> Void = {}) throws -> ModelContainer {
        if !configuration.isStoredInMemoryOnly {
            return try TraceRestoreCoordinator.open(configuration: configuration,
                                                    defaults: defaults, finalize: finalizeRestore)
        }
        return try TraceModelContainer.make(configuration: configuration)
    }
}
