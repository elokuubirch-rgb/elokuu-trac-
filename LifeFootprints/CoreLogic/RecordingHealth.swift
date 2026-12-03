import Foundation

public enum RecordingStorageIssue: String, Codable, Sendable {
    case diskFull, protectedData, database, queueFull, modelUnavailable, resetPending
}
public struct RecordingHealthSnapshot: Equatable, Codable, Sendable {
    public var rawCommitted = 0
    public var replayed = 0
    public var duplicateMeasurements = 0
    public var materialized = 0
    public var recoveryAttempts = 0
    public var queueHighWater = 0
    public var pendingWindow = 0
    public var pendingWrites = 0
    public var lastReceiptAt: Date?
    public var lastSavedAt: Date?
    public var storageIssue: RecordingStorageIssue?
    public var callbackToCommitMilliseconds: Double?
    public var latestDerivedSpeed: Double?
    public var latestAccuracy: Double?
    /// Lifetime since this projection was introduced; separate from run counters.
    public var durations: RecordingDurationSummary?
    public init() {}
}
