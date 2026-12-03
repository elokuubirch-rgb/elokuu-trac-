import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class ObservationReprocessingTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    func testDayWithoutRawEvidenceCannotBeReprocessed() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let service = ObservationReprocessingService(container: container)
        do {
            _ = try await service.submit(date: day)
            XCTFail("Missing raw measurements must not be fabricated")
        } catch let failure as ObservationReprocessingService.Failure {
            XCTAssertEqual(failure, .noObservations)
        }
    }

    func testReprocessingPublishesNewDecisionWithoutChangingMeasurementOrGPSCount() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 180, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let original = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(original.items.first?.decision?.reason, "quality:poorAccuracy")
        var configuration = LocationFilterConfiguration()
        configuration.trackMaxAccuracy = 200
        let service = ObservationReprocessingService(container: container)
        _ = try await service.submit(date: day, configuration: configuration)
        let published = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(published.items.first?.decision?.dispositionRaw, "accepted")
        XCTAssertEqual(published.items.first?.decision?.algorithmVersion, "location-replay-v1/pipeline-v3")
        XCTAssertEqual(published.items.first?.sample, sample)
        XCTAssertEqual(published.gpsPointCount, original.gpsPointCount)
    }

    private func seed(_ samples: [RawLocationSample], in container: ModelContainer) throws {
        let name = "reprocess-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ObservationEvidenceStore(defaults: defaults)
        store.configure(container: container); store.setEnabled(true)
        var pipeline = CoreLocationPipeline()
        for sample in samples {
            XCTAssertTrue(store.capture(sample, configuration: .init()))
            store.record(pipeline.process(sample, now: sample.receivedAt ?? sample.timestamp,
                                          wantsDisplay: false, wantsTrack: true), for: sample)
        }
        store.recordFinalized(pipeline.flushTrack())
    }

    func testSameFactsAndConfigurationProduceIdempotentPublishedResults() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let service = ObservationReprocessingService(container: container)
        let first = try await service.submit(date: day)
        let published = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        let second = try await service.submit(date: day)
        let repeated = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(first.changedCount, 1)
        XCTAssertEqual(second.changedCount, 0)
        XCTAssertEqual(repeated.items.first?.decision, published.items.first?.decision)
    }

    func testCancelDuringReplayKeepsEveryPublishedDecisionUnchanged() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let samples = (0..<10).map { index in
            RawLocationSample(latitude: 31, longitude: 121 + Double(index) * 0.0001,
                timestamp: day.addingTimeInterval(Double(index) * 10), horizontalAccuracy: 5,
                source: .standard, receivedAt: day.addingTimeInterval(Double(index) * 10 + 1))
        }
        try seed(samples, in: container)
        let original = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        let service = ObservationReprocessingService(container: container)
        do {
            _ = try await service.submit(date: day, onStage: { stage in
                if stage == .replaying { service.cancel() }
            })
            XCTFail("Cancelled replay must not publish")
        } catch is CancellationError { }
        let unchanged = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(unchanged.items.map(\.decision), original.items.map(\.decision))
    }

    func testChangedInputRejectsPublicationInsteadOfOverwritingNewerEvidence() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 180, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let before = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        let service = ObservationReprocessingService(container: container)
        var changed = false
        var configuration = LocationFilterConfiguration(); configuration.trackMaxAccuracy = 200
        do {
            _ = try await service.submit(date: day, configuration: configuration, onStage: { stage in
                if stage == .publishing {
                    let newer = RawLocationSample(latitude: 31, longitude: 121.001,
                        timestamp: self.day.addingTimeInterval(10), horizontalAccuracy: 180,
                        source: .standard, receivedAt: self.day.addingTimeInterval(11))
                    do { try self.seed([newer], in: container); changed = true }
                    catch { XCTFail("Fixture change failed: \(error)") }
                }
            })
            XCTFail("A result computed from changed input must not publish")
        } catch let failure as ObservationReprocessingService.Failure {
            XCTAssertEqual(failure, .inputChanged)
        }
        XCTAssertTrue(changed)
        let after = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(after.items.first?.decision, before.items.first?.decision)
        XCTAssertEqual(after.totalCount, 2)
    }

    func testPublishedDecisionSurvivesRestartAndCompleteBackupRestore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("facts.store")
        let expected = try await publishFileStore(url)
        let reopened = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let afterRestart = try ObservationEvidenceQuery.load(from: reopened, date: day, page: 0)
        XCTAssertEqual(afterRestart.items.first?.decision, expected)
        let backup = try TraceBackupService.create(from: reopened, directory: directory)
        let restored = try TraceRestorePreparation.prepare(backup, in: directory)
        let afterRestore = try ObservationEvidenceQuery.load(from: restored.container, date: day, page: 0)
        XCTAssertEqual(afterRestore.items.first?.decision, expected)
        XCTAssertEqual(afterRestore.totalCount, 1)
    }

    private func publishFileStore(_ url: URL) async throws -> BackupProcessingDecision {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        _ = try await ObservationReprocessingService(container: container).submit(date: day)
        return try XCTUnwrap(ObservationEvidenceQuery.load(from: container, date: day, page: 0).items.first?.decision)
    }

    func testCancelledFileStoreKeepsOldDecisionsAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cancel-replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("facts.store")
        let expected = try await cancelFileStore(url)
        let reopened = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        XCTAssertEqual(try ObservationEvidenceQuery.load(from: reopened, date: day, page: 0).items.first?.decision, expected)
    }

    private func cancelFileStore(_ url: URL) async throws -> BackupProcessingDecision {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(url: url))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 180, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let expected = try XCTUnwrap(ObservationEvidenceQuery.load(from: container, date: day, page: 0).items.first?.decision)
        let service = ObservationReprocessingService(container: container)
        do {
            _ = try await service.submit(date: day, onStage: { stage in
                if stage == .publishing { service.cancel() }
            })
            XCTFail("Cancelled publication must not commit")
        } catch is CancellationError { }
        return expected
    }

    func testPreviousDayContextIsUsedButOnlySelectedDayIsPublished() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = calendar.startOfDay(for: day).addingTimeInterval(86_400)
        let before = RawLocationSample(latitude: 31, longitude: 121, timestamp: midnight.addingTimeInterval(-5),
            horizontalAccuracy: 5, source: .standard, receivedAt: midnight.addingTimeInterval(-4))
        let after = RawLocationSample(latitude: 31, longitude: 121, timestamp: midnight.addingTimeInterval(5),
            horizontalAccuracy: 5, source: .standard, receivedAt: midnight.addingTimeInterval(6))
        try seed([before, after], in: container)
        let originalPrevious = try ObservationEvidenceQuery.load(from: container, date: before.timestamp, page: 0, calendar: calendar)
        _ = try await ObservationReprocessingService(container: container).submit(date: midnight, calendar: calendar)
        let selected = try ObservationEvidenceQuery.load(from: container, date: midnight, page: 0, calendar: calendar)
        let previous = try ObservationEvidenceQuery.load(from: container, date: before.timestamp, page: 0, calendar: calendar)
        XCTAssertEqual(selected.items.first?.decision?.reason, "realtime:duplicate")
        XCTAssertEqual(previous.items.first?.decision, originalPrevious.items.first?.decision)
    }

    func testReceptionOrderAndReceptionClockArePreserved() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let first = RawLocationSample(latitude: 31, longitude: 121, timestamp: day.addingTimeInterval(10),
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(11))
        let lateOld = RawLocationSample(latitude: 31, longitude: 121.001, timestamp: day,
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(12))
        let stale = RawLocationSample(latitude: 31, longitude: 121.002, timestamp: day.addingTimeInterval(20),
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(2_000))
        try seed([first, lateOld, stale], in: container)
        _ = try await ObservationReprocessingService(container: container).submit(date: day)
        let page = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(page.items.first { $0.id == lateOld.observationID }?.decision?.reason, "quality:outOfOrder")
        XCTAssertEqual(page.items.first { $0.id == stale.observationID }?.decision?.reason, "quality:staleTimestamp")
        XCTAssertEqual(page.items.first { $0.id == first.observationID }?.decision?.dispositionRaw, "accepted")
    }

    func testMissingReceptionTimeDoesNotInventAClockOrPublishPartialResults() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 180, source: .standard)
        try seed([sample], in: container)
        let original = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        do {
            _ = try await ObservationReprocessingService(container: container).submit(date: day)
            XCTFail("Missing reception time cannot be guessed")
        } catch let failure as ObservationReprocessingService.Failure {
            XCTAssertEqual(failure, .missingReceptionTime)
        }
        XCTAssertEqual(try ObservationEvidenceQuery.load(from: container, date: day, page: 0).items.first?.decision,
                       original.items.first?.decision)
    }

    func testActiveDayCannotBePublished() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let instant = day
        let service = ObservationReprocessingService(container: container, now: { instant })
        do {
            _ = try await service.submit(date: day)
            XCTFail("Active day must not be rewritten while being captured")
        } catch let failure as ObservationReprocessingService.Failure {
            XCTAssertEqual(failure, .dayNotClosed)
        }
    }

    func testNewRequestSupersedesOlderReplay() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 180, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let service = ObservationReprocessingService(container: container)
        var olderConfiguration = LocationFilterConfiguration(); olderConfiguration.trackMaxAccuracy = 200
        var newer: Task<ObservationReprocessingService.Result, Error>?
        do {
            _ = try await service.submit(date: day, configuration: olderConfiguration, onStage: { stage in
                if stage == .replaying {
                    newer = Task { try await service.submit(date: self.day) }
                }
            })
            XCTFail("Superseded task must not overwrite a new request")
        } catch is CancellationError { }
        _ = try await XCTUnwrap(newer).value
        let published = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        XCTAssertEqual(published.items.first?.decision?.reason, "quality:poorAccuracy")
    }

    func testCallerCancellationKeepsOldResults() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: day,
            horizontalAccuracy: 5, source: .standard, receivedAt: day.addingTimeInterval(1))
        try seed([sample], in: container)
        let original = try ObservationEvidenceQuery.load(from: container, date: day, page: 0)
        let service = ObservationReprocessingService(container: container)
        var request: Task<ObservationReprocessingService.Result, Error>?
        request = Task {
            try await service.submit(date: self.day, onStage: { stage in
                if stage == .replaying { request?.cancel() }
            })
        }
        do {
            _ = try await XCTUnwrap(request).value
            XCTFail("Caller cancellation must cancel detached work too")
        } catch is CancellationError { }
        XCTAssertEqual(try ObservationEvidenceQuery.load(from: container, date: day, page: 0).items.first?.decision,
                       original.items.first?.decision)
    }

    func testTwentyThousandObservationsReplayWithoutBlockingPreparationUI() async throws {
        let container = try TraceModelContainer.make(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container); context.autosaveEnabled = false
        let start = Calendar.current.startOfDay(for: day).addingTimeInterval(60)
        let fingerprint = try ObservationEvidenceStore.fingerprint(.init())
        for index in 0..<20_000 {
            let timestamp = start.addingTimeInterval(Double(index))
            let sample = RawLocationSample(latitude: 31, longitude: 121, timestamp: timestamp,
                horizontalAccuracy: 5, source: .standard, receivedAt: timestamp.addingTimeInterval(0.1))
            context.insert(try LocationObservation(sample: sample))
            context.insert(LocationProcessingDecision(observationID: sample.observationID.uuidString,
                                                       timestamp: timestamp, configurationFingerprint: fingerprint))
        }
        try context.save()
        var responsive = false
        let began = Date()
        let result = try await ObservationReprocessingService(container: container).submit(date: day, onStage: { stage in
            if stage == .preparing { Task { @MainActor in responsive = true } }
            if stage == .replaying { XCTAssertTrue(responsive, "Snapshot preparation must yield the main actor") }
        })
        XCTAssertEqual(result.observationCount, 20_000)
        XCTAssertEqual(result.changedCount, 20_000)
        let page = try ObservationEvidenceQuery.load(from: container, date: day, page: 199)
        XCTAssertEqual(page.items.count, 100)
        XCTAssertTrue(page.items.allSatisfy { $0.decision?.algorithmVersion == "location-replay-v1/pipeline-v3" })
        print("Evidence replay budget: 20000 observations, elapsed=\(Date().timeIntervalSince(began))s")
    }
}
