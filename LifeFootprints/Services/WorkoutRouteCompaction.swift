import Foundation
import SwiftData

enum WorkoutRouteCompaction {
    struct Outcome: Equatable {
        var compactedRoutes = 0
        var failedRoutes = 0
        var pointsRemoved = 0
        var payloadBytes = 0
        var remainingRoutes = 0
        var stoppedEarly = false
    }

    static let progressKey = "workoutRouteCompaction.progress"
    static let vacuumPendingKey = "workoutRouteCompaction.vacuumPending"

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        private var running = false
        func set() { lock.withLock { value = true } }
        func get() -> Bool { lock.withLock { value } }
        func begin() -> Bool {
            lock.withLock {
                guard !running else { return false }
                running = true
                value = false
                return true
            }
        }
        func end() { lock.withLock { running = false } }
    }

    private static let stopFlag = StopFlag()

    static func requestStop() { stopFlag.set() }

    private static var shouldStop: Bool { stopFlag.get() }

    static func schedule(container: ModelContainer, after delay: TimeInterval = 20) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            runIfNeeded(container: container)
        }
    }

    @discardableResult
    static func runIfNeeded(container: ModelContainer,
                            defaults: UserDefaults = .standard,
                            pauseBetweenRoutes: TimeInterval = 0.05) -> Outcome {
        guard stopFlag.begin() else { return Outcome() }
        defer { stopFlag.end() }
        return runLocked(container: container, defaults: defaults, pauseBetweenRoutes: pauseBetweenRoutes)
    }

    private static func runLocked(container: ModelContainer,
                                  defaults: UserDefaults,
                                  pauseBetweenRoutes: TimeInterval) -> Outcome {
        var outcome = Outcome()
        let inventory = ModelContext(container)
        inventory.autosaveEnabled = false
        guard WorkoutRouteStore.supportsTracks(inventory) else { return outcome }
        var probe = FetchDescriptor<WorkoutRoutePoint>(predicate: #Predicate { $0.routeID != nil })
        probe.fetchLimit = 1
        guard ((try? inventory.fetch(probe)) ?? []).isEmpty == false else { return outcome }

        let candidates = candidateRouteIDs(in: inventory)
        outcome.remainingRoutes = candidates.count
        for routeID in candidates {
            if shouldStop { outcome.stoppedEarly = true; break }
            let result = DatabaseHeavyWorkGate.withExclusiveAccess("WorkoutRouteCompaction") {
                autoreleasepool { compact(routeID: routeID, container: container) }
            }
            switch result {
            case .compacted(let removed, let bytes):
                outcome.compactedRoutes += 1
                outcome.pointsRemoved += removed
                outcome.payloadBytes += bytes
                outcome.remainingRoutes -= 1
            case .nothingToDo:
                outcome.remainingRoutes -= 1
            case .failed:
                outcome.failedRoutes += 1
            }
            if pauseBetweenRoutes > 0 { Thread.sleep(forTimeInterval: pauseBetweenRoutes) }
        }

        if outcome.pointsRemoved > 0 {
            pruneHistory(container: container)
            defaults.set(true, forKey: vacuumPendingKey)
        }
        persist(outcome, defaults: defaults)
        RecordingDiagnostics.shared.record(
            "routeCompaction",
            values: ["compactedRoutes": Double(outcome.compactedRoutes),
                     "failedRoutes": Double(outcome.failedRoutes),
                     "pointsRemoved": Double(outcome.pointsRemoved),
                     "payloadBytes": Double(outcome.payloadBytes),
                     "remainingRoutes": Double(max(0, outcome.remainingRoutes))],
            flags: ["stoppedEarly": outcome.stoppedEarly])
        return outcome
    }

    private static func pruneHistory(container: ModelContainer) {
        guard #available(iOS 18.0, macOS 15.0, *) else { return }
        DatabaseHeavyWorkGate.withExclusiveAccess("WorkoutRouteCompaction.history") {
            let context = ModelContext(container)
            let cutoff = Date()
            var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
            descriptor.predicate = #Predicate { $0.timestamp < cutoff }
            do {
                try context.deleteHistory(descriptor)
            } catch {
                appLog.error("[Store] 清理变更历史失败: \(error.localizedDescription)")
            }
        }
    }

    private enum RouteResult {
        case compacted(removed: Int, bytes: Int)
        case nothingToDo
        case failed
    }

    private static func candidateRouteIDs(in context: ModelContext) -> [String] {
        var ids = Set<String>()
        for record in (try? context.fetch(FetchDescriptor<WorkoutRouteRecord>())) ?? [] {
            ids.insert(record.routeID)
        }
        let starts = (try? context.fetch(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.pointIndex == 0 }))) ?? []
        for row in starts {
            if let routeID = row.routeID { ids.insert(routeID) }
        }
        return ids.sorted()
    }

    private static func compact(routeID: String, container: ModelContainer) -> RouteResult {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var insertedTrack = false
        do {
            let rows = try WorkoutRouteStore.orderedRows(routeID: routeID, in: context)
            guard let first = rows.first else { return .nothingToDo }
            let values = rows.map(WorkoutRouteStore.value(from:))

            if let existing = WorkoutRouteStore.track(routeID: routeID, in: context) {
                guard WorkoutRouteStore.verify(values, against: existing.payload),
                      existing.pointCount == values.count else {
                    appLog.error("[RouteCompaction] 已有路线块与点不一致，保留点 \(routeID)")
                    return .failed
                }
                try deleteRows(routeID: routeID, container: container)
                return .compacted(removed: values.count, bytes: 0)
            }

            guard let track = WorkoutRouteStore.makeTrack(
                routeID: routeID, workoutID: first.workoutID, points: values) else {
                appLog.error("[RouteCompaction] 路线无法编码，保留点 \(routeID)")
                return .failed
            }
            let payloadBytes = track.payload.count
            context.insert(track)
            try context.save()
            insertedTrack = true

            let verifier = ModelContext(container)
            verifier.autosaveEnabled = false
            guard let stored = WorkoutRouteStore.track(routeID: routeID, in: verifier),
                  stored.pointCount == values.count,
                  WorkoutRouteStore.verify(values, against: stored.payload) else {
                try removeTrack(routeID: routeID, container: container)
                appLog.error("[RouteCompaction] 路线块校验失败，保留点 \(routeID)")
                return .failed
            }

            try deleteRows(routeID: routeID, container: container)
            return .compacted(removed: values.count, bytes: payloadBytes)
        } catch {
            context.rollback()
            if insertedTrack { try? removeTrack(routeID: routeID, container: container) }
            appLog.error("[RouteCompaction] 路线压缩失败 \(routeID): \(error.localizedDescription)")
            return .failed
        }
    }

    private static func deleteRows(routeID: String, container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try context.delete(model: WorkoutRoutePoint.self,
                           where: #Predicate { $0.routeID == routeID })
        try context.save()
    }

    private static func removeTrack(routeID: String, container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try context.delete(model: WorkoutRouteTrack.self,
                           where: #Predicate { $0.routeID == routeID })
        try context.save()
    }

    private static func persist(_ outcome: Outcome, defaults: UserDefaults) {
        var progress = defaults.dictionary(forKey: progressKey) ?? [:]
        func add(_ key: String, _ value: Int) {
            progress[key] = ((progress[key] as? Int) ?? 0) + value
        }
        add("compactedRoutes", outcome.compactedRoutes)
        add("pointsRemoved", outcome.pointsRemoved)
        add("payloadBytes", outcome.payloadBytes)
        progress["failedRoutes"] = outcome.failedRoutes
        progress["remainingRoutes"] = max(0, outcome.remainingRoutes)
        progress["updatedAt"] = Date().timeIntervalSince1970
        defaults.set(progress, forKey: progressKey)
    }
}
