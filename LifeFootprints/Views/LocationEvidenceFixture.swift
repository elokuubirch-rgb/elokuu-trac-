#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftData

/// Only synthetic, in-memory simulator evidence. Never compiled into a device build.
enum LocationEvidenceFixture {
    @MainActor static func seed(container: ModelContainer) throws {
        let context = ModelContext(container)
        guard try context.fetchCount(FetchDescriptor<LocationObservation>()) == 0 else { return }
        let fixtureDate = ProcessInfo.processInfo.environment["FP_EVIDENCE_REPROCESS_FIXTURE"] == "1"
            ? Calendar.current.date(byAdding: .day, value: -1, to: Date())! : Date()
        let base = Calendar.current.startOfDay(for: fixtureDate).addingTimeInterval(9 * 3_600)
        let fingerprint = try ObservationEvidenceStore.fingerprint(.init())
        var bytes = 0
        for index in 0..<2 {
            let sample = RawLocationSample(latitude: 31, longitude: 121,
                timestamp: base.addingTimeInterval(Double(index) * 10),
                horizontalAccuracy: index == 0 ? 5 : 180, source: .standard,
                receivedAt: base.addingTimeInterval(Double(index) * 10 + 1))
            let raw = try LocationObservation(sample: sample)
            bytes += raw.payload.count
            context.insert(raw)
            let decision = LocationProcessingDecision(observationID: sample.observationID.uuidString,
                                                       timestamp: sample.timestamp,
                                                       configurationFingerprint: fingerprint)
            decision.dispositionRaw = index == 0 ? "accepted" : "excluded"
            decision.reason = index == 0 ? "finalized" : "quality:poorAccuracy"
            context.insert(decision)
            if index == 0 {
                context.insert(FootprintPoint(draft: FootprintDraft(latitude: sample.latitude,
                    longitude: sample.longitude, timestamp: sample.timestamp, source: "gps",
                    horizontalAccuracy: 5, captureID: sample.observationID.uuidString)))
            }
            if index == 1, ProcessInfo.processInfo.environment["FP_EVIDENCE_INVALID"] == "1" {
                raw.payload = Data("invalid fixture payload".utf8)
            }
        }
        context.insert(ObservationCapacityLedger(recordCount: 2, payloadBytes: bytes))
        try context.save()
    }
}
#endif
