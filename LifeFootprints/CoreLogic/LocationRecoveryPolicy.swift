import Foundation

/// Recovery scheduling uses monotonic time. Repeated delegate errors cannot
/// postpone an existing attempt or create multiple retries.
public struct LocationRecoveryPolicy: Sendable {
    public struct Configuration: Sendable {
        public var initialDelay: TimeInterval
        public var maximumDelay: TimeInterval
        public var recentSuccessInterval: TimeInterval
        public var foregroundThrottle: TimeInterval

        public init(initialDelay: TimeInterval = 30, maximumDelay: TimeInterval = 300,
                    recentSuccessInterval: TimeInterval = 30,
                    foregroundThrottle: TimeInterval = 10) {
            self.initialDelay = initialDelay.isFinite ? max(0.01, initialDelay) : 30
            self.maximumDelay = maximumDelay.isFinite
                ? max(self.initialDelay, maximumDelay) : max(self.initialDelay, 300)
            self.recentSuccessInterval = recentSuccessInterval.isFinite
                ? max(0, recentSuccessInterval) : 30
            self.foregroundThrottle = foregroundThrottle.isFinite
                ? max(0, foregroundThrottle) : 10
        }
    }

    public let configuration: Configuration
    public private(set) var failureCount = 0
    public private(set) var nextRetryUptime: TimeInterval?
    private var retryDelay: TimeInterval?
    private var lastSuccessUptime: TimeInterval?
    private var lastForegroundAttempt: TimeInterval?

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    @discardableResult
    public mutating func failed(at uptime: TimeInterval) -> TimeInterval {
        if let nextRetryUptime { return nextRetryUptime }
        failureCount += 1
        let delay = min(configuration.maximumDelay,
                        retryDelay.map { $0 * 2 } ?? configuration.initialDelay)
        retryDelay = delay
        let deadline = uptime + delay
        nextRetryUptime = deadline
        return deadline
    }

    public mutating func succeeded(at uptime: TimeInterval) {
        failureCount = 0
        retryDelay = nil
        nextRetryUptime = nil
        lastSuccessUptime = uptime
    }

    /// A consumed attempt is followed by another only if the service reports
    /// another failure. This is not a periodic keep-alive timer.
    public mutating func takeRetryIfDue(at uptime: TimeInterval) -> Bool {
        guard let deadline = nextRetryUptime, uptime >= deadline else { return false }
        nextRetryUptime = nil
        return !hasRecentSuccess(at: uptime)
    }

    public mutating func takeForegroundRetry(at uptime: TimeInterval) -> Bool {
        guard failureCount > 0, !hasRecentSuccess(at: uptime),
              lastForegroundAttempt.map({ uptime - $0 >= configuration.foregroundThrottle })
                ?? true else { return false }
        lastForegroundAttempt = uptime
        nextRetryUptime = nil
        return true
    }

    public mutating func cancel() {
        failureCount = 0
        retryDelay = nil
        nextRetryUptime = nil
        lastSuccessUptime = nil
        lastForegroundAttempt = nil
    }

    private func hasRecentSuccess(at uptime: TimeInterval) -> Bool {
        lastSuccessUptime.map { uptime - $0 < configuration.recentSuccessInterval } ?? false
    }
}
