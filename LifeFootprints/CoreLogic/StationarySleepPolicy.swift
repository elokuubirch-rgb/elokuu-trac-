import Foundation

public enum SleepWakeSource: String, Codable, CaseIterable, Sendable {
    case geofenceExit, significantChange, visit, foreground, relaunch
}

public struct StationarySleepConfiguration: Equatable, Sendable {
    public var stationaryDwell: TimeInterval = 180
    public var minimumRadius: Double = 100
    public var maximumRadius: Double = 200
    public var accuracyMultiplier: Double = 2
    public var movementWindow: TimeInterval = 120
    public var rewakeBackoff: TimeInterval = 600
    public var worstMovingAccuracy: Double = 100
    public var movementEvidenceWindow: TimeInterval = 300
    public init() {}
}

public struct StationarySleepPolicy: Equatable, Codable, Sendable {
    public enum Phase: String, Codable, Sendable { case awake, sleeping, probing }

    public private(set) var phase: Phase = .awake
    public private(set) var stationarySince: TimeInterval?
    public private(set) var probeDeadline: TimeInterval?
    public private(set) var stopID = 0
    public private(set) var lastWakeAt: TimeInterval?
    public private(set) var lastWakeStopID: Int?
    public private(set) var movementEvidenceAt: TimeInterval?
    public var configuration = StationarySleepConfiguration()
    public var dwellOverride: TimeInterval?

    private enum CodingKeys: String, CodingKey {
        case phase, stationarySince, probeDeadline, stopID, lastWakeAt, lastWakeStopID
    }

    public init(configuration: StationarySleepConfiguration = .init()) {
        self.configuration = configuration
    }

    public var isSleeping: Bool { phase == .sleeping }

    public func hasRecentMovementEvidence(now: TimeInterval) -> Bool {
        guard let at = movementEvidenceAt else { return false }
        return now >= at && now - at < configuration.movementEvidenceWindow
    }

    public mutating func noteMovementEvidence(now: TimeInterval) {
        movementEvidenceAt = now
        stationarySince = nil
        if phase == .probing {
            phase = .awake
            probeDeadline = nil
        }
    }

    public static func radius(forAccuracy accuracy: Double,
                              configuration: StationarySleepConfiguration = .init()) -> Double {
        guard accuracy.isFinite, accuracy >= 0 else { return configuration.minimumRadius }
        return min(configuration.maximumRadius,
                   max(configuration.minimumRadius, accuracy * configuration.accuracyMultiplier))
    }

    public static func movingAccuracy(_ requested: Double,
                                      configuration: StationarySleepConfiguration = .init()) -> Double {
        guard requested.isFinite, requested > 0 else { return configuration.worstMovingAccuracy }
        return min(requested, configuration.worstMovingAccuracy)
    }

    public mutating func observe(stationary: Bool, moving: Bool, now: TimeInterval) {
        switch phase {
        case .awake:
            if stationary, !hasRecentMovementEvidence(now: now) {
                stationarySince = stationarySince ?? now
            } else {
                stationarySince = nil
            }
        case .probing:
            if moving { phase = .awake; probeDeadline = nil; stationarySince = nil }
        case .sleeping:
            break
        }
    }

    public func nextDeadline(appIsActive: Bool) -> TimeInterval? {
        guard !appIsActive else { return nil }
        switch phase {
        case .awake:
            return stationarySince.map {
                max($0 + (dwellOverride ?? configuration.stationaryDwell),
                    movementEvidenceAt.map { $0 + configuration.movementEvidenceWindow } ?? 0)
            }
        case .probing: return probeDeadline
        case .sleeping: return nil
        }
    }

    public func sleepDue(now: TimeInterval, appIsActive: Bool) -> Bool {
        phase == .awake && !hasRecentMovementEvidence(now: now)
            && nextDeadline(appIsActive: appIsActive).map { now >= $0 } == true
    }

    public func probeExpired(now: TimeInterval, appIsActive: Bool) -> Bool {
        phase == .probing && nextDeadline(appIsActive: appIsActive).map { now >= $0 } == true
    }

    public mutating func sleep() {
        if phase == .awake { stopID += 1 }
        phase = .sleeping
        stationarySince = nil
        probeDeadline = nil
    }

    public mutating func wake(source: SleepWakeSource, now: TimeInterval) -> Bool {
        switch phase {
        case .awake:
            return false
        case .probing:
            guard source == .geofenceExit else { return false }
            probeDeadline = now + configuration.movementWindow
            return true
        case .sleeping:
            if source != .geofenceExit, source != .foreground,
               let last = lastWakeAt, lastWakeStopID == stopID,
               now >= last, now - last < configuration.rewakeBackoff {
                return false
            }
            phase = .probing
            probeDeadline = now + configuration.movementWindow
            lastWakeAt = now
            lastWakeStopID = stopID
            return true
        }
    }

    public mutating func resumeAwake(now: TimeInterval) {
        phase = .awake
        probeDeadline = nil
        stationarySince = now
    }

    public mutating func reset() {
        phase = .awake
        probeDeadline = nil
        stationarySince = nil
        movementEvidenceAt = nil
    }
}
