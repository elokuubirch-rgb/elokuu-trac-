import Foundation

public enum RecordingEventKind: String, Codable, Sendable {
    case standardBatch, wakeupBatch, visitArrival, visitDeparture
    case launch, foreground, background, authorization, paused, resumed, serviceFailure
    case recordingEnabled, recordingDisabled, clockChanged
    case continuityRecovery
}
public struct RecordingLifecycleEvent: Codable, Sendable {
    public let kind: RecordingEventKind
    public let timestamp: Date
    public let detail: Int?
    public init(kind: RecordingEventKind, timestamp: Date = Date(), detail: Int? = nil) {
        self.kind = kind; self.timestamp = timestamp; self.detail = detail
    }
}
