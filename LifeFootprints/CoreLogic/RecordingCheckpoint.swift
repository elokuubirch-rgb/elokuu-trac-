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

public struct RecordingCheckpoint: Codable, Sendable {
    public var version = 1
    public var algorithmVersion = 2
    public var epoch: UUID
    public var lastSequence: Int64 = 0
    public var runID: UUID?
    public var lastLiveTimestamp: Date?
    public var lastReceivedAt: Date?
    public var lastReceivedUptime: TimeInterval?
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
            receivedAt: sample.receivedAt ?? receivedAt,
            sampleID: sample.sampleID ?? sample.observationID)
        self.receivedAt = receivedAt
        self.receivedUptime = receivedUptime
        self.runID = runID
        self.configuration = configuration
    }

    private enum CodingKeys: String, CodingKey {
        case eventKind, sample, receivedAt, receivedUptime, runID, configuration, defaultConfiguration
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventKind = try container.decodeIfPresent(RecordingEventKind.self, forKey: .eventKind)
        sample = try container.decode(RawLocationSample.self, forKey: .sample)
        receivedAt = try container.decode(Date.self, forKey: .receivedAt)
        receivedUptime = try container.decode(TimeInterval.self, forKey: .receivedUptime)
        runID = try container.decode(UUID.self, forKey: .runID)
        if let full = try container.decodeIfPresent(LocationFilterConfiguration.self, forKey: .configuration) {
            configuration = full
        } else if try container.decodeIfPresent(Bool.self, forKey: .defaultConfiguration) == true {
            configuration = LocationFilterConfiguration()
        } else {
            throw DecodingError.keyNotFound(CodingKeys.configuration, .init(
                codingPath: container.codingPath, debugDescription: "missing configuration"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(eventKind, forKey: .eventKind)
        try container.encode(sample, forKey: .sample)
        try container.encode(receivedAt, forKey: .receivedAt)
        try container.encode(receivedUptime, forKey: .receivedUptime)
        try container.encode(runID, forKey: .runID)
        if configuration == LocationFilterConfiguration() {
            try container.encode(true, forKey: .defaultConfiguration)
        } else {
            try container.encode(configuration, forKey: .configuration)
        }
    }
}
