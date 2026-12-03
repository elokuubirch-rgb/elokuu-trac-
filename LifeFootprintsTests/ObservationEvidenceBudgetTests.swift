import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor final class ObservationEvidenceBudgetTests: XCTestCase {
    func testTwentyThousandAndCapacitySizedStoresHaveBoundedStartupAndPages() throws {
        for count in [20_000, 50_000] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-budget-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("evidence.store")
            let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
            let base = Calendar.current.startOfDay(for: Date())
            let fingerprint = try ObservationEvidenceStore.fingerprint(.init())
            var bytes = 0
            let insertStart = Date()
            for offset in stride(from: 0, to: count, by: 1_000) {
                let context = ModelContext(container); context.autosaveEnabled = false
                for index in offset..<min(offset + 1_000, count) {
                    let sample = RawLocationSample(latitude: 31, longitude: 121,
                        timestamp: base.addingTimeInterval(Double(index)), speed: 1.5,
                        horizontalAccuracy: 5, source: .standard)
                    let raw = try LocationObservation(sample: sample)
                    bytes += raw.payload.count
                    context.insert(raw)
                    context.insert(LocationProcessingDecision(observationID: sample.observationID.uuidString,
                                                               timestamp: sample.timestamp,
                                                               configurationFingerprint: fingerprint))
                }
                try context.save()
            }
            let ledgerContext = ModelContext(container)
            ledgerContext.insert(ObservationCapacityLedger(recordCount: count, payloadBytes: bytes))
            try ledgerContext.save()
            let inserted = Date().timeIntervalSince(insertStart)
            let start = Date()
            let store = ObservationEvidenceStore()
            store.configure(container: container)
            let startup = Date().timeIntervalSince(start)
            XCTAssertEqual(store.recordCount, count)
            XCTAssertEqual(store.payloadBytes, bytes)
            XCTAssertLessThan(bytes, ObservationEvidenceStore.maximumPayloadBytes)
            if count == 50_000 { XCTAssertEqual(store.failure, .capacity) }
            let queryStart = Date()
            let result = try ObservationEvidenceQuery.load(from: container, date: base, page: count / 100 - 1)
            let query = Date().timeIntervalSince(queryStart)
            XCTAssertEqual(result.items.count, 100)
            XCTAssertEqual(result.totalCount, count)
            XCTAssertFalse(result.hasNext)
            XCTAssertTrue(result.items.allSatisfy { $0.decision != nil })
            print("Evidence budget: count=\(count), payloadBytes=\(bytes), insertSeconds=\(inserted), configureSeconds=\(startup), lastPageSeconds=\(query)")
        }
    }
}
