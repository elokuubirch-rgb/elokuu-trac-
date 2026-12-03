import Foundation
import SwiftData

@Model
final class LocationObservation {
    @Attribute(.unique) var observationID: String
    var timestamp: Date
    var payload: Data

    init(sample: RawLocationSample) throws {
        observationID = sample.observationID.uuidString
        timestamp = sample.timestamp
        payload = try JSONEncoder().encode(sample)
    }

    var sample: RawLocationSample? { try? JSONDecoder().decode(RawLocationSample.self, from: payload) }
}

enum ObservationDisposition: String, Codable, CaseIterable {
    case pending, accepted, excluded
}

@Model
final class LocationProcessingDecision {
    @Attribute(.unique) var observationID: String
    var timestamp: Date
    var dispositionRaw: String
    var reason: String
    var segmentBreakReasonRaw: String?
    var algorithmVersion: String
    var configurationFingerprint: String
    var processedAt: Date
    var confidence: Double?

    init(observationID: String, timestamp: Date, configurationFingerprint: String) {
        self.observationID = observationID
        self.timestamp = timestamp
        dispositionRaw = ObservationDisposition.pending.rawValue
        reason = "awaitingProcessing"
        algorithmVersion = "location-pipeline-v3"
        self.configurationFingerprint = configurationFingerprint
        processedAt = Date()
    }
}

@Model
final class ObservationCapacityLedger {
    @Attribute(.unique) var ledgerID: String
    var recordCount: Int
    var payloadBytes: Int
    init(recordCount: Int = 0, payloadBytes: Int = 0) {
        ledgerID = "v1"; self.recordCount = recordCount; self.payloadBytes = payloadBytes
    }
}
