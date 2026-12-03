import Foundation

/// A silence check can run only while the process is executing. It also runs
/// at real foreground/wakeup opportunities; it is not a promise to wake iOS.
public struct LocationContinuityPolicy: Sendable {
    public struct Configuration: Sendable {
        public var movingTimeout: TimeInterval
        public var idleTimeout: TimeInterval
        public var stationaryTimeout: TimeInterval
        public var restartCooldown: TimeInterval
        public var acquisitionDuration: TimeInterval

        public init(movingTimeout: TimeInterval = 45, idleTimeout: TimeInterval = 90,
                    stationaryTimeout: TimeInterval = 300, restartCooldown: TimeInterval = 30,
                    acquisitionDuration: TimeInterval = 20) {
            self.movingTimeout = movingTimeout.isFinite ? max(0.01, movingTimeout) : 45
            self.idleTimeout = idleTimeout.isFinite ? max(0.01, idleTimeout) : 90
            self.stationaryTimeout = stationaryTimeout.isFinite ? max(0.01, stationaryTimeout) : 300
            self.restartCooldown = restartCooldown.isFinite ? max(0.01, restartCooldown) : 30
            self.acquisitionDuration = acquisitionDuration.isFinite ? max(0.01, acquisitionDuration) : 20
        }
    }
    public let configuration: Configuration
    public init(configuration: Configuration = .init()) { self.configuration = configuration }

    public func deadline(state: BackgroundTrackingState, lastReceipt: TimeInterval?,
                         startedAt: TimeInterval?, lastAcquisition: TimeInterval? = nil) -> TimeInterval? {
        guard let startedAt, startedAt.isFinite else { return nil }
        let anchor = [startedAt, lastReceipt, lastAcquisition].compactMap { $0 }
            .filter(\.isFinite).max() ?? startedAt
        let timeout: TimeInterval
        switch state {
        case .moving, .confirmingMovement: timeout = configuration.movingTimeout
        case .lowPower: timeout = configuration.idleTimeout
        case .stationary: timeout = configuration.stationaryTimeout
        }
        return max(anchor + timeout, startedAt + configuration.restartCooldown)
    }

    public func needsRecovery(now: TimeInterval, state: BackgroundTrackingState,
                              lastReceipt: TimeInterval?, startedAt: TimeInterval?,
                              lastAcquisition: TimeInterval? = nil) -> Bool {
        guard now.isFinite, let deadline = deadline(state: state, lastReceipt: lastReceipt,
            startedAt: startedAt, lastAcquisition: lastAcquisition) else { return false }
        return now >= deadline
    }
}
