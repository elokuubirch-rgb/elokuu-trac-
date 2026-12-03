import Foundation

public struct RecordingIntent: Equatable, Codable, Sendable {
    public private(set) var wanted: Bool

    public init(wanted: Bool = false) { self.wanted = wanted }

    public mutating func userEnabled() { wanted = true }

    public mutating func userDisabled() { wanted = false }

    public func shouldResume(alwaysAuthorized: Bool, recordingActive: Bool) -> Bool {
        wanted && alwaysAuthorized && !recordingActive
    }
}
