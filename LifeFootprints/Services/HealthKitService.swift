import Foundation
import HealthKit
import CoreLocation
import SwiftData

enum HealthKitService {

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    @MainActor
    static func resetLocalSyncState() {
        HealthKitAnchorStore.reset()
        HealthKitSyncStatusStore.reset()
    }

    @MainActor
    static func enableAutomaticSync(container: ModelContainer) async -> Bool {
        guard isAvailable else {
            HealthKitSyncStatusStore.setEnabled(false)
            appLog.error("[Health] 此设备不支持健康数据")
            return false
        }
        let store = HKHealthStore()
        if let error = await requestAuthorization(store) {
            HealthKitSyncStatusStore.setEnabled(false)
            HealthKitSyncStatusStore.markFailed(error.localizedDescription)
            appLog.error("[Health] 授权失败: \(error.localizedDescription)")
            return false
        }
        HealthKitSyncStatusStore.setEnabled(true)
        HealthKitSyncCoordinator.shared.activate(container: container)
        appLog.info("[Health] 自动同步授权流程完成")
        return true
    }

    private static func requestAuthorization(_ store: HKHealthStore) async -> Error? {
        await withCheckedContinuation { continuation in
            store.requestAuthorization(toShare: [], read: [
                HKObjectType.workoutType(),
                HKSeriesType.workoutRoute(),
            ]) { _, error in
                continuation.resume(returning: error)
            }
        }
    }

    @MainActor
    static func requestAndImport(container: ModelContainer,
                                 enableAutomaticSync: Bool,
                                 progress: @escaping @Sendable (String) -> Void) async -> Int {
        guard isAvailable else {
            appLog.error("[Health] 此设备不支持健康数据")
            return 0
        }
        let store = HKHealthStore()
        if let error = await requestAuthorization(store) {
            appLog.error("[Health] 授权失败: \(error.localizedDescription)")
            HealthKitSyncStatusStore.setEnabled(false)
            HealthKitSyncStatusStore.markFailed(error.localizedDescription)
            return 0
        }
        appLog.info("[Health] 授权成功，读取锻炼记录…")

        HealthKitSyncStatusStore.setEnabled(enableAutomaticSync)
        return await HealthKitSyncCoordinator.shared.synchronizeManually(
            container: container, enableAutomaticSync: enableAutomaticSync,
            progress: progress)
    }

    static func performFullSync(store: HKHealthStore, container: ModelContainer,
                                progress: @escaping @Sendable (String) -> Void) -> Int {
        do {
            let workouts = try fetchWorkouts(store: store)
            appLog.info("[Health] 全量锻炼记录 \(workouts.count) 条")
            guard let added = importChanges(
                workouts: workouts, deletedWorkoutIDs: [], store: store,
                container: container, progress: progress) else {
                markFailedOnMain("本地健康数据保存失败")
                return 0
            }
            markSucceededOnMain()
            return added
        } catch {
            appLog.error("[Health] 全量查询失败: \(error.localizedDescription)")
            markFailedOnMain(error.localizedDescription)
            return 0
        }
    }

    static func performIncrementalSync(store: HKHealthStore, container: ModelContainer,
                                       forcePendingRetry: Bool,
                                       progress: @escaping @Sendable (String) -> Void) -> Int {
        let previousAnchor = HealthKitAnchorStore.load()
        do {
            #if DEBUG
            let changes = try PerformanceDiagnostics.measure(
                "HealthKit.anchoredSync") {
                    try fetchWorkoutChanges(store: store, anchor: previousAnchor)
                }
            #else
            let changes = try fetchWorkoutChanges(store: store, anchor: previousAnchor)
            #endif
            let pendingIDs = pendingWorkoutIDs(
                in: container, forceRetry: forcePendingRetry)
            let changedIDs = Set(changes.workouts.map(\.uuid))
            let retryIDs = pendingIDs.subtracting(changedIDs)
            let retries = retryIDs.isEmpty
                ? [] : try fetchWorkouts(store: store, ids: retryIDs)
            #if DEBUG
            PerformanceDiagnostics.count("HealthKit.routeRetry.workouts", by: retries.count)
            #endif
            let all = Dictionary((changes.workouts + retries).map { ($0.uuid, $0) },
                                 uniquingKeysWith: { first, _ in first }).values.sorted {
                    $0.startDate < $1.startDate
                }
            #if DEBUG
            PerformanceDiagnostics.count("HealthKit.changeSet.workouts", by: all.count)
            PerformanceDiagnostics.count("HealthKit.changeSet.deleted",
                                         by: changes.deleted.count)
            if all.isEmpty, changes.deleted.isEmpty {
                PerformanceDiagnostics.count("HealthKit.emptyChangeSet")
                PerformanceDiagnostics.event("HealthKit.emptyChangeSet")
            }
            #endif
            if all.isEmpty, changes.deleted.isEmpty {
                if let newAnchor = changes.newAnchor { HealthKitAnchorStore.save(newAnchor) }
                markSucceededOnMain()
                appLog.info("[Health] 增量同步完成：无数据变化")
                return 0
            }
            guard let added = importChanges(
                workouts: all, deletedWorkoutIDs: Set(changes.deleted.map(\.uuid)),
                store: store, container: container, progress: progress) else {
                markFailedOnMain("本地健康数据保存失败")
                return 0
            }
            if let newAnchor = changes.newAnchor { HealthKitAnchorStore.save(newAnchor) }
            markSucceededOnMain()
            appLog.info("[Health] 增量同步：变化 \(changes.workouts.count)，重试 \(retries.count)，删除 \(changes.deleted.count)")
            return added
        } catch {
            appLog.error("[Health] 增量查询失败: \(error.localizedDescription)")
            markFailedOnMain(error.localizedDescription)
            return 0
        }
    }

    private static func markSucceededOnMain() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { HealthKitSyncStatusStore.markSucceeded() }
        }
    }

    private static func markFailedOnMain(_ message: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { HealthKitSyncStatusStore.markFailed(message) }
        }
    }

    private static func importChanges(
        workouts: [HKWorkout], deletedWorkoutIDs: Set<UUID>,
        store: HKHealthStore, container: ModelContainer,
        progress: @escaping @Sendable (String) -> Void
    ) -> Int? {
        let deletedStrings = Set(deletedWorkoutIDs.map(\.uuidString))
        var workoutInsertedOrUpdated = false
        var workoutDeleted = false
        var routeInsertedOrUpdated = false
        var routeDeleted = false

        func publishCommittedChanges() {
            let domains = HealthSyncInvalidationPolicy.domains(
                workoutInsertedOrUpdated: workoutInsertedOrUpdated,
                workoutDeleted: workoutDeleted,
                routeInsertedOrUpdated: routeInsertedOrUpdated,
                routeDeleted: routeDeleted)
            DataRevisionStore.commit(domains, reason: "HealthKit.importChanges",
                                     workoutTrajectoriesOnly: true)
        }

        if !deletedStrings.isEmpty {
            let deletionContext = ModelContext(container)
            deletionContext.autosaveEnabled = false
            do {
                for deletedID in deletedStrings {
                    let targetID = deletedID
                    let pointPredicate = #Predicate<WorkoutRoutePoint> {
                        $0.workoutID == targetID
                    }
                    let routePredicate = #Predicate<WorkoutRouteRecord> {
                        $0.workoutID == targetID
                    }
                    let workoutPredicate = #Predicate<WorkoutRecord> {
                        $0.healthKitUUID == targetID
                    }
                    if try deletionContext.fetchCount(FetchDescriptor(
                        predicate: pointPredicate)) > 0 {
                        try deletionContext.delete(model: WorkoutRoutePoint.self,
                                                   where: pointPredicate)
                        routeDeleted = true
                    }
                    if try WorkoutRouteStore.deleteTracks(workoutID: targetID, in: deletionContext) {
                        routeDeleted = true
                    }
                    if try deletionContext.fetchCount(FetchDescriptor(
                        predicate: routePredicate)) > 0 {
                        try deletionContext.delete(model: WorkoutRouteRecord.self,
                                                   where: routePredicate)
                        routeDeleted = true
                    }
                    if try deletionContext.fetchCount(FetchDescriptor(
                        predicate: workoutPredicate)) > 0 {
                        try deletionContext.delete(model: WorkoutRecord.self,
                                                   where: workoutPredicate)
                        workoutDeleted = true
                    }
                }
                try deletionContext.save()
            } catch {
                appLog.error("[Health] 删除已撤销锻炼失败: \(error.localizedDescription)")
                return nil
            }
        }

        let count = workouts.count
        let inventoryContext = ModelContext(container)
        let routeRows: [WorkoutRouteRecord]
        let workoutRows: [WorkoutRecord]
        do {
            routeRows = try inventoryContext.fetch(FetchDescriptor<WorkoutRouteRecord>())
            workoutRows = try inventoryContext.fetch(FetchDescriptor<WorkoutRecord>())
        } catch {
            appLog.error("[Health] 读取本地健康索引失败: \(error.localizedDescription)")
            publishCommittedChanges()
            return nil
        }
        var existingRoutes = Set(routeRows.map(\.routeID))
        var workoutsWithRoutes = Set(routeRows.map(\.workoutID))
        let availableWorkoutIDs = Set(workoutRows.compactMap { row in
            row.routeSyncState == .available ? row.healthKitUUID : nil
        })
        var addedRoutes = 0

        let routeFetchWindowSize = 4
        var windowStart = 0
        while windowStart < workouts.count {
            let windowEnd = min(windowStart + routeFetchWindowSize, workouts.count)
            let window = Array(workouts[windowStart..<windowEnd])
            let routesToFetch = window.filter {
                !availableWorkoutIDs.contains($0.uuid.uuidString)
            }
            let routeOutcomes = fetchRouteOutcomes(
                workouts: routesToFetch, store: store)
            #if DEBUG
            if !routesToFetch.isEmpty {
                PerformanceDiagnostics.count("HealthKit.routeFetch.windows")
                PerformanceDiagnostics.count(
                    "HealthKit.routeFetch.workouts", by: routesToFetch.count)
            }
            #endif

            for (windowOffset, workout) in window.enumerated() {
            let i = windowStart + windowOffset
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let workoutID = workout.uuid.uuidString
            let label = workoutLabel(workout)
            let targetWorkoutID = workoutID
            let existing: WorkoutRecord?
            do {
                existing = try context.fetch(FetchDescriptor<WorkoutRecord>(
                    predicate: #Predicate { $0.healthKitUUID == targetWorkoutID })).first
            } catch {
                appLog.error("[Health] 读取 Workout \(workoutID) 失败: \(error.localizedDescription)")
                publishCommittedChanges()
                return nil
            }

            var localWorkoutChanged = false
            var localRouteChanged = false
            let record: WorkoutRecord
            if let existing {
                record = existing
                let nextWorkoutType = workoutTypeName(workout)
                let summaryChanged = record.workoutType != nextWorkoutType
                    || record.startDate != workout.startDate
                    || record.endDate != workout.endDate
                    || record.duration != workout.duration
                    || record.distanceMeters != (workout.totalDistance?.doubleValue(for: .meter()) ?? 0)
                    || record.caloriesKCal != (workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0)
                let presentationChanged = record.workoutType != nextWorkoutType
                    && workoutsWithRoutes.contains(workoutID)
                record.workoutType = nextWorkoutType
                record.startDate = workout.startDate
                record.endDate = workout.endDate
                record.duration = workout.duration
                record.distanceMeters = workout.totalDistance?.doubleValue(for: .meter()) ?? 0
                record.caloriesKCal = workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0
                localWorkoutChanged = summaryChanged
                localRouteChanged = presentationChanged
                if existing.routeSyncState == .available {
                    if localWorkoutChanged || localRouteChanged {
                        do { try context.save() } catch {
                            appLog.error("[Health] 保存 Workout \(workoutID) 失败: \(error.localizedDescription)")
                            publishCommittedChanges()
                            return nil
                        }
                    }
                    workoutInsertedOrUpdated = workoutInsertedOrUpdated || localWorkoutChanged
                    routeInsertedOrUpdated = routeInsertedOrUpdated || localRouteChanged
                    continue
                }
            } else {
                record = WorkoutRecord(
                    healthKitUUID: workoutID,
                    workoutType: workoutTypeName(workout),
                    startDate: workout.startDate, endDate: workout.endDate,
                    duration: workout.duration,
                    distanceMeters: workout.totalDistance?.doubleValue(for: .meter()) ?? 0,
                    caloriesKCal: workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0,
                    elevationGain: 0, routeAvailable: false, routeSyncState: .unknown)
                context.insert(record)
                localWorkoutChanged = true
            }
            progress("正在读取路线 \(i + 1)/\(count)（\(label)）")
            record.routeLastCheckedAt = Date()
            let routes: [RoutePayload]
            switch routeOutcomes[workoutID] {
            case .success(let fetchedRoutes):
                routes = fetchedRoutes
            case .failure(let message):
                record.routeSyncState = .failed
                record.routeAvailable = workoutsWithRoutes.contains(workoutID)
                record.routeRetryCount = (record.routeRetryCount ?? 0) + 1
                record.routeLastError = message
                do { try context.save() } catch {
                    appLog.error("[Health] 保存路线失败状态 \(workoutID) 失败: \(error.localizedDescription)")
                    publishCommittedChanges()
                    return nil
                }
                workoutInsertedOrUpdated = workoutInsertedOrUpdated || localWorkoutChanged
                routeInsertedOrUpdated = routeInsertedOrUpdated || localRouteChanged
                continue
            case nil:
                appLog.error("[Health] 缺少路线查询结果: \(workoutID)")
                record.routeSyncState = .failed
                record.routeAvailable = workoutsWithRoutes.contains(workoutID)
                record.routeRetryCount = (record.routeRetryCount ?? 0) + 1
                record.routeLastError = "缺少路线查询结果"
                do { try context.save() } catch {
                    appLog.error("[Health] 保存路线失败状态 \(workoutID) 失败: \(error.localizedDescription)")
                    publishCommittedChanges()
                    return nil
                }
                workoutInsertedOrUpdated = workoutInsertedOrUpdated || localWorkoutChanged
                routeInsertedOrUpdated = routeInsertedOrUpdated || localRouteChanged
                continue
            }
            var elevationGain = 0.0
            var importedForWorkout = 0
            var importedRouteIDs: [String] = []
            for route in routes where !existingRoutes.contains(route.routeID) {
                let ordered = route.locations.sorted { $0.timestamp < $1.timestamp }
                guard !ordered.isEmpty else { continue }
                context.insert(WorkoutRouteRecord(
                    routeID: route.routeID, workoutID: workoutID,
                    sourceIdentifier: route.sourceIdentifier,
                    sourceName: route.sourceName,
                    deviceIdentifier: route.deviceIdentifier))
                let raw = ordered.enumerated().map { index, location in
                    WorkoutRouteRawPoint(
                        id: String(index), latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude, timestamp: location.timestamp)
                }
                var orderByIndex = [WorkoutRoutePointOrder?](repeating: nil,
                                                              count: ordered.count)
                for order in WorkoutRouteMetadata.assign(raw) {
                    if let index = Int(order.id), orderByIndex.indices.contains(index) {
                        orderByIndex[index] = order
                    }
                }
                let routePoints = ordered.enumerated().map { index, location in
                    RoutePointValue(
                        latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude, altitude: location.altitude,
                        timestamp: location.timestamp,
                        horizontalAccuracy: validMetric(location.horizontalAccuracy),
                        verticalAccuracy: validMetric(location.verticalAccuracy),
                        speed: validMetric(location.speed), course: validMetric(location.course),
                        segmentIndex: orderByIndex[index]?.segmentIndex,
                        pointIndex: orderByIndex[index]?.pointIndex)
                }
                if WorkoutRouteStore.supportsTracks(context),
                   let track = WorkoutRouteStore.makeTrack(
                    routeID: route.routeID, workoutID: workoutID, points: routePoints),
                   WorkoutRouteStore.verify(routePoints, against: track.payload) {
                    context.insert(track)
                } else {
                    for (index, location) in ordered.enumerated() {
                        let order = orderByIndex[index]
                        context.insert(WorkoutRoutePoint(
                            workoutID: workoutID, latitude: location.coordinate.latitude,
                            longitude: location.coordinate.longitude, altitude: location.altitude,
                            timestamp: location.timestamp, routeID: route.routeID,
                            segmentIndex: order?.segmentIndex, pointIndex: order?.pointIndex,
                            horizontalAccuracy: validMetric(location.horizontalAccuracy),
                            verticalAccuracy: validMetric(location.verticalAccuracy),
                            speed: validMetric(location.speed), course: validMetric(location.course),
                            sourceIdentifier: route.sourceIdentifier))
                    }
                }
                for pair in zip(ordered, ordered.dropFirst()) {
                    elevationGain += max(0, pair.1.altitude - pair.0.altitude)
                }
                importedForWorkout += 1
                importedRouteIDs.append(route.routeID)
                localRouteChanged = true
                appLog.info("[Health] \(label) Route \(route.routeID)：\(ordered.count) 点")
            }
            if workoutsWithRoutes.contains(workoutID) || routes.contains(where: { !$0.locations.isEmpty }) {
                record.routeSyncState = .available
                record.routeAvailable = true
                record.routeRetryCount = 0
                record.routeLastError = nil
                record.elevationGain = max(record.elevationGain, elevationGain)
            } else {
                record.routeSyncState = .pending
                record.routeAvailable = false
                let retryCount = (record.routeRetryCount ?? 0) + 1
                record.routeRetryCount = retryCount
                record.routeSyncStateRaw = HealthRouteRetryPolicy.stateAfterEmptyResult(
                    retryCount: retryCount, workoutEnd: record.endDate)
                record.routeLastError = nil
            }
            do { try context.save() } catch {
                appLog.error("[Health] 保存 Workout \(workoutID) 失败: \(error.localizedDescription)")
                publishCommittedChanges()
                return nil
            }
            existingRoutes.formUnion(importedRouteIDs)
            if !importedRouteIDs.isEmpty { workoutsWithRoutes.insert(workoutID) }
            addedRoutes += importedForWorkout
            workoutInsertedOrUpdated = workoutInsertedOrUpdated || localWorkoutChanged
            routeInsertedOrUpdated = routeInsertedOrUpdated || localRouteChanged
            }
            windowStart = windowEnd
        }
        publishCommittedChanges()
        appLog.info("[Health] 独立 Workout Route 导入：新增 \(addedRoutes) 条")
        return addedRoutes
    }

    private struct WorkoutChanges {
        let workouts: [HKWorkout]
        let deleted: [HKDeletedObject]
        let newAnchor: HKQueryAnchor?
    }

    private static func fetchWorkoutChanges(store: HKHealthStore,
                                            anchor: HKQueryAnchor?) throws -> WorkoutChanges {
        try BlockingCall.run { finish in
            let query = HKAnchoredObjectQuery(
                type: HKObjectType.workoutType(), predicate: nil, anchor: anchor,
                limit: HKObjectQueryNoLimit) { _, samples, deleted, newAnchor, error in
                if let error { finish(.failure(error)); return }
                finish(.success(WorkoutChanges(
                    workouts: (samples as? [HKWorkout]) ?? [],
                    deleted: deleted ?? [],
                    newAnchor: newAnchor)))
            }
            store.execute(query)
        }
    }

    private static func fetchWorkouts(store: HKHealthStore,
                                      ids: Set<UUID>? = nil) throws -> [HKWorkout] {
        try BlockingCall.run { finish in
            let predicate = ids.map { HKQuery.predicateForObjects(with: $0) }
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, error in
                if let error { finish(.failure(error)); return }
                finish(.success((samples as? [HKWorkout]) ?? []))
            }
            store.execute(query)
        }
    }

    private static func pendingWorkoutIDs(in container: ModelContainer,
                                          forceRetry: Bool) -> Set<UUID> {
        let context = ModelContext(container)
        let now = Date()
        return Set(((try? context.fetch(FetchDescriptor<WorkoutRecord>())) ?? []).compactMap { row in
            let eligible = forceRetry || HealthRouteRetryPolicy.shouldRetry(
                stateRaw: row.routeSyncStateRaw, retryCount: row.routeRetryCount,
                lastCheckedAt: row.routeLastCheckedAt, now: now)
            guard eligible, row.routeSyncState != .available else { return nil }
            if row.routeSyncState == .noRoute, !forceRetry { return nil }
            return UUID(uuidString: row.healthKitUUID)
        })
    }

    private struct RoutePayload {
        let routeID: String
        let sourceIdentifier: String?
        let sourceName: String?
        let deviceIdentifier: String?
        let locations: [CLLocation]
    }

    private enum RouteFetchOutcome {
        case success([RoutePayload])
        case failure(String)
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [String: RouteFetchOutcome] = [:]

        func set(_ id: String, _ outcome: RouteFetchOutcome) {
            lock.lock()
            outcomes[id] = outcome
            lock.unlock()
        }

        func all() -> [String: RouteFetchOutcome] {
            lock.lock()
            defer { lock.unlock() }
            return outcomes
        }
    }

    private static func fetchRouteOutcomes(
        workouts: [HKWorkout], store: HKHealthStore
    ) -> [String: RouteFetchOutcome] {
        let group = DispatchGroup()
        let box = OutcomeBox()
        for workout in workouts {
            let workoutID = workout.uuid.uuidString
            group.enter()
            fetchRoutes(workout: workout, store: store) { result in
                switch result {
                case .success(let payloads): box.set(workoutID, .success(payloads))
                case .failure(let error): box.set(workoutID, .failure(error.localizedDescription))
                }
                group.leave()
            }
        }
        group.wait()
        return box.all()
    }

    private static func fetchRoutes(
        workout: HKWorkout, store: HKHealthStore,
        completion: @escaping (Result<[RoutePayload], Error>) -> Void
    ) {
        let query = HKSampleQuery(
            sampleType: HKSeriesType.workoutRoute(),
            predicate: HKQuery.predicateForObjects(from: workout),
            limit: HKObjectQueryNoLimit,
            sortDescriptors: nil) { _, samples, error in
            if let error { completion(.failure(error)); return }
            let routes = (samples as? [HKWorkoutRoute]) ?? []
            fetchPayloads(routes: routes, index: 0, accumulated: [],
                          store: store, completion: completion)
        }
        store.execute(query)
    }

    private static func fetchPayloads(
        routes: [HKWorkoutRoute], index: Int, accumulated: [RoutePayload],
        store: HKHealthStore,
        completion: @escaping (Result<[RoutePayload], Error>) -> Void
    ) {
        guard index < routes.count else {
            completion(.success(accumulated))
            return
        }
        let route = routes[index]
        fetchLocations(route: route, store: store) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let locations):
                let payload = RoutePayload(
                    routeID: route.uuid.uuidString,
                    sourceIdentifier: route.sourceRevision.source.bundleIdentifier,
                    sourceName: route.sourceRevision.source.name,
                    deviceIdentifier: route.device?.localIdentifier,
                    locations: locations)
                fetchPayloads(routes: routes, index: index + 1,
                              accumulated: accumulated + [payload],
                              store: store, completion: completion)
            }
        }
    }

    private static func fetchLocations(
        route: HKWorkoutRoute, store: HKHealthStore,
        completion: @escaping (Result<[CLLocation], Error>) -> Void
    ) {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var points: [CLLocation] = []
            var resumed = false

            func append(_ locations: [CLLocation], done: Bool,
                        error: Error?) -> Result<[CLLocation], Error>? {
                lock.lock()
                defer { lock.unlock() }
                points.append(contentsOf: locations)
                guard (done || error != nil), !resumed else { return nil }
                resumed = true
                if let error { return .failure(error) }
                return .success(points)
            }
        }
        let box = Box()
        let routeQuery = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
            if let result = box.append(locations ?? [], done: done, error: error) {
                completion(result)
            }
        }
        store.execute(routeQuery)
    }

    private static func validMetric(_ value: Double) -> Double? {
        value >= 0 && value.isFinite ? value : nil
    }

    private static func workoutLabel(_ workout: HKWorkout) -> String {
        let name = workoutTypeName(workout)
        let df = DateFormatter()
        df.dateFormat = "MM-dd"
        return "\(name) \(df.string(from: workout.startDate))"
    }

    private static func workoutTypeName(_ workout: HKWorkout) -> String {
        let name: String
        switch workout.workoutActivityType {
        case .running: name = "跑步"
        case .walking: name = "步行"
        case .cycling: name = "骑行"
        case .hiking: name = "徒步"
        case .swimming: name = "游泳"
        default: name = "锻炼"
        }
        return name
    }
}

private enum HealthKitAnchorStore {
    private static let key = "healthKitWorkoutQueryAnchor.v1"

    static func load(defaults: UserDefaults = .standard) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        } catch {
            appLog.error("[Health] Anchor读取失败，将从头增量同步: \(error.localizedDescription)")
            return nil
        }
    }

    static func save(_ anchor: HKQueryAnchor, defaults: UserDefaults = .standard) {
        do {
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: anchor, requiringSecureCoding: true)
            defaults.set(data, forKey: key)
        } catch {
            appLog.error("[Health] Anchor保存失败: \(error.localizedDescription)")
        }
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}
