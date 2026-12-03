import Foundation

public enum ConnectionGapReason: String, Codable, Sendable {
    case invalidMeasurement, nonMonotonicTime, timeGap, distanceGap, poorAccuracy, eventOnly
}
public enum ConnectionDecision: Equatable, Sendable {
    case connected
    case gap(ConnectionGapReason)
    public var isConnected: Bool { if case .connected = self { return true }; return false }
}

/// One owner for recording, historical geometry, distance and photo interpolation.
public enum TrackConnectionPolicy {
    public static let version = 2
    public static let maximumContinuousInterval: TimeInterval = 30
    public static let maximumContinuousDistance: Double = 5_000
    public static let maximumPhotoInterpolationInterval: TimeInterval = 120
    public static let maximumConnectionAccuracy: Double = 65

    public static func decision(source: TrajectorySource, elapsed: TimeInterval,
                                distance: Double, accuracy: Double = 0) -> ConnectionDecision {
        guard elapsed.isFinite, distance.isFinite, accuracy.isFinite,
              distance >= 0, accuracy >= 0 else { return .gap(.invalidMeasurement) }
        guard elapsed > 0 else { return .gap(.nonMonotonicTime) }
        guard source != .inferred else { return .gap(.eventOnly) }
        let interval = source == .coreLocation ? maximumContinuousInterval : 45 * 60
        let maximumDistance = source == .coreLocation ? maximumContinuousDistance : 3_000
        guard elapsed <= interval else { return .gap(.timeGap) }
        guard distance <= maximumDistance else { return .gap(.distanceGap) }
        guard accuracy <= maximumConnectionAccuracy else { return .gap(.poorAccuracy) }
        return .connected
    }

    public static func permitsConnection(source: LocationSampleSource,
                                         elapsed: TimeInterval, distance: Double) -> Bool {
        source == .standard && decision(source: .coreLocation, elapsed: elapsed, distance: distance).isConnected
    }
}
