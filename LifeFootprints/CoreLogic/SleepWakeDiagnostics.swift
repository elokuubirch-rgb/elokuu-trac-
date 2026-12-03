import Foundation

public struct SleepWakeDiagnostics: Equatable, Codable, Sendable {
    public private(set) var sleepCount = 0
    public private(set) var backToSleepCount = 0
    public private(set) var ignoredWakeCount = 0
    public private(set) var wakeCounts: [String: Int] = [:]
    public private(set) var lastSleepRadius: Double?
    public private(set) var lastSleepAt: Date?
    public private(set) var lastWakeAt: Date?
    public private(set) var lastWakeSource: SleepWakeSource?
    public private(set) var longestMovingGapSeconds: Double = 0
    private var lastMovingReceipt: TimeInterval?

    public init() {}

    public var totalWakeCount: Int { wakeCounts.values.reduce(0, +) }

    public func wakeCount(_ source: SleepWakeSource) -> Int { wakeCounts[source.rawValue] ?? 0 }

    public mutating func recordSleep(radius: Double, at date: Date) {
        sleepCount += 1
        lastSleepRadius = radius
        lastSleepAt = date
        lastMovingReceipt = nil
    }

    public mutating func recordBackToSleep(radius: Double, at date: Date) {
        backToSleepCount += 1
        lastSleepRadius = radius
        lastSleepAt = date
        lastMovingReceipt = nil
    }

    public mutating func recordWake(_ source: SleepWakeSource, at date: Date) {
        wakeCounts[source.rawValue, default: 0] += 1
        lastWakeSource = source
        lastWakeAt = date
    }

    public mutating func recordIgnoredWake() { ignoredWakeCount += 1 }

    public mutating func noteMovingReceipt(at uptime: TimeInterval) {
        if let last = lastMovingReceipt, uptime >= last {
            longestMovingGapSeconds = max(longestMovingGapSeconds, uptime - last)
        }
        lastMovingReceipt = uptime
    }

    public mutating func endMovingRun() { lastMovingReceipt = nil }
}
