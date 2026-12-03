import Foundation

public enum RecordingCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        return try decoder.decode(type, from: data)
    }
}

/// Complete bounded filtering state. Raw receipt and checkpoint have separate
/// commits, so raw records beyond lastSequence remain available after a crash.
public struct RecordingCheckpoint: Codable, Sendable {
    public var version = 1
    public var algorithmVersion = 2
    public var epoch: UUID
    public var lastSequence: Int64 = 0
    public var runID: UUID?
    public var lastLiveTimestamp: Date?
    public var lastReceivedAt: Date?
    public var lastReceivedUptime: TimeInterval?
    /// Optional for pre-duration checkpoints. Never reconstruct missing history
    /// from thinned route points or already-pruned raw receipts.
    public var durations: RecordingDurationAccumulator?
    public var pipeline = CoreLocationPipeline()
    public var recorder = AutomaticTrajectoryRecorder()
    public var configuration = LocationFilterConfiguration()

    public init(epoch: UUID) { self.epoch = epoch }

    public mutating func draft(for point: FinalizedTrackPoint) -> FootprintDraft {
        var draft = recorder.draft(for: point)
        draft.recordingReceiptKey = "\(epoch.uuidString)/\(point.candidateID.uuidString)/v\(algorithmVersion)"
        return draft
    }
}

public struct RecordingEnvelope: Codable, Sendable {
    public let eventKind: RecordingEventKind?
    public let sample: RawLocationSample
    public let receivedAt: Date
    public let receivedUptime: TimeInterval
    public let runID: UUID
    public let configuration: LocationFilterConfiguration

    public init(sample: RawLocationSample, receivedAt: Date, receivedUptime: TimeInterval,
                runID: UUID, configuration: LocationFilterConfiguration,
                eventKind: RecordingEventKind? = nil) {
        self.eventKind = eventKind ?? (sample.source == .standard ? .standardBatch : .wakeupBatch)
        self.sample = RawLocationSample(latitude: sample.latitude, longitude: sample.longitude,
            timestamp: sample.timestamp, altitude: sample.altitude, speed: sample.speed,
            course: sample.course, horizontalAccuracy: sample.horizontalAccuracy,
            verticalAccuracy: sample.verticalAccuracy, source: sample.source,
            sampleID: sample.sampleID ?? UUID())
        self.receivedAt = receivedAt
        self.receivedUptime = receivedUptime
        self.runID = runID
        self.configuration = configuration
    }
}
