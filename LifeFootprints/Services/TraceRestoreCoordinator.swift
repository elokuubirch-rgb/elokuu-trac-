import Foundation
import SwiftData

/// Runs only at cold startup, before the app exposes a container to any producer.
enum TraceRestoreCoordinator {
    enum Step { case installed, userStateApplied, confirmed }
    private struct State: Codable {
        let before: TraceRestoreUserState
        let after: TraceRestoreUserState
    }

    @MainActor
    static func open(configuration: ModelConfiguration, defaults: UserDefaults,
                     finalize: () throws -> Void,
                     afterStep: ((Step) throws -> Void)? = nil) throws -> ModelContainer {
        let files = FileManager.default
        let live = configuration.url
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        let request = TraceRestoreRequest.directory(for: live)
        let stateURL = transaction.appendingPathComponent("user-state.json")

        if files.fileExists(atPath: transaction.path) {
            if files.fileExists(atPath: stateURL.path) {
                let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))
                let confirmed = try TraceRestoreStoreSwap.isConfirmed(in: transaction)
                if confirmed {
                    try state.after.apply(to: defaults)
                    try finalize()
                } else {
                    // Do not change preferences if the database rollback cannot be completed.
                    try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: live, in: transaction, cleanup: false)
                    try state.before.apply(to: defaults)
                    defaults.set("rolledBack", forKey: "traceRestoreLastOutcome")
                    try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: live, in: transaction)
                }
                if confirmed {
                    try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: live, in: transaction)
                    defaults.set("completed", forKey: "traceRestoreLastOutcome")
                }
            } else {
                guard files.fileExists(atPath: transaction.appendingPathComponent("journal.json").path) else {
                    throw TraceRestoreStoreSwap.Failure.missingJournal
                }
                try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: live, in: transaction)
            }
        }

        guard files.fileExists(atPath: request.path) else {
            return try makeContainer(configuration)
        }
        let payload = try TraceRestoreRequest.read(in: request)
        let state = try State(before: TraceRestoreUserState(defaults: defaults), after: payload.userState)
        try TraceRestoreStoreSwap.stage(preparedStore: request.appendingPathComponent("sealed.store"),
                                        liveStore: live, in: transaction,
                                        userState: JSONEncoder().encode(state))
        // A consumed request is not retried automatically after an interrupted restore.
        try TraceRestoreRequest.cancel(for: live)
        try TraceRestoreStoreSwap.install(liveStore: live, in: transaction)
        try afterStep?(.installed)
        let container = try makeContainer(configuration)
        try prepareHistoryIfNeeded(container, history: payload.userState.reviewHistory)
        try audit(container, manifest: payload.manifest, history: payload.userState.reviewHistory)
        try state.after.apply(to: defaults)
        try afterStep?(.userStateApplied)
        try TraceRestoreStoreSwap.confirm(in: transaction, cleanup: false)
        try afterStep?(.confirmed)
        // Finalization is idempotent, and occurs before any new samples can be accepted.
        try finalize()
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: live, in: transaction)
        defaults.set("completed", forKey: "traceRestoreLastOutcome")
        return container
    }

    private static func makeContainer(_ configuration: ModelConfiguration) throws -> ModelContainer {
        try TraceModelContainer.make(configuration: configuration)
    }

    private static func prepareHistoryIfNeeded(_ container: ModelContainer,
                                              history: [String: ReviewHistoryEntry]) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard try context.fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()) == 0 else { return }
        // Requests sealed by V3 have their history in the journal only. Populate the
        // installed candidate from that payload before confirmation, never live defaults.
        do {
            try ReviewHistoryPersistence.replace(history, in: context)
            try context.save()
        } catch { context.rollback(); throw error }
    }

    private static func audit(_ container: ModelContainer, manifest: TraceBackupManifest,
                              history: [String: ReviewHistoryEntry]) throws {
        let context = ModelContext(container)
        let expected = Dictionary(uniqueKeysWithValues: manifest.sections.map { ($0.name, $0.recordCount) })
        guard try context.fetchCount(FetchDescriptor<FootprintPoint>()) == expected["footprints.jsonl"],
              try context.fetchCount(FetchDescriptor<PhotoRecord>()) == expected["photos.jsonl"],
              try context.fetchCount(FetchDescriptor<WorkoutRecord>()) == expected["workouts.jsonl"],
              try context.fetchCount(FetchDescriptor<WorkoutRouteRecord>()) == expected["workout-routes.jsonl"],
              try context.fetchCount(FetchDescriptor<WorkoutRoutePoint>()) == expected["workout-points.jsonl"],
              try context.fetchCount(FetchDescriptor<ReviewHistoryRecord>()) == expected["review-history.jsonl"],
              try context.fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()) == 1,
              try context.fetchCount(FetchDescriptor<LocationObservation>()) == (expected["observations.jsonl"] ?? 0),
              try context.fetchCount(FetchDescriptor<LocationProcessingDecision>()) == (expected["processing-decisions.jsonl"] ?? 0),
              try context.fetchCount(FetchDescriptor<DayUserRecord>()) == (expected["day-records.jsonl"] ?? 0) else {
            throw TraceRestorePreparation.Failure.countMismatch
        }
        let rows = try context.fetch(FetchDescriptor<ReviewHistoryRecord>())
        let actual = Dictionary(uniqueKeysWithValues: rows.map {
            ($0.localIdentifier, ReviewHistoryEntry(lastReviewedAt: $0.lastReviewedAt, reviewCount: $0.reviewCount))
        })
        guard actual == history else { throw TraceRestorePreparation.Failure.countMismatch }
    }
}
