import Foundation
import SwiftData

enum TrajectoryCachePublicationPolicy {
    enum Action { case discard, exact, refreshSeed }

    static func action(readRevision: Int, currentRevision: Int,
                       readSafety: Int, currentSafety: Int) -> Action {
        guard readSafety == currentSafety, currentRevision >= readRevision else { return .discard }
        return currentRevision == readRevision ? .exact : .refreshSeed
    }
}

enum TrajectoryReadPagingPolicy {
    static let batchSize = 5_000

    static func batchCount(forRowCount rowCount: Int) -> Int {
        guard rowCount > 0 else { return 0 }
        return (rowCount + batchSize - 1) / batchSize
    }

    static func maximumMaterializedModels(forRowCount rowCount: Int) -> Int {
        min(max(0, rowCount), batchSize)
    }
}

struct TrajectoryRepository {
    let container: ModelContainer
    let persistentCache: PersistentTrajectoryCache

    init(container: ModelContainer,
         persistentCache: PersistentTrajectoryCache = .shared) {
        self.container = container
        self.persistentCache = persistentCache
    }

    func load() throws -> [Trajectory] {
        let context = ModelContext(container)
        context.autosaveEnabled = false

        #if DEBUG
        if PerformanceDiagnostics.isEnabled {
            let footprintCount = PerformanceDiagnostics.measure(
                "SwiftData.trajectoryFootprint.count") {
                    (try? context.fetchCount(FetchDescriptor<FootprintPoint>(
                        predicate: #Predicate {
                            $0.sourceRaw == "gps" || $0.sourceRaw == "csv"
                        }))) ?? 0
                }
            let routePointCount = PerformanceDiagnostics.measure(
                "SwiftData.workoutRoutePoint.count") {
                    (try? context.fetchCount(FetchDescriptor<WorkoutRoutePoint>())) ?? 0
                }
            let workoutCount = PerformanceDiagnostics.measure("SwiftData.workout.count") {
                (try? context.fetchCount(FetchDescriptor<WorkoutRecord>())) ?? 0
            }
            let workoutRouteCount = PerformanceDiagnostics.measure(
                "SwiftData.workoutRoute.count") {
                    (try? context.fetchCount(FetchDescriptor<WorkoutRouteRecord>())) ?? 0
                }
            let routeStartCount = PerformanceDiagnostics.measure(
                "SwiftData.workoutRoutePoint.routeStart.count") {
                    (try? context.fetchCount(FetchDescriptor<WorkoutRoutePoint>(
                        predicate: #Predicate { $0.pointIndex == 0 }))) ?? 0
                }
            let unorderedRoutePointCount = PerformanceDiagnostics.measure(
                "SwiftData.workoutRoutePoint.unordered.count") {
                    (try? context.fetchCount(FetchDescriptor<WorkoutRoutePoint>(
                        predicate: #Predicate { $0.pointIndex == nil }))) ?? 0
                }
            PerformanceDiagnostics.count("Dataset.trajectoryFootprintRows", by: footprintCount)
            PerformanceDiagnostics.count("Dataset.workoutRoutePointRows", by: routePointCount)
            PerformanceDiagnostics.count("Dataset.workoutRows", by: workoutCount)
            PerformanceDiagnostics.count("Dataset.workoutRoutes", by: workoutRouteCount)
            PerformanceDiagnostics.count("Dataset.workoutRouteStarts", by: routeStartCount)
            PerformanceDiagnostics.count(
                "Dataset.workoutRoutePointsUnordered", by: unorderedRoutePointCount)
            PerformanceDiagnostics.count(
                "Dataset.rawTrajectoryPointRows",
                by: footprintCount + routePointCount)
            PerformanceDiagnostics.flush()
        }
        #endif

        #if DEBUG
        let workouts = try PerformanceDiagnostics.measure("SwiftData.workout.fetch") {
            try context.fetch(FetchDescriptor<WorkoutRecord>())
        }
        #else
        let workouts = try context.fetch(FetchDescriptor<WorkoutRecord>())
        #endif
        let activityByWorkout = Dictionary(workouts.map {
            ($0.healthKitUUID, $0.workoutType)
        }, uniquingKeysWith: { first, _ in first })

        #if DEBUG
        let samples = try PerformanceDiagnostics.measure("SwiftData.trajectoryFootprint.fetch") {
            try collectFootprintSamples(
                predicate: #Predicate { $0.sourceRaw == "gps" || $0.sourceRaw == "csv" })
        }
        #else
        let samples = try collectFootprintSamples(
            predicate: #Predicate { $0.sourceRaw == "gps" || $0.sourceRaw == "csv" })
        #endif
        #if DEBUG
        let footprintSampleCount = samples.auto.count + samples.imported.count
        #endif
        let footprintTrajectories = TrajectoryBuilder.build(
            coreLocation: samples.auto, imported: samples.imported)
        let workoutResult = try loadWorkoutTrajectories(activityByWorkout: activityByWorkout)
        let trajectories = (footprintTrajectories + workoutResult.trajectories)
            .sorted { $0.startTime < $1.startTime }
        #if DEBUG
        PerformanceDiagnostics.count("Dataset.trajectorySamples",
                                     by: footprintSampleCount + workoutResult.rowCount)
        PerformanceDiagnostics.count("Dataset.trajectories", by: trajectories.count)
        #endif
        return trajectories
    }

    private func collectFootprintSamples(
        predicate: Predicate<FootprintPoint>
    ) throws -> (auto: [TrajectorySample], imported: [TrajectorySample]) {
        let samples = try loadFootprintSamples(FetchDescriptor<FootprintPoint>(
            predicate: predicate, sortBy: [SortDescriptor(\.timestamp)]))
        let auto = samples.filter { $0.source == .coreLocation }
        let importedRaw = samples.filter { $0.source == .imported }
        let sessions = ImportedTrajectoryClassifier.sessions(for: importedRaw)
        let imported = importedRaw.compactMap { sample -> TrajectorySample? in
            guard let sessionID = sessions[sample.id] else { return nil }
            return TrajectorySample(
                id: sample.id, source: .imported, sourceIdentifier: "csv",
                sessionID: sessionID, latitude: sample.latitude,
                longitude: sample.longitude, timestamp: sample.timestamp)
        }
        return (auto, imported)
    }

    private static func sample(from row: FootprintPoint) -> TrajectorySample {
        TrajectorySample(
            id: TrajectorySampleIdentity.footprint(
                source: row.sourceRaw, latitude: row.latitude,
                longitude: row.longitude, timestamp: row.timestamp),
            source: row.sourceRaw == FootprintSource.gps.rawValue ? .coreLocation : .imported,
            sourceIdentifier: row.sourceRaw,
            sessionID: row.sessionID, segmentID: row.segmentID,
            latitude: row.latitude, longitude: row.longitude, timestamp: row.timestamp,
            altitude: row.altitude, horizontalAccuracy: row.horizontalAccuracy,
            speed: row.speed, course: row.course)
    }

    func loadIncremental(
        from stale: StaleTrajectoryCacheSnapshot,
        revisionDefaults: UserDefaults = .standard
    ) throws -> TrajectoryResolution? {
        let inventory = ModelContext(container)
        inventory.autosaveEnabled = false
        let routeRecords = try inventory.fetch(FetchDescriptor<WorkoutRouteRecord>())
        let workouts = try inventory.fetch(FetchDescriptor<WorkoutRecord>())
        let unorderedCount = try inventory.fetchCount(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.routeID == nil }))
        guard unorderedCount == 0 else {
            #if DEBUG
            PerformanceDiagnostics.event(
                "TrajectoryIncrementalRefresh.rejected",
                metadata: "reason=legacyRows count=\(unorderedCount)")
            PerformanceDiagnostics.count(
                "TrajectoryIncrementalRefresh.rejected.legacyRows")
            #endif
            return nil
        }

        let activityByWorkout = Dictionary(workouts.map {
            ($0.healthKitUUID, $0.workoutType)
        }, uniquingKeysWith: { first, _ in first })
        let cachedHealth = stale.trajectories.filter { $0.source == .healthWorkout }
        let cachedByWorkout = Dictionary(cachedHealth.map {
            ($0.sessionID, $0)
        }, uniquingKeysWith: { first, _ in first })
        let routeStarts = try inventory.fetch(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.pointIndex == 0 }))
        let recordedRouteIDs = Set(routeRecords.map(\.routeID))
        let trackInfos = WorkoutRouteStore.trackInfos(in: inventory)
        var unrecordedWorkoutIDs = Set(routeStarts.compactMap { row -> String? in
            guard let routeID = row.routeID, !recordedRouteIDs.contains(routeID) else {
                return nil
            }
            return row.workoutID
        })
        unrecordedWorkoutIDs.formUnion(trackInfos.compactMap {
            recordedRouteIDs.contains($0.routeID) ? nil : $0.workoutID
        })
        let currentWorkoutIDs = Set(routeRecords.map(\.workoutID))
            .union(routeStarts.map(\.workoutID))
            .union(trackInfos.map(\.workoutID))
        var changedWorkoutIDs = Set(routeRecords.compactMap {
            $0.createdAt > stale.createdAt ? $0.workoutID : nil
        })
        changedWorkoutIDs.formUnion(currentWorkoutIDs.subtracting(cachedByWorkout.keys))
        changedWorkoutIDs.formUnion(unrecordedWorkoutIDs)
        for (workoutID, cached) in cachedByWorkout {
            if !currentWorkoutIDs.contains(workoutID)
                || cached.activityType != activityByWorkout[workoutID] {
                changedWorkoutIDs.insert(workoutID)
            }
        }

        let footprintTrajectories: [Trajectory]
        let changedGPS = DataRevisionStore.changedGPSSessions(
            after: stale.dataRevision,
            through: DataRevisionStore.snapshot(defaults: revisionDefaults).trajectory,
            defaults: revisionDefaults)
        if let sessions = changedGPS {
            let unchanged = stale.trajectories.filter {
                $0.source != .healthWorkout && !($0.source == .coreLocation && sessions.contains($0.sessionID))
            }
            footprintTrajectories = unchanged + (sessions.isEmpty ? [] : try loadCurrentFootprintTrajectories(gpsSessions: Array(sessions)))
        } else {
            footprintTrajectories = try loadCurrentFootprintTrajectories()
        }
        let rebuiltHealth = try loadWorkoutTrajectories(
            activityByWorkout: activityByWorkout,
            workoutIDs: changedWorkoutIDs).trajectories
        let unchangedHealth = cachedHealth.filter {
            currentWorkoutIDs.contains($0.sessionID)
                && !changedWorkoutIDs.contains($0.sessionID)
        }
        let healthTrajectories = unchangedHealth + rebuiltHealth
        let currentHealthPointCount = try inventory.fetchCount(
            FetchDescriptor<WorkoutRoutePoint>()) + trackInfos.reduce(0) { $0 + $1.pointCount }
        let materializedHealthPointCount = healthTrajectories.reduce(0) { total, trajectory in
            total + trajectory.segments.reduce(0) { $0 + $1.points.count }
        }
        guard currentHealthPointCount == materializedHealthPointCount else {
            #if DEBUG
            PerformanceDiagnostics.event(
                "TrajectoryIncrementalRefresh.rejected",
                metadata: "reason=pointCount database=\(currentHealthPointCount) materialized=\(materializedHealthPointCount)")
            PerformanceDiagnostics.count(
                "TrajectoryIncrementalRefresh.rejected.pointCount")
            #endif
            return nil
        }

        let trajectories = (footprintTrajectories + healthTrajectories)
            .sorted { $0.startTime < $1.startTime }
        var changedTrajectoryIDs = Set(rebuiltHealth.map(\.id))
        changedTrajectoryIDs.formUnion(cachedHealth.filter { changedWorkoutIDs.contains($0.sessionID) }.map(\.id))
        if let sessions = changedGPS {
            changedTrajectoryIDs.formUnion((footprintTrajectories + stale.trajectories).filter {
                $0.source == .coreLocation && sessions.contains($0.sessionID)
            }.map(\.id))
        } else {
            changedTrajectoryIDs.formUnion((footprintTrajectories + stale.trajectories).filter {
                $0.source != .healthWorkout
            }.map(\.id))
        }
        #if DEBUG
        PerformanceDiagnostics.count(
            "TrajectoryIncrementalRefresh.workoutsRebuilt", by: changedWorkoutIDs.count)
        PerformanceDiagnostics.count(
            "TrajectoryIncrementalRefresh.workoutsReused", by: unchangedHealth.count)
        PerformanceDiagnostics.count(
            "TrajectoryIncrementalRefresh.healthPointsReused",
            by: unchangedHealth.reduce(0) { total, trajectory in
                total + trajectory.segments.reduce(0) { $0 + $1.points.count }
            })
        return PerformanceDiagnostics.measure(
            "TrajectoryConflictResolver.incremental",
            metadata: "trajectories=\(trajectories.count) changedWorkouts=\(changedWorkoutIDs.count)") {
                TrajectoryConflictResolver.resolve(trajectories,
                    reusingConflicts: stale.conflicts ?? [],
                    changedTrajectoryIDs: stale.conflicts == nil ? nil : changedTrajectoryIDs)
            }
        #else
        return TrajectoryConflictResolver.resolve(trajectories,
                    reusingConflicts: stale.conflicts ?? [],
                    changedTrajectoryIDs: stale.conflicts == nil ? nil : changedTrajectoryIDs)
        #endif
    }

    private func loadFootprintSamples(_ descriptor: FetchDescriptor<FootprintPoint>) throws -> [TrajectorySample] {
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var samples: [TrajectorySample] = []
        try context.enumerate(descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize) { row in
            if samples.count.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
            samples.append(Self.sample(from: row))
        }
        try Task.checkCancellation()
        return samples
    }

    private func loadCurrentFootprintTrajectories(gpsSessions: [String]? = nil) throws -> [Trajectory] {
        let samples: (auto: [TrajectorySample], imported: [TrajectorySample])
        if let sessions = gpsSessions {
            let optionalSessions = sessions.map(Optional.some)
            samples = try collectFootprintSamples(
                predicate: #Predicate { $0.sourceRaw == "gps" && optionalSessions.contains($0.sessionID) })
        } else {
            samples = try collectFootprintSamples(
                predicate: #Predicate { $0.sourceRaw == "gps" || $0.sourceRaw == "csv" })
        }
        #if DEBUG
        return PerformanceDiagnostics.measure(
            "TrajectoryBuilder.footprints.incremental",
            metadata: "samples=\(samples.auto.count + samples.imported.count)") {
                TrajectoryBuilder.build(coreLocation: samples.auto, imported: samples.imported)
            }
        #else
        return TrajectoryBuilder.build(coreLocation: samples.auto, imported: samples.imported)
        #endif
    }

    private func loadWorkoutTrajectories(
        activityByWorkout: [String: String],
        workoutIDs: Set<String>? = nil
    ) throws -> (trajectories: [Trajectory], rowCount: Int) {
        #if DEBUG
        let routeAuditOnly = ProcessInfo.processInfo.environment["FP_ROUTE_AUDIT_ONLY"] == "1"
        #else
        let routeAuditOnly = false
        #endif
        let accumulator = WorkoutTrajectoryAccumulator(
            activityByWorkout: activityByWorkout, collectsPoints: !routeAuditOnly)
        #if DEBUG
        if routeAuditOnly {
            return try auditWorkoutRouteRows(accumulator: accumulator)
        }
        #endif
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        let rowCount = try PerformanceDiagnostics.measure(
            "SwiftData.workoutRoutePoint.enumerateByRoute",
            metadata: "batchSize=\(TrajectoryReadPagingPolicy.batchSize)") {
                try enumerateWorkoutRouteRowsByRoute(
                    accumulator: accumulator, workoutIDs: workoutIDs)
            }
        let batchCount = TrajectoryReadPagingPolicy.batchCount(forRowCount: rowCount)
        PerformanceDiagnostics.recordDuration(
            "SwiftData.workoutRoutePoint.fetch.pagedTotal",
            milliseconds: (CFAbsoluteTimeGetCurrent() - started) * 1_000)
        PerformanceDiagnostics.count(
            "SwiftData.workoutRoutePoint.fetch.batchCount", by: batchCount)
        PerformanceDiagnostics.count(
            "SwiftData.workoutRoutePoint.fetch.batchModelsMaterialized",
            by: rowCount)
        PerformanceDiagnostics.count("Dataset.workoutRoutePointRows.loaded", by: rowCount)
        PerformanceDiagnostics.count(
            "Dataset.workoutRoutePointSamples.accepted",
            by: accumulator.acceptedSampleCount)
        PerformanceDiagnostics.event(
            "WorkoutTrajectoryAccumulator.finish",
            metadata: "rows=\(rowCount) batches=\(batchCount)")
        PerformanceDiagnostics.flush()
        #else
        let rowCount = try enumerateWorkoutRouteRowsByRoute(
            accumulator: accumulator, workoutIDs: workoutIDs)
        #endif
        return (accumulator.finish(), rowCount)
    }

    private func enumerateWorkoutRouteRowsByRoute(
        accumulator: WorkoutTrajectoryAccumulator,
        workoutIDs: Set<String>? = nil
    ) throws -> Int {
        let inventoryContext = ModelContext(container)
        inventoryContext.autosaveEnabled = false
        let routeRecords = try inventoryContext.fetch(FetchDescriptor<WorkoutRouteRecord>())
        var routeIDSet = Set(routeRecords.compactMap { record in
            workoutIDs == nil || workoutIDs?.contains(record.workoutID) == true
                ? record.routeID : nil
        })
        let routeStarts = try inventoryContext.fetch(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.pointIndex == 0 }))
        routeIDSet.formUnion(routeStarts.compactMap { row in
            workoutIDs == nil || workoutIDs?.contains(row.workoutID) == true
                ? row.routeID : nil
        })
        let trackedRouteIDs = Set(WorkoutRouteStore.trackInfos(in: inventoryContext, workoutIDs: workoutIDs).map(\.routeID))
        routeIDSet.formUnion(trackedRouteIDs)
        let routeIDs = routeIDSet.sorted()
        var rowCount = 0
        for routeID in routeIDs {
            try Task.checkCancellation()
            try autoreleasepool {
                let context = ModelContext(container)
                context.autosaveEnabled = false
                if trackedRouteIDs.contains(routeID),
                   let track = WorkoutRouteStore.track(routeID: routeID, in: context),
                   let points = WorkoutRouteStore.decode(track) {
                    for point in WorkoutRouteStore.chronological(points) {
                        if rowCount.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
                        accumulator.append(WorkoutRoutePointValue(
                            workoutID: track.workoutID, routeID: routeID,
                            latitude: point.latitude, longitude: point.longitude,
                            altitude: point.altitude, timestamp: point.timestamp,
                            horizontalAccuracy: point.horizontalAccuracy,
                            speed: point.speed, course: point.course), globalIndex: rowCount)
                        rowCount += 1
                    }
                    return
                }
                let targetRouteID = routeID
                let descriptor = FetchDescriptor<WorkoutRoutePoint>(
                    predicate: #Predicate { $0.routeID == targetRouteID },
                    sortBy: [SortDescriptor(\.timestamp)])
                try context.enumerate(
                    descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize
                ) { row in
                    if rowCount.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
                    accumulator.append(Self.value(from: row), globalIndex: rowCount)
                    rowCount += 1
                    #if DEBUG
                    if PerformanceDiagnostics.isEnabled, rowCount.isMultiple(of: 100_000) {
                        PerformanceDiagnostics.count("RouteLoad.rowsProcessed", by: 100_000)
                        PerformanceDiagnostics.flush()
                    }
                    #endif
                }
            }
        }
        if workoutIDs == nil {
            try autoreleasepool {
                let context = ModelContext(container)
                context.autosaveEnabled = false
                let descriptor = FetchDescriptor<WorkoutRoutePoint>(
                    predicate: #Predicate { $0.routeID == nil },
                    sortBy: [SortDescriptor(\.timestamp)])
                try context.enumerate(
                    descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize
                ) { row in
                    if rowCount.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
                    accumulator.append(Self.value(from: row), globalIndex: rowCount)
                    rowCount += 1
                }
            }
        } else if let workoutIDs, !workoutIDs.isEmpty {
            let selected = Array(workoutIDs)
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let descriptor = FetchDescriptor<WorkoutRoutePoint>(
                predicate: #Predicate { $0.routeID == nil && selected.contains($0.workoutID) },
                sortBy: [SortDescriptor(\.timestamp)])
            try context.enumerate(descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize) { row in
                if rowCount.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
                accumulator.append(Self.value(from: row), globalIndex: rowCount)
                rowCount += 1
            }
        }
        return rowCount
    }

    #if DEBUG
    private func auditWorkoutRouteRows(
        accumulator: WorkoutTrajectoryAccumulator
    ) throws -> (trajectories: [Trajectory], rowCount: Int) {
        let inventoryContext = ModelContext(container)
        inventoryContext.autosaveEnabled = false
        let routeIDs = try inventoryContext.fetch(FetchDescriptor<WorkoutRouteRecord>())
            .map(\.routeID).sorted()
        var rowCount = 0
        PerformanceDiagnosticsRouteAudit.lastAccepted = 0

        try PerformanceDiagnostics.measure(
            "SwiftData.workoutRoutePoint.auditByRoute",
            metadata: "routes=\(routeIDs.count) batchSize=\(TrajectoryReadPagingPolicy.batchSize)"
        ) {
            for routeID in routeIDs {
            try Task.checkCancellation()
                try autoreleasepool {
                    let context = ModelContext(container)
                    context.autosaveEnabled = false
                    let targetRouteID = routeID
                    let descriptor = FetchDescriptor<WorkoutRoutePoint>(
                        predicate: #Predicate { $0.routeID == targetRouteID },
                        sortBy: [SortDescriptor(\.timestamp)])
                    try context.enumerate(
                        descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize
                    ) { row in
                        if rowCount.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
                    accumulator.append(Self.value(from: row), globalIndex: rowCount)
                        rowCount += 1
                        if rowCount.isMultiple(of: 100_000) {
                            Self.flushRouteAuditProgress(
                                rowCount: rowCount, accumulator: accumulator)
                        }
                    }
                }
            }
        }
        let trailingRows = rowCount % 100_000
        if trailingRows > 0 {
            PerformanceDiagnostics.count("RouteAudit.rowsProcessed", by: trailingRows)
        }
        PerformanceDiagnostics.count(
            "RouteAudit.samplesAccepted",
            by: accumulator.acceptedSampleCount
                - PerformanceDiagnosticsRouteAudit.lastAccepted)
        PerformanceDiagnostics.count("Dataset.workoutRoutePointRows.loaded", by: rowCount)
        PerformanceDiagnostics.flush()
        return ([], rowCount)
    }

    private static func flushRouteAuditProgress(
        rowCount: Int, accumulator: WorkoutTrajectoryAccumulator
    ) {
        PerformanceDiagnostics.count("RouteAudit.rowsProcessed", by: 100_000)
        PerformanceDiagnostics.count(
            "RouteAudit.samplesAccepted",
            by: accumulator.acceptedSampleCount - PerformanceDiagnosticsRouteAudit.lastAccepted)
        PerformanceDiagnosticsRouteAudit.lastAccepted = accumulator.acceptedSampleCount
        PerformanceDiagnostics.flush()
    }
    #endif

    func loadWorkoutSnapshotsFallback() throws -> [FootprintSnapshot] {
        var result: [FootprintSnapshot] = []
        var metadataPool = FootprintSnapshotMetadataPool()
        let context = ModelContext(container)
        let trackInfos = WorkoutRouteStore.trackInfos(in: context)
        let trackedRouteIDs = Set(trackInfos.map(\.routeID))
        let descriptor = FetchDescriptor<WorkoutRoutePoint>(
            sortBy: [SortDescriptor(\.timestamp)])
        try context.enumerate(
            descriptor, batchSize: TrajectoryReadPagingPolicy.batchSize
        ) { row in
            if let routeID = row.routeID, trackedRouteIDs.contains(routeID) { return }
            if result.count.isMultiple(of: TrajectoryReadPagingPolicy.batchSize) { try Task.checkCancellation() }
            let metadata = metadataPool.metadata(
                source: FootprintSource.health.rawValue,
                trajectoryID: "health:\(row.workoutID)", sessionID: row.workoutID,
                segmentID: "\(row.routeID ?? "legacy:\(row.workoutID)"):\(row.segmentIndex ?? 0)",
                isSuppressedDuplicate: false, suppressedBySource: nil,
                connectionEligible: row.horizontalAccuracy.map { $0.isFinite && $0 >= 0 && $0 <= TrackConnectionPolicy.maximumConnectionAccuracy } ?? true)
            result.append(FootprintSnapshot(
                lat: row.latitude, lon: row.longitude, t: row.timestamp,
                metadata: metadata))
        }
        guard !trackInfos.isEmpty else { return result }
        for info in trackInfos {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let track = WorkoutRouteStore.track(routeID: info.routeID, in: context),
                      let points = WorkoutRouteStore.decode(track) else { return }
                for point in points {
                    let metadata = metadataPool.metadata(
                        source: FootprintSource.health.rawValue,
                        trajectoryID: "health:\(info.workoutID)", sessionID: info.workoutID,
                        segmentID: "\(info.routeID):\(point.segmentIndex ?? 0)",
                        isSuppressedDuplicate: false, suppressedBySource: nil,
                        connectionEligible: point.horizontalAccuracy.map { $0.isFinite && $0 >= 0 && $0 <= TrackConnectionPolicy.maximumConnectionAccuracy } ?? true)
                    result.append(FootprintSnapshot(
                        lat: point.latitude, lon: point.longitude, t: point.timestamp,
                        metadata: metadata))
                }
            }
        }
        return result.sorted { $0.t < $1.t }
    }

    private static func value(from row: WorkoutRoutePoint) -> WorkoutRoutePointValue {
        WorkoutRoutePointValue(
            workoutID: row.workoutID, routeID: row.routeID,
            latitude: row.latitude, longitude: row.longitude,
            altitude: row.altitude, timestamp: row.timestamp,
            horizontalAccuracy: row.horizontalAccuracy,
            speed: row.speed, course: row.course)
    }

    func loadResolved(overlapping interval: DateInterval) throws -> TrajectoryResolution {
        try loadScopedSources(overlapping: interval).resolution
    }

    struct ScopedSources: Sendable {
        let gps: [TrajectorySample]
        let others: [Trajectory]
        var resolution: TrajectoryResolution {
            TrajectoryConflictResolver.resolve(TrajectoryBuilder.build(samples: gps) + others)
        }
    }

    func loadScopedSources(overlapping interval: DateInterval) throws -> ScopedSources {
        let start = interval.start, end = interval.end
        let inWindow = try loadFootprintSamples(FetchDescriptor<FootprintPoint>(
            predicate: #Predicate {
                ($0.sourceRaw == "gps" || $0.sourceRaw == "csv")
                    && $0.timestamp >= start && $0.timestamp < end
            }, sortBy: [SortDescriptor(\.timestamp)]))
        let gps = inWindow.filter { $0.source == .coreLocation }
        var completeGPS: [TrajectorySample] = []
        if !gps.isEmpty {
            if gps.contains(where: { $0.sessionID == nil }) {
                completeGPS = try loadFootprintSamples(FetchDescriptor<FootprintPoint>(
                    predicate: #Predicate { $0.sourceRaw == "gps" }, sortBy: [SortDescriptor(\.timestamp)]))
            } else {
                let sessions = Array(Set(gps.compactMap(\.sessionID))).map(Optional.some)
                completeGPS = try loadFootprintSamples(FetchDescriptor<FootprintPoint>(
                    predicate: #Predicate { $0.sourceRaw == "gps" && sessions.contains($0.sessionID) },
                    sortBy: [SortDescriptor(\.timestamp)]))
            }
        }
        var imported: [TrajectorySample] = []
        if inWindow.contains(where: { $0.source == .imported }) {
            let raw = try loadFootprintSamples(FetchDescriptor<FootprintPoint>(
                predicate: #Predicate { $0.sourceRaw == "csv" }, sortBy: [SortDescriptor(\.timestamp)]))
            let sessions = ImportedTrajectoryClassifier.sessions(for: raw)
            imported = raw.compactMap { sample in
                guard let session = sessions[sample.id] else { return nil }
                return TrajectorySample(id: sample.id, source: .imported, sourceIdentifier: "csv",
                    sessionID: session, latitude: sample.latitude, longitude: sample.longitude,
                    timestamp: sample.timestamp)
            }
        }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let workouts = try context.fetch(FetchDescriptor<WorkoutRecord>())
        var workoutIDs = Set(workouts.filter { $0.startDate < end && $0.endDate >= start }.map(\.healthKitUUID))
        try context.enumerate(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end }),
            batchSize: TrajectoryReadPagingPolicy.batchSize) { row in
                workoutIDs.insert(row.workoutID)
                try Task.checkCancellation()
            }
        workoutIDs.formUnion(WorkoutRouteStore.trackInfos(in: context, overlapping: interval).map(\.workoutID))
        let activity = Dictionary(workouts.map { ($0.healthKitUUID, $0.workoutType) }, uniquingKeysWith: { first, _ in first })
        let health = workoutIDs.isEmpty ? [] : try loadWorkoutTrajectories(
            activityByWorkout: activity, workoutIDs: workoutIDs).trajectories
        try Task.checkCancellation()
        return ScopedSources(gps: completeGPS, others: TrajectoryBuilder.build(samples: imported) + health)
    }

    func loadResolved() throws -> TrajectoryResolution {
        try DatabaseHeavyWorkGate.withExclusiveAccess("TrajectoryRepository.loadResolved") {
            try Task.checkCancellation()
            let revision = DataRevisionStore.snapshot().trajectory
            let safetyRevision = DataRevisionStore.displaySafetyRevision()
            let sourceReadStartedAt = Date()
            let usesSharedPersistentCache = persistentCache === PersistentTrajectoryCache.shared
            if usesSharedPersistentCache,
               let cached = TrajectoryResolutionCache.shared.value(for: revision) {
            #if DEBUG
            PerformanceDiagnostics.event(
                "TrajectoryResolutionCache.hit", metadata: "revision=\(revision)")
            #endif
            return cached
            }
            if let cached = persistentCache.load(dataRevision: revision) {
                if usesSharedPersistentCache {
                    TrajectoryResolutionCache.shared.store(cached, for: revision)
                }
                return cached
            }
            if let stale = persistentCache.loadStaleTrajectories(before: revision) {
                do {
                    if let resolution = try loadIncremental(from: stale) {
                        publishResolution(resolution, readRevision: revision,
                            readSafety: safetyRevision, sourceReadStartedAt: sourceReadStartedAt,
                            usesSharedPersistentCache: usesSharedPersistentCache)
                        #if DEBUG
                        PerformanceDiagnostics.event(
                            "TrajectoryIncrementalRefresh.complete",
                            metadata: "cached=\(stale.dataRevision) current=\(revision)")
                        #endif
                        return resolution
                    }
                } catch {
                    #if DEBUG
                    PerformanceDiagnostics.event(
                        "TrajectoryIncrementalRefresh.failed",
                        metadata: error.localizedDescription)
                    #endif
                }
            }
            #if DEBUG
            PerformanceDiagnostics.event(
                "TrajectoryResolutionCache.miss", metadata: "revision=\(revision)")
            let trajectories = try load()
            let resolution = PerformanceDiagnostics.measure(
                "TrajectoryConflictResolver", metadata: "trajectories=\(trajectories.count)") {
                    TrajectoryConflictResolver.resolve(trajectories)
                }
            PerformanceDiagnostics.count("Dataset.trajectoryConflicts",
                                         by: resolution.conflicts.count)
            #else
            let resolution = TrajectoryConflictResolver.resolve(try load())
            #endif
            try Task.checkCancellation()
            publishResolution(resolution, readRevision: revision,
                readSafety: safetyRevision, sourceReadStartedAt: sourceReadStartedAt,
                usesSharedPersistentCache: usesSharedPersistentCache)
            return resolution
        }
    }

    private func publishResolution(_ resolution: TrajectoryResolution,
                                   readRevision: Int, readSafety: Int,
                                   sourceReadStartedAt: Date,
                                   usesSharedPersistentCache: Bool) {
        let action = TrajectoryCachePublicationPolicy.action(
            readRevision: readRevision, currentRevision: DataRevisionStore.snapshot().trajectory,
            readSafety: readSafety, currentSafety: DataRevisionStore.displaySafetyRevision())
        guard action != .discard else { return }
        if action == .exact, usesSharedPersistentCache {
            TrajectoryResolutionCache.shared.store(resolution, for: readRevision)
        }
        let saved = persistentCache.save(resolution, dataRevision: readRevision,
                                         sourceReadStartedAt: sourceReadStartedAt)
        #if DEBUG
        if action == .refreshSeed, saved {
            PerformanceDiagnostics.count("TrajectoryCache.refreshSeed.saved")
        }
        #endif
    }
}

#if DEBUG
private enum PerformanceDiagnosticsRouteAudit {
    nonisolated(unsafe) static var lastAccepted = 0
}
#endif

final class TrajectoryResolutionCache: @unchecked Sendable {
    static let shared = TrajectoryResolutionCache()
    private let lock = NSLock()
    private var stored: TrajectoryResolution?
    private var storedRevision: Int?
    private var lastInvalidatedRevision: Int?

    var value: TrajectoryResolution? {
        get {
            #if DEBUG
            return PerformanceDiagnostics.measure("TrajectoryResolutionCache.lock.get") {
                lock.withLock { stored }
            }
            #else
            return lock.withLock { stored }
            #endif
        }
        set {
            let revision = newValue == nil ? nil : DataRevisionStore.snapshot().trajectory
            #if DEBUG
            PerformanceDiagnostics.measure("TrajectoryResolutionCache.lock.set") {
                lock.withLock {
                    stored = newValue
                    storedRevision = revision
                }
            }
            #else
            lock.withLock {
                stored = newValue
                storedRevision = revision
            }
            #endif
        }
    }

    func value(for revision: Int) -> TrajectoryResolution? {
        lock.withLock { storedRevision == revision ? stored : nil }
    }

    func store(_ resolution: TrajectoryResolution, for revision: Int) {
        lock.withLock {
            stored = resolution
            storedRevision = revision
        }
    }

    func discardTransientValue(for revision: Int) {
        lock.withLock {
            guard let current = storedRevision, current >= revision else { return }
            stored = nil
            storedRevision = nil
        }
    }

    func invalidate() {
        lock.withLock {
            stored = nil
            storedRevision = nil
            lastInvalidatedRevision = nil
        }
    }

    func invalidate(for revision: Int) {
        lock.withLock {
            guard lastInvalidatedRevision != revision else { return }
            stored = nil
            storedRevision = nil
            lastInvalidatedRevision = revision
            #if DEBUG
            PerformanceDiagnostics.count("TrajectoryResolutionCache.invalidate")
            #endif
        }
    }
}
