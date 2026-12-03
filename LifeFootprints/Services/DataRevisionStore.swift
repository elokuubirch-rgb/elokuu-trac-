import Foundation

extension Notification.Name {
    static let dataRevisionChanged = Notification.Name("dataRevisionChanged")
}

struct DataRevisionDomains: OptionSet, Sendable, Equatable {
    let rawValue: Int

    static let trajectory = Self(rawValue: 1 << 0)
    static let photo = Self(rawValue: 1 << 1)
    static let place = Self(rawValue: 1 << 2)
    static let stats = Self(rawValue: 1 << 3)
    static let evidence = Self(rawValue: 1 << 4)
}

struct DataRevisionSnapshot: Equatable, Sendable {
    let trajectory: Int
    let photo: Int
    let place: Int
    let stats: Int
    var evidence: Int = 0
}

struct DataRevisionChange: Sendable {
    let domains: DataRevisionDomains
    let previous: DataRevisionSnapshot
    let current: DataRevisionSnapshot
    let reason: String
}

enum DataRevisionStore {
    private static let lock = NSLock()
    private static let trajectoryKey = "dataRevision.trajectory.v1"
    private static let photoKey = "dataRevision.photo.v1"
    private static let placeKey = "dataRevision.place.v1"
    private static let statsKey = "dataRevision.stats.v1"
    private static let evidenceKey = "dataRevision.evidence.v1"
    private static let gpsSessionChangesKey = "dataRevision.gpsSessionChanges.v1"
    private static let workoutOnlyChangesKey = "dataRevision.workoutOnlyChanges.v1"
    private static let displaySafetyKey = "dataRevision.displaySafety.v1"
    private static let mapDayInputsKey = "dataRevision.mapDayInputs.v1"

    static func mapDayInputRevision(defaults: UserDefaults = .standard) -> Int {
        lock.withLock { defaults.integer(forKey: mapDayInputsKey) }
    }

    static func displaySafetyRevision(defaults: UserDefaults = .standard) -> Int {
        lock.withLock { defaults.integer(forKey: displaySafetyKey) }
    }

    static func snapshot(defaults: UserDefaults = .standard) -> DataRevisionSnapshot {
        lock.withLock { snapshotUnlocked(defaults: defaults) }
    }

    static func changedGPSSessions(after previous: Int, through current: Int,
                                   defaults: UserDefaults = .standard) -> Set<String>? {
        lock.withLock {
            guard current > previous, current - previous <= 128,
                  defaults.integer(forKey: trajectoryKey) == current else { return nil }
            let workouts = Set(defaults.stringArray(forKey: workoutOnlyChangesKey) ?? [])
            let gps = defaults.dictionary(forKey: gpsSessionChangesKey) as? [String: [String]] ?? [:]
            var result = Set<String>()
            for version in (previous + 1)...current {
                let key = String(version)
                if workouts.contains(key) { continue }
                guard let sessions = gps[key] else { return nil }
                result.formUnion(sessions)
            }
            return result
        }
    }

    @discardableResult
    static func commit(_ domains: DataRevisionDomains, reason: String,
                       invalidatesDisplay: Bool = true,
                       workoutTrajectoriesOnly: Bool = false,
                       changedGPSSessions: Set<String>? = nil,
                       journalBackedGPSAppend: Bool = false,
                       defaults: UserDefaults = .standard,
                       publish: Bool = true) -> DataRevisionChange? {
        guard !domains.isEmpty else { return nil }
        let change = lock.withLock { () -> DataRevisionChange in
            let previous = snapshotUnlocked(defaults: defaults)
            if !domains.intersection([.trajectory, .place]).isEmpty,
               !(journalBackedGPSAppend && !invalidatesDisplay
                 && domains.contains(.trajectory) && domains.contains(.place)
                 && changedGPSSessions != nil) {
                defaults.set(defaults.integer(forKey: mapDayInputsKey) + 1, forKey: mapDayInputsKey)
            }
            if invalidatesDisplay, !domains.intersection([.trajectory, .place]).isEmpty {
                defaults.set(defaults.integer(forKey: displaySafetyKey) + 1,
                             forKey: displaySafetyKey)
            }
            if domains.contains(.trajectory) {
                defaults.set(previous.trajectory + 1, forKey: trajectoryKey)
                var gps = defaults.dictionary(forKey: gpsSessionChangesKey) as? [String: [String]] ?? [:]
                if let sessions = changedGPSSessions { gps[String(previous.trajectory + 1)] = Array(sessions) }
                gps = gps.filter { (Int($0.key) ?? 0) > previous.trajectory - 128 }
                defaults.set(gps, forKey: gpsSessionChangesKey)
                var known = defaults.stringArray(forKey: workoutOnlyChangesKey) ?? []
                if workoutTrajectoriesOnly { known.append(String(previous.trajectory + 1)) }
                known = known.filter { (Int($0) ?? 0) > previous.trajectory - 128 }
                defaults.set(known, forKey: workoutOnlyChangesKey)
            }
            if domains.contains(.photo) { defaults.set(previous.photo + 1, forKey: photoKey) }
            if domains.contains(.place) { defaults.set(previous.place + 1, forKey: placeKey) }
            if domains.contains(.stats) { defaults.set(previous.stats + 1, forKey: statsKey) }
            if domains.contains(.evidence) { defaults.set(previous.evidence + 1, forKey: evidenceKey) }
            return DataRevisionChange(
                domains: domains, previous: previous,
                current: snapshotUnlocked(defaults: defaults), reason: reason)
        }
        guard publish else { return change }

        let post = {
            #if DEBUG
            PerformanceDiagnostics.event(
                "DataRevision.changed",
                metadata: "reason=\(reason) domains=\(domains.rawValue) trajectory=\(change.current.trajectory) invalidatesDisplay=\(invalidatesDisplay)")
            PerformanceDiagnostics.count("dataImported.post.total")
            #endif
            NotificationCenter.default.post(name: .dataRevisionChanged, object: change)
            NotificationCenter.default.post(name: .dataImported, object: change)
        }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
        return change
    }

    private static func snapshotUnlocked(defaults: UserDefaults) -> DataRevisionSnapshot {
        DataRevisionSnapshot(
            trajectory: defaults.integer(forKey: trajectoryKey),
            photo: defaults.integer(forKey: photoKey),
            place: defaults.integer(forKey: placeKey),
            stats: defaults.integer(forKey: statsKey),
            evidence: defaults.integer(forKey: evidenceKey))
    }
}

enum HealthSyncInvalidationPolicy {
    static func domains(workoutInsertedOrUpdated: Bool, workoutDeleted: Bool,
                        routeInsertedOrUpdated: Bool, routeDeleted: Bool)
        -> DataRevisionDomains {
        var result: DataRevisionDomains = []
        if workoutInsertedOrUpdated || workoutDeleted { result.insert(.stats) }
        if routeInsertedOrUpdated || routeDeleted {
            result.formUnion([.trajectory, .stats])
        }
        return result
    }
}
