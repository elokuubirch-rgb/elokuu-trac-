import Foundation
import SwiftData

/// An exact recent window plus an explicitly stale, bounded history preview.
/// It never writes a partial result to full-history, statistics or LOD caches.
enum MapBootstrapSnapshotLoader {
    struct Result: Sendable {
        let interval: DateInterval
        let points: [FootprintSnapshot]
        let footprintRows: Int
        let trajectories: Int
        var rawPoints: [FootprintSnapshot] = []
        var sources: TrajectoryRepository.ScopedSources? = nil
        var dayCacheHit = false
        var timings: [String: Double] = [:]
        var roadMatchTrajectories: [Trajectory] = []
        var activityPlan: RecordedActivityPlan? = nil
    }
    struct Publication: Sendable {
        let recent: Result
        let points: [FootprintSnapshot]
        let months: [Date]
    }

    static func interval(scope: MapTimeScope, now: Date = Date(),
                         calendar: Calendar = .autoupdatingCurrent) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        if scope == .today, let day = calendar.dateInterval(of: .day, for: today) { return day }
        if case .day(let selected) = scope, let day = calendar.dateInterval(of: .day, for: selected) { return day }
        let start = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
        return DateInterval(start: start, end: end)
    }

    static func load(container: ModelContainer, interval: DateInterval) throws -> Result {
        let began = ProcessInfo.processInfo.systemUptime
        let raw = try FootprintReadProjection.load(container: container, interval: interval)
        let rawFinished = ProcessInfo.processInfo.systemUptime
        let sources = try TrajectoryRepository(container: container).loadScopedSources(overlapping: interval)
        let sourceFinished = ProcessInfo.processInfo.systemUptime
        var result = materialize(raw: raw.snapshots, sources: sources, interval: interval)
        result.timings = ["footprintReadSeconds": rawFinished - began,
            "sourceReadSeconds": sourceFinished - rawFinished,
            "projectionSeconds": ProcessInfo.processInfo.systemUptime - sourceFinished]
        return result
    }

    static func materialize(raw: [FootprintSnapshot], sources: TrajectoryRepository.ScopedSources,
                            interval: DateInterval) -> Result {
        let originals = raw.map { TrajectorySampleIdentity.footprint(source: $0.source,
            latitude: $0.lat, longitude: $0.lon, timestamp: $0.t) }
        let resolution = sources.resolution
        let resolved = ResolvedFootprintProjection.load(from: resolution.points.filter {
            $0.point.timestamp >= interval.start && $0.point.timestamp < interval.end
        }, matching: Set(originals))
        var points = raw.enumerated().compactMap { index, point in
            resolved.matchedOriginalIDs.contains(originals[index]) ? nil : point
        }
        points.append(contentsOf: resolved.snapshots)
        points.sort { $0.t < $1.t }
        return Result(interval: interval, points: points, footprintRows: raw.count,
                      trajectories: resolution.trajectories.count, rawPoints: raw, sources: sources,
                      roadMatchTrajectories: resolution.trajectories,
                      activityPlan: RecordedActivityPlanner.plan(trajectories: resolution.trajectories,
                        since: interval.start, visiblePointIDs: Set(resolution.visiblePoints.map { $0.point.id })))
    }

    static func merging(_ recent: Result, into preview: [FootprintSnapshot]) -> [FootprintSnapshot] {
        var result = preview.filter { $0.t < recent.interval.start || $0.t >= recent.interval.end }
        result.append(contentsOf: recent.points)
        result.sort { $0.t < $1.t }
        return result
    }

    static func publication(_ recent: Result, preview: [FootprintSnapshot]) throws -> Publication {
        try Task.checkCancellation()
        let bounded: [FootprintSnapshot]
        if preview.count > MapDisplaySnapshotStore.maximumPoints,
           let thinned = MapDisplaySnapshotStore.previewPoints(preview) {
            bounded = thinned.map(\.snapshot)
        } else { bounded = preview }
        let points = merging(recent, into: bounded)
        var months = Set<Date>()
        let calendar = Calendar.current
        for (index, point) in points.enumerated() {
            if index.isMultiple(of: 5000) { try Task.checkCancellation() }
            if let month = calendar.dateInterval(of: .month, for: point.t) { months.insert(month.start) }
        }
        try Task.checkCancellation()
        return Publication(recent: recent, points: points, months: months.sorted())
    }
}
