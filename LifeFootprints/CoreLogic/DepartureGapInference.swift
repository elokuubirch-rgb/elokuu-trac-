import Foundation

public struct DepartureConnector: Equatable, Sendable {
    public let kind: MotionActivityKind
    public let movementStart: TimeInterval
    public let movementSeconds: TimeInterval
}

public enum DepartureGapInference {
    public static let minimumLead: TimeInterval = 60
    public static let minimumDistance = 80.0
    public static let maximumMovement: TimeInterval = 30 * 60

    static func maximumSpeed(_ kind: MotionActivityKind) -> Double {
        switch kind {
        case .automotive: return 42
        case .cycling: return 12
        default: return 6
        }
    }

    public static func infer(from: GapFix, to: GapFix, intervals: [MotionActivityInterval]) -> DepartureConnector? {
        guard GeoMath.isValid(latitude: from.latitude, longitude: from.longitude),
              GeoMath.isValid(latitude: to.latitude, longitude: to.longitude),
              to.time - from.time >= minimumLead else { return nil }
        let distance = GeoMath.distanceMeters(from: (from.latitude, from.longitude), to: (to.latitude, to.longitude))
        guard distance >= minimumDistance else { return nil }
        var seconds: [MotionActivityKind: TimeInterval] = [:]
        var first: TimeInterval?
        for interval in intervals where interval.kind.isMovement {
            let start = max(interval.start, from.time)
            let end = min(interval.end, to.time)
            guard end > start else { continue }
            seconds[interval.kind, default: 0] += end - start
            first = min(first ?? start, start)
        }
        let total = seconds.values.reduce(0, +)
        guard let first, to.time - first >= minimumLead, total >= minimumLead, total <= maximumMovement,
              let dominant = seconds.max(by: { $0.value < $1.value })?.key,
              distance / total <= maximumSpeed(dominant) else { return nil }
        return DepartureConnector(kind: dominant, movementStart: first, movementSeconds: total)
    }
}
