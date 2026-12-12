import Foundation

public enum StopTravelMode: String, Equatable, Sendable {
    case none, automotive, cycling, speed
}

public struct StopToleranceInput: Equatable, Sendable {
    public let now: TimeInterval
    public let intervals: [MotionActivityInterval]
    public let lastFastSpeedAt: TimeInterval?
    public let accuracy: Double
    public let signalDistance: Double?

    public init(now: TimeInterval, intervals: [MotionActivityInterval], lastFastSpeedAt: TimeInterval?,
                accuracy: Double, signalDistance: Double?) {
        self.now = now
        self.intervals = intervals
        self.lastFastSpeedAt = lastFastSpeedAt
        self.accuracy = accuracy
        self.signalDistance = signalDistance
    }
}

public struct StopToleranceDecision: Equatable, Sendable {
    public let dwell: TimeInterval
    public let mode: StopTravelMode
    public let reason: String
    public var exitedAt: TimeInterval?
}

public enum StopTolerancePolicy {
    public static let normalDwell: TimeInterval = 180
    public static let signalDwell: TimeInterval = 600
    public static let trafficDwell: TimeInterval = 300
    public static let recentWindow: TimeInterval = 600
    public static let exitConfirmation: TimeInterval = 60
    public static let liveSlack: TimeInterval = 30
    public static let fastSpeed = 5.0
    public static let minimumSignalRadius = 40.0

    public static func sleepDwell(_ decision: StopToleranceDecision, stationarySince: TimeInterval?,
                                  normal: TimeInterval = normalDwell) -> TimeInterval? {
        if let exitedAt = decision.exitedAt, let stationarySince {
            return max(1, exitedAt - stationarySince + normal)
        }
        return decision.dwell == normal ? nil : decision.dwell
    }

    public static func decide(_ input: StopToleranceInput, normal: TimeInterval = normalDwell) -> StopToleranceDecision {
        let now = input.now
        let current = input.intervals.last { $0.start <= now && $0.end >= now - liveSlack }
        let vehicle = input.intervals.last {
            $0.kind.isVehicle && $0.start <= now && $0.end >= now - recentWindow
        }
        var mode = StopTravelMode.none
        if let vehicle { mode = vehicle.kind == .cycling ? .cycling : .automotive }
        else if let fast = input.lastFastSpeedAt, now >= fast, now - fast <= recentWindow { mode = .speed }
        guard mode != .none else { return .init(dwell: normal, mode: .none, reason: "noVehicle") }
        let nearSignal = input.signalDistance.map {
            $0 <= max(minimumSignalRadius, input.accuracy.isFinite ? input.accuracy : 0)
        } ?? false
        if let current, !current.kind.isVehicle, current.kind != .unknown,
           current.kind != .stationary || !nearSignal,
           now - current.start >= exitConfirmation {
            return .init(dwell: normal, mode: mode, reason: "gotOut", exitedAt: current.start)
        }
        if nearSignal {
            return .init(dwell: max(normal, signalDwell), mode: mode, reason: "signal")
        }
        if mode == .automotive, current?.kind == .automotive {
            return .init(dwell: max(normal, trafficDwell), mode: mode, reason: "trafficInCar")
        }
        return .init(dwell: normal, mode: mode, reason: "elsewhere")
    }
}
