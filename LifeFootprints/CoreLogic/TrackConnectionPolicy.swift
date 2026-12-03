import Foundation

/// 接受测量点不等于有连续路径证据。只决定断线，不删除点或生成坐标。
public enum TrackConnectionPolicy {
    public static let maximumContinuousInterval: TimeInterval = 30
    public static let maximumContinuousDistance: Double = 5_000
    public static let maximumPhotoInterpolationInterval: TimeInterval = 120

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
        source == .standard && elapsed > 0 && elapsed <= maximumContinuousInterval
            && distance.isFinite && distance >= 0 && distance <= maximumContinuousDistance
    }

    /// A longer gap is continuous only when it comes from standard updates and
    /// both endpoints provide good moving evidence. Ambiguous and recovery-only
    /// sources retain the conservative 30-second behavior.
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
        // Unknown motion is not itself a break when two independent system speed
        // measurements agree with the endpoint displacement. A confirmed stationary
        // state, missing speed, recovery source, or contradictory evidence still breaks.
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
