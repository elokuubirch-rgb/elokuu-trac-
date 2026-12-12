import Foundation
import SwiftData

enum WorkoutRouteStore {
    struct TrackInfo: Equatable {
        let routeID: String
        let workoutID: String
        let pointCount: Int
        let startTime: Date
        let endTime: Date
    }

    static func supportsTracks(_ context: ModelContext) -> Bool {
        context.container.schema.entities.contains { $0.name == "WorkoutRouteTrack" }
    }

    static func trackInfos(in context: ModelContext, workoutIDs: Set<String>? = nil,
                           overlapping interval: DateInterval? = nil) -> [TrackInfo] {
        guard supportsTracks(context) else { return [] }
        var descriptor = FetchDescriptor<WorkoutRouteTrack>()
        if let interval {
            let start = interval.start, end = interval.end
            descriptor.predicate = #Predicate { $0.startTime < end && $0.endTime >= start }
        }
        descriptor.propertiesToFetch = [\.routeID, \.workoutID, \.pointCount, \.startTime, \.endTime]
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.compactMap { row in
            if let workoutIDs, !workoutIDs.contains(row.workoutID) { return nil }
            return TrackInfo(routeID: row.routeID, workoutID: row.workoutID,
                             pointCount: row.pointCount, startTime: row.startTime, endTime: row.endTime)
        }
    }

    static func track(routeID: String, in context: ModelContext) -> WorkoutRouteTrack? {
        guard supportsTracks(context) else { return nil }
        var descriptor = FetchDescriptor<WorkoutRouteTrack>(
            predicate: #Predicate { $0.routeID == routeID })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    static func decode(_ track: WorkoutRouteTrack) -> [RoutePointValue]? {
        guard track.formatVersion == WorkoutRouteCodec.formatVersion,
              let points = WorkoutRouteCodec.decode(track.payload),
              points.count == track.pointCount else {
            appLog.error("[RouteStore] 路线块解码失败 \(track.routeID)")
            return nil
        }
        return points
    }

    static func value(from row: WorkoutRoutePoint) -> RoutePointValue {
        RoutePointValue(
            latitude: row.latitude, longitude: row.longitude, altitude: row.altitude,
            timestamp: row.timestamp, horizontalAccuracy: row.horizontalAccuracy,
            verticalAccuracy: row.verticalAccuracy, speed: row.speed, course: row.course,
            segmentIndex: row.segmentIndex, pointIndex: row.pointIndex)
    }

    static func orderedRows(routeID: String, in context: ModelContext) throws -> [WorkoutRoutePoint] {
        let rows = try context.fetch(FetchDescriptor<WorkoutRoutePoint>(
            predicate: #Predicate { $0.routeID == routeID }))
        return rows.enumerated().sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            if (a.segmentIndex ?? 0) != (b.segmentIndex ?? 0) { return (a.segmentIndex ?? 0) < (b.segmentIndex ?? 0) }
            if (a.pointIndex ?? 0) != (b.pointIndex ?? 0) { return (a.pointIndex ?? 0) < (b.pointIndex ?? 0) }
            if a.timestamp != b.timestamp { return a.timestamp < b.timestamp }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func chronological(_ points: [RoutePointValue]) -> [RoutePointValue] {
        points.enumerated().sorted {
            $0.element.timestamp == $1.element.timestamp
                ? $0.offset < $1.offset : $0.element.timestamp < $1.element.timestamp
        }.map(\.element)
    }

    static func makeTrack(routeID: String, workoutID: String, points: [RoutePointValue]) -> WorkoutRouteTrack? {
        guard let summary = WorkoutRouteCodec.summary(of: points),
              let payload = WorkoutRouteCodec.encode(points) else { return nil }
        return WorkoutRouteTrack(
            routeID: routeID, workoutID: workoutID, pointCount: summary.pointCount,
            startTime: summary.startTime, endTime: summary.endTime,
            minLat: summary.minLatitude, maxLat: summary.maxLatitude,
            minLon: summary.minLongitude, maxLon: summary.maxLongitude,
            payload: payload, formatVersion: WorkoutRouteCodec.formatVersion)
    }

    static func verify(_ points: [RoutePointValue], against payload: Data) -> Bool {
        guard let decoded = WorkoutRouteCodec.decode(payload), decoded.count == points.count else {
            return false
        }
        guard let first = points.first, let last = points.last,
              WorkoutRouteCodec.matches(first, decoded[0]),
              WorkoutRouteCodec.matches(last, decoded[decoded.count - 1]) else {
            return points.isEmpty
        }
        return zip(points, decoded).allSatisfy { WorkoutRouteCodec.matches($0, $1) }
    }

    static func deleteTracks(workoutID: String, in context: ModelContext) throws -> Bool {
        guard supportsTracks(context) else { return false }
        let predicate = #Predicate<WorkoutRouteTrack> { $0.workoutID == workoutID }
        guard try context.fetchCount(FetchDescriptor(predicate: predicate)) > 0 else { return false }
        try context.delete(model: WorkoutRouteTrack.self, where: predicate)
        return true
    }

    static func backupPoints(container: ModelContainer,
                             _ write: (BackupWorkoutPoint) throws -> Void) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let infos = trackInfos(in: context).sorted {
            ($0.workoutID, $0.startTime, $0.routeID) < ($1.workoutID, $1.startTime, $1.routeID)
        }
        for info in infos {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let track = track(routeID: info.routeID, in: context),
                      let points = decode(track) else { throw CocoaError(.coderReadCorrupt) }
                let sourceIdentifier = try routeSourceIdentifier(info.routeID, in: context)
                for point in points {
                    try write(BackupWorkoutPoint(
                        workoutID: info.workoutID, routeID: info.routeID, point: point,
                        sourceIdentifier: sourceIdentifier))
                }
            }
        }
    }

    static func routeSourceIdentifier(_ routeID: String, in context: ModelContext) throws -> String? {
        var descriptor = FetchDescriptor<WorkoutRouteRecord>(
            predicate: #Predicate { $0.routeID == routeID })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first?.sourceIdentifier
    }
}
