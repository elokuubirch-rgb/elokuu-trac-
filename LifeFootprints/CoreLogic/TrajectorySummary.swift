import Foundation

/// Only measured edges inside a source/session/segment contribute distance.
/// Daily values split an edge's distance at UTC midnight, without inventing points.
public struct TrajectorySummary: Equatable, Sendable {
    public let distanceMeters: Double
    public let connectedEdgeCount: Int
    public let dailyDistanceMeters: [Int: Double]

    public init(trajectories: [Trajectory]) {
        var total = 0.0, edges = 0
        var daily: [Int: Double] = [:]
        for trajectory in trajectories {
            for segment in trajectory.segments {
                for (a, b) in zip(segment.points, segment.points.dropFirst()) {
                    let duration = b.timestamp.timeIntervalSince(a.timestamp)
                    let distance = GeoMath.distanceMeters(from: (a.latitude, a.longitude), to: (b.latitude, b.longitude))
                    guard TrackConnectionPolicy.decision(source: trajectory.source, elapsed: duration,
                        distance: distance, accuracy: max(a.horizontalAccuracy ?? 0, b.horizontalAccuracy ?? 0)).isConnected else { continue }
                    total += distance; edges += 1
                    var cursor = a.timestamp.timeIntervalSince1970
                    let end = b.timestamp.timeIntervalSince1970
                    while cursor < end {
                        let day = Int(floor(cursor / 86_400))
                        let boundary = min(end, Double(day + 1) * 86_400)
                        daily[day, default: 0] += distance * (boundary - cursor) / duration
                        cursor = boundary
                    }
                }
            }
        }
        distanceMeters = total; connectedEdgeCount = edges; dailyDistanceMeters = daily
    }

    private init(distance: Double, edges: Int, daily: [Int: Double]) {
        distanceMeters = distance; connectedEdgeCount = edges; dailyDistanceMeters = daily
    }

    public static func from(snapshots: [FootprintSnapshot], alreadySorted: Bool = false) -> TrajectorySummary {
        struct Boundary: Hashable {
            let source: String
            let session: String?
            let segment: String?
            let trajectory: String?
        }
        var previous: [Boundary: FootprintSnapshot] = [:]
        var total = 0.0, edges = 0
        var daily: [Int: Double] = [:]
        for point in (alreadySorted ? snapshots : snapshots.sorted(by: { $0.t < $1.t })) {
            let source: TrajectorySource
            switch point.source {
            case "gps": source = .coreLocation
            case "health": source = .healthWorkout
            case "csv":
                // Unclassified CSV places have no evidence of a measured trip.
                guard point.sessionID != nil || point.trajectoryID != nil else { continue }
                source = .imported
            default: continue
            }
            let key = Boundary(source: point.source, session: point.sessionID,
                               segment: point.segmentID, trajectory: point.trajectoryID)
            guard !point.isSuppressedDuplicate,
                  GeoMath.isValid(latitude: point.lat, longitude: point.lon),
                  point.t.timeIntervalSince1970.isFinite else {
                previous.removeValue(forKey: key); continue
            }
            defer { previous[key] = point }
            guard let old = previous[key], old.connectionEligible, point.connectionEligible else { continue }
            let duration = point.t.timeIntervalSince(old.t)
            let distance = GeoMath.distanceMeters(from: (old.lat, old.lon), to: (point.lat, point.lon))
            guard TrackConnectionPolicy.decision(source: source, elapsed: duration, distance: distance).isConnected else { continue }
            total += distance; edges += 1
            var cursor = old.t.timeIntervalSince1970
            let end = point.t.timeIntervalSince1970
            while cursor < end {
                let day = Int(floor(cursor / 86_400)), boundary = min(end, Double(Int(floor(cursor / 86_400)) + 1) * 86_400)
                daily[day, default: 0] += distance * (boundary - cursor) / duration
                cursor = boundary
            }
        }
        return .init(distance: total, edges: edges, daily: daily)
    }
}
