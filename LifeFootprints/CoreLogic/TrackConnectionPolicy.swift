import Foundation

public enum ConnectionGapReason: String, Codable, Sendable {
    case invalidMeasurement, nonMonotonicTime, timeGap, distanceGap, poorAccuracy, eventOnly
}
public enum ConnectionDecision: Equatable, Sendable {
    case connected
    case gap(ConnectionGapReason)
    public var isConnected: Bool { if case .connected = self { return true }; return false }
}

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

    public struct Evidence: Equatable, Sendable {
        public let previousAccuracy: Double
        public let currentAccuracy: Double
        public let systemSpeed: Double
        public let derivedSpeed: Double
        public let motionState: MotionState
        public let previousSystemSpeed: Double?

        public init(previousAccuracy: Double, currentAccuracy: Double,
                    systemSpeed: Double, derivedSpeed: Double,
                    motionState: MotionState, previousSystemSpeed: Double? = nil) {
            self.previousAccuracy = previousAccuracy
            self.currentAccuracy = currentAccuracy
            self.systemSpeed = systemSpeed
            self.derivedSpeed = derivedSpeed
            self.motionState = motionState
            self.previousSystemSpeed = previousSystemSpeed
        }
    }

    public static func permitsConnection(source: LocationSampleSource,
                                         elapsed: TimeInterval, distance: Double) -> Bool {
        source == .standard && decision(source: .coreLocation, elapsed: elapsed, distance: distance).isConnected
    }

    public static func permitsConnection(source: LocationSampleSource,
                                         elapsed: TimeInterval, distance: Double,
                                         evidence: Evidence) -> Bool {
        guard source == .standard, elapsed.isFinite, elapsed > 0,
              distance.isFinite, distance >= 0,
              distance <= maximumContinuousDistance else { return false }
        if elapsed <= maximumContinuousInterval { return true }
        guard evidence.previousAccuracy.isFinite,
              evidence.currentAccuracy.isFinite,
              min(evidence.previousAccuracy, evidence.currentAccuracy) >= 0,
              max(evidence.previousAccuracy, evidence.currentAccuracy) <= 35 else {
            return false
        }
        let consistentSpeed: Bool
        if evidence.motionState == .unknown, let previous = evidence.previousSystemSpeed,
           previous.isFinite, (0.8...70).contains(previous),
           evidence.systemSpeed.isFinite, (0.8...70).contains(evidence.systemSpeed),
           evidence.derivedSpeed.isFinite, evidence.derivedSpeed >= 0.5 {
            let mean = (previous + evidence.systemSpeed) / 2
            consistentSpeed = abs(previous - evidence.systemSpeed) <= max(2, mean * 0.4)
                && abs(evidence.derivedSpeed - mean) <= max(1, mean * 0.6)
        } else { consistentSpeed = false }
        guard evidence.motionState == .moving || consistentSpeed else { return false }
        let systemSpeed = evidence.systemSpeed >= 0 && evidence.systemSpeed.isFinite
            ? evidence.systemSpeed : 0
        let measuredSpeed = max(systemSpeed, evidence.derivedSpeed)
        guard measuredSpeed.isFinite, measuredSpeed >= 0 else { return false }
        let maximumInterval: TimeInterval
        switch measuredSpeed {
        case ..<3: maximumInterval = 90
        case ..<8: maximumInterval = 60
        default: maximumInterval = 45
        }
        return elapsed <= maximumInterval
    }
}
