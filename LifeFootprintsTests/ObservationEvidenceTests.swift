import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class ObservationEvidenceTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(seconds: Double = 0, accuracy: Double = 5,
                        id: UUID = UUID()) -> RawLocationSample {
        RawLocationSample(latitude: 31, longitude: 121, timestamp: base.addingTimeInterval(seconds),
                          speed: 1.5, horizontalAccuracy: accuracy, source: .standard,
                          receivedAt: base.addingTimeInterval(seconds + 1), observationID: id)
    }
    private func container() throws -> ModelContainer {
        try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func defaults() throws -> UserDefaults {
        let name = "evidence-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }
    private func store(_ container: ModelContainer, maximumRecords: Int = 50_000,
                       maximumBytes: Int = 32 * 1_024 * 1_024) throws -> ObservationEvidenceStore {
        let store = ObservationEvidenceStore(defaults: try defaults(), maximumRecords: maximumRecords,
                                              maximumPayloadBytes: maximumBytes)
        store.configure(container: container)
        store.setEnabled(true)
        return store
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testEvidenceIsOffUntilExplicitlyEnabled() throws {
        let container = try container()
        let store = ObservationEvidenceStore(defaults: try defaults())
        store.configure(container: container)
        XCTAssertFalse(store.capture(sample(), configuration: .init()))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<LocationObservation>()), 0)
    }

    func testCommittedRawAndDecisionSurviveFileStoreReopen() throws {
        let url = try directory().appendingPathComponent("reopen.store")
        let raw = sample(accuracy: 180)
        try commitEvidence(raw, to: url)
        let reopened = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let restarted = try store(reopened)
        XCTAssertEqual(restarted.recordCount, 1)
        XCTAssertNil(restarted.failure)
        let context = ModelContext(reopened)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationObservation>()).first?.sample, raw)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationProcessingDecision>()).first?.reason,
                       "quality:poorAccuracy")
    }

    private func commitEvidence(_ raw: RawLocationSample, to url: URL) throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let store = try store(container)
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        var pipeline = CoreLocationPipeline()
        store.record(pipeline.process(raw, now: raw.timestamp, wantsDisplay: false, wantsTrack: true),
                     for: raw)
    }

    func testFilteredSampleAndReasonSurviveWithoutChangingMeasurement() throws {
        let container = try container()
        let store = try store(container)
        let raw = sample(accuracy: 180)
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        var pipeline = CoreLocationPipeline()
        let output = pipeline.process(raw, now: base, wantsDisplay: false, wantsTrack: true)
        store.record(output, for: raw)
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationObservation>()).first?.sample, raw)
        let decision = try XCTUnwrap(context.fetch(FetchDescriptor<LocationProcessingDecision>()).first)
        XCTAssertEqual(decision.observationID, raw.observationID.uuidString)
        XCTAssertEqual(decision.dispositionRaw, "excluded")
        XCTAssertEqual(decision.reason, "quality:poorAccuracy")
        XCTAssertTrue(output.finalizedTrackPoints.isEmpty)
    }

    func testFinalizedPointSharesIdentityAndPendingIsNotPrematurelyAccepted() throws {
        let container = try container()
        let store = try store(container)
        let raw = sample()
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        var pipeline = CoreLocationPipeline()
        store.record(pipeline.process(raw, now: base, wantsDisplay: false, wantsTrack: true), for: raw)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<LocationProcessingDecision>()).first?.dispositionRaw,
                       "pending")
        let points = pipeline.flushTrack()
        store.recordFinalized(points)
        XCTAssertEqual(points.first?.candidateID, raw.observationID)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<LocationProcessingDecision>()).first?.dispositionRaw,
                       "accepted")
        let restarted = try self.store(container)
        XCTAssertEqual(restarted.recordCount, 1)
        XCTAssertNil(restarted.failure)
    }

    func testReplayIsIdempotentButSameCoordinateAtAnotherTimeIsDistinct() throws {
        let container = try container()
        let store = try store(container)
        let raw = sample()
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        XCTAssertTrue(store.capture(sample(seconds: 10), configuration: .init()))
        XCTAssertEqual(store.recordCount, 2)
        XCTAssertFalse(store.capture(sample(seconds: 30, id: raw.observationID), configuration: .init()))
        XCTAssertEqual(store.failure, .identityConflict)
        XCTAssertEqual(store.recordCount, 2)
    }

    func testCapacityStopsNewEvidenceWithoutDeletingPreviousFacts() throws {
        let container = try container()
        let store = try store(container, maximumRecords: 1)
        let first = sample()
        XCTAssertTrue(store.capture(first, configuration: .init()))
        XCTAssertFalse(store.capture(sample(seconds: 10), configuration: .init()))
        XCTAssertEqual(store.failure, .capacity)
        XCTAssertEqual(store.failedCaptureCount, 1)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<LocationObservation>()), 1)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<LocationObservation>()).first?.sample, first)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<LocationProcessingDecision>()), 1)
    }

    func testPayloadCapacityAndInvalidNumbersDoNotLeavePartialRecords() throws {
        let container = try container()
        let store = try store(container, maximumBytes: 1)
        XCTAssertFalse(store.capture(sample(), configuration: .init()))
        XCTAssertEqual(store.failure, .capacity)
        let invalid = RawLocationSample(latitude: .nan, longitude: 121, timestamp: base,
                                        horizontalAccuracy: 5, source: .standard)
        XCTAssertFalse(store.capture(invalid, configuration: .init()))
        XCTAssertEqual(store.failure, .invalidSample)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<LocationObservation>()), 0)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<LocationProcessingDecision>()), 0)
    }

    func testConfigurationFingerprintIsOrderIndependentAndChangesWithThreshold() throws {
        var first = LocationFilterConfiguration()
        let original = try ObservationEvidenceStore.fingerprint(first)
        first.segmentGapProfiles = Dictionary(uniqueKeysWithValues: first.segmentGapProfiles.reversed())
        XCTAssertEqual(try ObservationEvidenceStore.fingerprint(first), original)
        first.trackMaxAccuracy = 50
        XCTAssertNotEqual(try ObservationEvidenceStore.fingerprint(first), original)
    }

    func testReplayedTerminalDecisionIsNotOverwrittenByOutOfOrderRejection() throws {
        let container = try container()
        let store = try store(container)
        let raw = sample()
        var pipeline = CoreLocationPipeline()
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        store.record(pipeline.process(raw, now: base, wantsDisplay: false, wantsTrack: true), for: raw)
        store.recordFinalized(pipeline.flushTrack())
        XCTAssertTrue(store.capture(raw, configuration: .init()))
        store.record(pipeline.process(raw, now: base, wantsDisplay: false, wantsTrack: true), for: raw)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<LocationProcessingDecision>()).first?.reason,
                       "finalized")
    }

    func testDateQueryUsesCalendarBoundariesAndClampsPagination() throws {
        let container = try container()
        let context = ModelContext(container)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let next = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
        XCTAssertEqual(next.timeIntervalSince(day), 23 * 3_600)
        for timestamp in [day.addingTimeInterval(-1), day, next.addingTimeInterval(-1), next] {
            let raw = RawLocationSample(latitude: 31, longitude: 121, timestamp: timestamp,
                                        horizontalAccuracy: 5, source: .standard)
            context.insert(try LocationObservation(sample: raw))
        }
        try context.save()
        let page = try ObservationEvidenceQuery.load(from: container, date: day, page: 99,
                                                      pageSize: 1, calendar: calendar)
        XCTAssertEqual(page.totalCount, 2)
        XCTAssertEqual(page.page, 1)
        XCTAssertEqual(page.items.first?.sample.timestamp, next.addingTimeInterval(-1))
        XCTAssertFalse(page.hasNext)
        XCTAssertEqual(page.gpsPointCount, 0)
    }

    func testObservationDecisionAndCapacityRoundTripThroughCompleteBackup() throws {
        let container = try container()
        let store = try store(container)
        var pipeline = CoreLocationPipeline()
        let first = sample()
        let rejected = sample(seconds: 10, accuracy: 180)
        for raw in [first, rejected] {
            XCTAssertTrue(store.capture(raw, configuration: .init()))
            store.record(pipeline.process(raw, now: raw.timestamp, wantsDisplay: false, wantsTrack: true), for: raw)
        }
        store.recordFinalized(pipeline.flushTrack())
        let edit = DayRecordValue(id: UUID().uuidString, start: base, end: rejected.timestamp,
                                  createdAt: rejected.timestamp, content: .edit(TrackUserEdit(
                                    action: .hide, targetIDs: ["observation:\(first.observationID.uuidString)"])))
        let source = ModelContext(container)
        source.insert(try DayUserRecord(edit))
        try source.save()
        let directory = try directory()
        let url = try TraceBackupService.create(from: container, defaults: try defaults(), directory: directory)
        let manifest = try TraceBackupValidation.validate(url)
        XCTAssertEqual(manifest.schemaVersion, 4)
        func count(_ section: TraceBackupService.SectionID) -> Int? {
            manifest.sections.first { $0.name == section.name }?.recordCount
        }
        XCTAssertEqual(count(.observations), 2)
        XCTAssertEqual(count(.processingDecisions), 2)
        XCTAssertEqual(count(.dayRecords), 1)
        let prepared = try TraceRestorePreparation.prepare(url, in: directory)
        let context = ModelContext(prepared.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<DayUserRecord>()).map { try $0.value() }, [edit])
        let restored = try context.fetch(FetchDescriptor<LocationObservation>(sortBy: [SortDescriptor(\.timestamp)]))
        XCTAssertEqual(restored.compactMap(\.sample), [first, rejected])
        let decisions = try context.fetch(FetchDescriptor<LocationProcessingDecision>(sortBy: [SortDescriptor(\.timestamp)]))
        XCTAssertEqual(decisions.map(\.dispositionRaw), ["accepted", "excluded"])
        let restarted = try self.store(prepared.container)
        XCTAssertEqual(restarted.recordCount, 2)
        XCTAssertEqual(restarted.payloadBytes, restored.reduce(0) { $0 + $1.payload.count })
        XCTAssertNil(restarted.failure)
    }

    func testEvidenceBackupWithoutDayRecordsStillRestoresSchemaThree() throws {
        let schema = Schema(versionedSchema: TraceSchemaV2.self)
        let legacy = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(isStoredInMemoryOnly: true)
        ])
        let raw = sample()
        let legacyStore = try store(legacy)
        XCTAssertTrue(legacyStore.capture(raw, configuration: .init()))
        let directory = try directory()
        let url = try TraceBackupService.create(from: legacy, defaults: try defaults(), directory: directory)
        let manifest = try TraceBackupValidation.validate(url)
        XCTAssertEqual(manifest.schemaVersion, 3)
        XCTAssertEqual(manifest.sections.map(\.name), TraceBackupService.SectionID.forSchema(3).map(\.name))
        let prepared = try TraceRestorePreparation.prepare(url, in: directory)
        let context = ModelContext(prepared.container)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationObservation>()).compactMap(\.sample), [raw])
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationProcessingDecision>()).map(\.observationID),
                       [raw.observationID.uuidString])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DayUserRecord>()), 0)
    }

    func testOrphanDecisionNeverPublishesBackup() throws {
        let container = try container()
        let context = ModelContext(container)
        context.insert(LocationProcessingDecision(observationID: UUID().uuidString, timestamp: base,
                                                   configurationFingerprint: String(repeating: "0", count: 64)))
        try context.save()
        let directory = try directory()
        XCTAssertThrowsError(try TraceBackupService.create(from: container, directory: directory))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
