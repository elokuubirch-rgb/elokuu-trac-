import XCTest
import SwiftData
import SQLite3
@testable import LifeFootprints

private func journalURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("journal-test-\(UUID())", isDirectory: true)
        .appendingPathComponent("recording.sqlite")
}

private func envelope(_ index: Int, runID: UUID, at base: Date,
                      uptime: Double = 100) -> RecordingEnvelope {
    let date = base.addingTimeInterval(Double(index) * 10)
    return RecordingEnvelope(sample: RawLocationSample(latitude: 31, longitude: 121 + Double(index) * 0.0001,
        timestamp: date, speed: 1, horizontalAccuracy: 5, source: .standard, sampleID: UUID()),
        receivedAt: date, receivedUptime: uptime + Double(index) * 10,
        runID: runID, configuration: .init())
}

final class LocationJournalTests: XCTestCase {
    private func boundaryPoint(_ offset: Double = 0) -> FinalizedTrackPoint {
        FinalizedTrackPoint(candidateID: UUID(), coordinate: .init(latitude: 31, longitude: 121),
            timestamp: Date(timeIntervalSince1970: 1_700_000_000 + offset), horizontalAccuracy: 5,
            altitude: 0, derivedSpeed: 2, course: 0, source: .standard,
            motionState: .moving, finalConfidence: 0.9)
    }

    private func encodedBoundary(_ draft: FootprintDraft) throws -> String? {
        let object = try JSONSerialization.jsonObject(with: RecordingCodec.encode(draft)) as! [String: Any]
        return object["recordingSegmentBreakReasonRaw"] as? String
    }

    func testEveryRecorderBoundaryReasonIsRetainedOnlyOnFirstPoint() throws {
        for reason in TrackSegmentBreakReason.allCases {
            var recorder = AutomaticTrajectoryRecorder()
            let first = recorder.draft(for: boundaryPoint())
            recorder.beginNewSegment(reason)
            let boundary = recorder.draft(for: boundaryPoint(10))
            let next = recorder.draft(for: boundaryPoint(20))
            XCTAssertNil(try encodedBoundary(first))
            XCTAssertEqual(try encodedBoundary(boundary), reason.rawValue)
            XCTAssertNil(try encodedBoundary(next), "The boundary must not be repeated on every point")
            XCTAssertEqual(boundary.segmentID, next.segmentID)
        }
    }

    func testPendingRestartReasonSurvivesCheckpointAndAcknowledgedOutboxReopen() throws {
        let url = journalURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = try LocationJournal(url: url)
        let cursor = try journal.mapCursor()
        var state = RecordingCheckpoint(epoch: try journal.state().epoch)
        _ = state.draft(for: boundaryPoint())
        state.recorder.markLocationRestart()
        state = try RecordingCodec.decode(RecordingCheckpoint.self, from: RecordingCodec.encode(state))
        let draft = state.draft(for: boundaryPoint(10))
        try journal.checkpoint(state, drafts: [draft], decisions: [:])
        let pending = try XCTUnwrap(LocationJournal(url: url).pendingDrafts().first)
        XCTAssertEqual(try encodedBoundary(pending), "locationRestart")
        try journal.acknowledge([try XCTUnwrap(draft.recordingReceiptKey)])
        let saved = try XCTUnwrap(LocationJournal(url: url).mapDrafts(after: cursor).first)
        XCTAssertEqual(try encodedBoundary(saved), "locationRestart")
        XCTAssertEqual(saved, draft)
    }

    func testLegacyDraftWithoutBoundaryReasonStillDecodes() throws {
        let draft = FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(), source: "gps")
        var object = try JSONSerialization.jsonObject(with: RecordingCodec.encode(draft)) as! [String: Any]
        object.removeValue(forKey: "recordingSegmentBreakReasonRaw")
        let decoded = try RecordingCodec.decode(FootprintDraft.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded, draft)
        XCTAssertNil(try encodedBoundary(decoded))
    }

    func testCommittedRawBatchSurvivesReopenAndExactMeasurementDeduplication() throws {
        let url = journalURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try LocationJournal(url: url)
        let epoch = try first.state().epoch
        let raw = envelope(0, runID: UUID(), at: Date())
        try first.append([raw], epoch: epoch)
        let duplicate = RecordingEnvelope(sample: RawLocationSample(latitude: raw.sample.latitude,
            longitude: raw.sample.longitude, timestamp: raw.sample.timestamp, speed: 1, horizontalAccuracy: 5, source: .standard),
            receivedAt: Date(), receivedUptime: 999, runID: UUID(), configuration: .init())
        try first.append([duplicate], epoch: epoch)
        let reopened = try LocationJournal(url: url)
        let records = try reopened.pendingRaw(after: 0, epoch: epoch)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.envelope.sample.sampleID, raw.sample.sampleID)
        XCTAssertEqual(records.first?.envelope.receivedAt, raw.receivedAt)
    }

    func testReopenRecognizesLegacyKeysWithoutDroppingOriginalReceipts() throws {
        let url = journalURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let date = Date()
        let first = envelope(0, runID: UUID(), at: date)
        let second = envelope(1, runID: UUID(), at: date)
        let original = try LocationJournal(url: url)
        let epoch = try original.state().epoch
        XCTAssertEqual(try original.append([first, second], epoch: epoch), 2)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, """
            UPDATE raw_sample SET measurement_key=hex(randomblob(32));
            INSERT INTO raw_sample(epoch,measurement_key,sample_id,received_at,payload)
            SELECT epoch,hex(randomblob(32)),hex(randomblob(16)),received_at,payload
            FROM raw_sample WHERE sequence=1;
            DROP INDEX IF EXISTS raw_legacy_time;
            """, nil, nil, nil), SQLITE_OK)
        let reader = try LocationJournal(url: url, readOnly: true)
        let before = try reader.pendingRaw(after: 0, epoch: epoch)
        XCTAssertEqual(before.count, 3)
        let reopened = try LocationJournal(url: url)
        let retry = envelope(0, runID: UUID(), at: date, uptime: 500)
        XCTAssertEqual(try reopened.append([retry], epoch: epoch), 0)
        let after = try reopened.pendingRaw(after: 0, epoch: epoch)
        XCTAssertEqual(after.map(\.sequence), before.map(\.sequence))
        XCTAssertEqual(after.map(\.envelope.sample), before.map(\.envelope.sample))
        let newEpoch = try reopened.beginReset()
        try reopened.finishReset()
        XCTAssertEqual(try reopened.append([retry], epoch: newEpoch), 1)
    }

    func testMeasurementDeduplicationKeepsDifferentAccuracyAtSameTimeAndPosition() throws {
        let journal = try LocationJournal(url: journalURL())
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let base = Date()
        let first = envelope(0, runID: UUID(), at: base)
        let retry = envelope(0, runID: UUID(), at: base, uptime: 500)
        let refined = RecordingEnvelope(sample: RawLocationSample(latitude: 31, longitude: 121,
            timestamp: base, speed: 1, horizontalAccuracy: 2, source: .standard),
            receivedAt: base, receivedUptime: 501, runID: UUID(), configuration: .init())
        let epoch = try journal.state().epoch
        XCTAssertEqual(try journal.append([first, retry, refined], epoch: epoch), 2)
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: epoch).map(\.envelope.sample),
                       [first.sample, refined.sample])
    }

    func testNonFiniteMeasurementIsJournaledForExplicitQualityRejection() throws {
        let journal = try LocationJournal(url: journalURL())
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let sample = RawLocationSample(latitude: .nan, longitude: .infinity, timestamp: Date(),
            altitude: -.infinity, speed: .nan, horizontalAccuracy: .nan, source: .standard)
        let value = RecordingEnvelope(sample: sample, receivedAt: Date(), receivedUptime: 1,
                                      runID: UUID(), configuration: .init())
        let epoch = try journal.state().epoch
        try journal.append([value], epoch: epoch)
        let restored = try XCTUnwrap(journal.pendingRaw(after: 0, epoch: epoch).first?.envelope.sample)
        XCTAssertTrue(restored.latitude.isNaN)
        XCTAssertEqual(restored.longitude, .infinity)
        XCTAssertTrue(restored.horizontalAccuracy.isNaN)
    }

    func testCheckpointTailRoundTripMatchesUninterruptedCoordinatesAndIdentifiers() throws {
        let epoch = UUID(), run = UUID(), base = Date()
        var continuous = RecordingCheckpoint(epoch: epoch)
        var restored = RecordingCheckpoint(epoch: epoch)
        var expected: [FootprintDraft] = [], actual: [FootprintDraft] = []
        for i in 0..<9 {
            let value = envelope(i, runID: run, at: base)
            for point in continuous.pipeline.process(value.sample, now: value.receivedAt,
                wantsDisplay: false, wantsTrack: true, receivedAtUptime: value.receivedUptime).finalizedTrackPoints {
                expected.append(continuous.draft(for: point))
            }
            for point in restored.pipeline.process(value.sample, now: value.receivedAt,
                wantsDisplay: false, wantsTrack: true, receivedAtUptime: value.receivedUptime).finalizedTrackPoints {
                actual.append(restored.draft(for: point))
            }
            restored = try RecordingCodec.decode(RecordingCheckpoint.self,
                                                  from: RecordingCodec.encode(restored))
        }
        for point in continuous.pipeline.flushTrack() { expected.append(continuous.draft(for: point)) }
        for point in restored.pipeline.flushTrack() { actual.append(restored.draft(for: point)) }
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(actual, expected)
    }

    func testLegacyV1CheckpointAndEnvelopeDecodeWithoutNewOptionalFields() throws {
        var checkpoint = RecordingCheckpoint(epoch: UUID()); checkpoint.algorithmVersion = 1
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: RecordingCodec.encode(checkpoint)) as? [String: Any])
        json.removeValue(forKey: "lastLiveTimestamp"); json.removeValue(forKey: "lastReceivedAt")
        json.removeValue(forKey: "lastReceivedUptime")
        var config = try XCTUnwrap(json["configuration"] as? [String: Any]); config.removeValue(forKey: "algorithmVersion")
        json["configuration"] = config
        var pipeline = try XCTUnwrap(json["pipeline"] as? [String: Any])
        if var filter = pipeline["trackFilter"] as? [String: Any] {
            filter.removeValue(forKey: "departureCandidates"); filter.removeValue(forKey: "lastObservation")
            pipeline["trackFilter"] = filter
        }
        json["pipeline"] = pipeline
        let decoded = try RecordingCodec.decode(RecordingCheckpoint.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.algorithmVersion, 1); XCTAssertNil(decoded.configuration.algorithmVersion)
        let value = envelope(0, runID: UUID(), at: Date())
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: RecordingCodec.encode(value)) as? [String: Any])
        payload.removeValue(forKey: "eventKind"); payload["configuration"] = config
        let restored = try RecordingCodec.decode(RecordingEnvelope.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertNil(restored.eventKind); XCTAssertNil(restored.configuration.algorithmVersion)
    }

    func testPruningRetainsUnacknowledgedRawAndOutbox() throws {
        let journal = try LocationJournal(url: journalURL())
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let epoch = try journal.state().epoch
        let old = Date().addingTimeInterval(-30 * 86_400)
        let raw = envelope(0, runID: UUID(), at: old)
        try journal.append([raw], epoch: epoch)
        var draft = FootprintDraft(latitude: 31, longitude: 121, timestamp: old, source: "gps")
        draft.recordingReceiptKey = "\(epoch)/\(raw.sample.sampleID!)/v1"
        var state = RecordingCheckpoint(epoch: epoch)
        state.lastSequence = try XCTUnwrap(journal.pendingRaw(after: 0, epoch: epoch).first?.sequence)
        try journal.checkpoint(state, drafts: [draft], decisions: [raw.sample.sampleID!: "accepted"], now: old)
        try journal.prune(before: Date())
        XCTAssertEqual(try journal.pendingRaw(after: 0, epoch: epoch).count, 1)
        XCTAssertEqual(try journal.pendingDrafts().count, 1)
        try journal.acknowledge([draft.recordingReceiptKey!])
        try journal.prune(before: Date())
        XCTAssertTrue(try journal.pendingRaw(after: 0, epoch: epoch).isEmpty)
        XCTAssertTrue(try journal.pendingDrafts().isEmpty)
    }

    func testResetMarkerSurvivesReopenAndRejectsOldEpochAndCheckpoint() throws {
        let journal = try LocationJournal(url: journalURL())
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let old = try journal.state().epoch
        try journal.append([envelope(0, runID: UUID(), at: Date())], epoch: old)
        let cutoff = Date()
        let new = try journal.beginReset(at: cutoff)
        let reopened = try LocationJournal(url: journal.url)
        XCTAssertTrue(try reopened.state().resetPending)
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(try XCTUnwrap(reopened.state().resetCutoff).timeIntervalSince1970,
                       cutoff.timeIntervalSince1970, accuracy: 0.000001)
        XCTAssertEqual(try reopened.beginReset(), new)
        XCTAssertThrowsError(try reopened.append([envelope(1, runID: UUID(), at: Date())], epoch: new))
        try reopened.finishReset()
        XCTAssertThrowsError(try reopened.append([], epoch: old))
        XCTAssertThrowsError(try reopened.checkpoint(RecordingCheckpoint(epoch: old), drafts: [], decisions: [:]))
        XCTAssertTrue(try reopened.pendingRaw(after: 0, epoch: new).isEmpty)
    }

    func testFullDatabaseRejectsWholeBatchAndRetainsPreviousCommit() throws {
        let journal = try LocationJournal(url: journalURL(), maximumBytes: 64 * 1_024)
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        let epoch = try journal.state().epoch, run = UUID(), base = Date()
        try journal.append([envelope(0, runID: run, at: base)], epoch: epoch)
        XCTAssertThrowsError(try journal.append((1...1_000).map { envelope($0, runID: run, at: base) }, epoch: epoch))
        let reopened = try LocationJournal(url: journal.url, maximumBytes: 64 * 1_024)
        XCTAssertEqual(try reopened.pendingRaw(after: 0, epoch: epoch, limit: 2_000).count, 1)
    }

    func testJournalAndSidecarsUseProtectionAvailableAfterFirstUnlock() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Simulator does not expose iOS file-protection attributes; verify on a physical device")
        #else
        let journal = try LocationJournal(url: journalURL())
        defer { try? FileManager.default.removeItem(at: journal.url.deletingLastPathComponent()) }
        try journal.append([envelope(0, runID: UUID(), at: Date())], epoch: journal.state().epoch)
        for suffix in ["", "-wal", "-shm"] {
            let attrs = try FileManager.default.attributesOfItem(atPath: journal.url.path + suffix)
            XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        }
        #endif
    }
}

@MainActor
final class RecordingRecoveryCoordinatorTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: FootprintPoint.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for durable materialization")
                throw NSError(domain: "RecordingRecoveryTests", code: 1)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func points(_ container: ModelContainer) throws -> [FootprintPoint] {
        try ModelContext(container).fetch(FetchDescriptor<FootprintPoint>(sortBy: [SortDescriptor(\.timestamp)]))
    }

    func testRawOnlyCrashReplaysAtOriginalReceiptTimeAndSettlesHistoricalTail() async throws {
        let store = try container(), url = journalURL(), previousRun = UUID()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let rawStore = try LocationJournal(url: url), epoch = try rawStore.state().epoch
        let base = Date().addingTimeInterval(-3 * 86_400)
        let values = (0..<3).map { envelope($0, runID: previousRun, at: base) }
        try rawStore.append(values, epoch: epoch)
        let writer = TrackPointBatchWriter()
        writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        try await engine.recover()
        try await waitUntil { try self.points(store).count == 3 && rawStore.pendingDrafts().isEmpty }
        let saved = try points(store)
        XCTAssertEqual(saved.map(\.timestamp), values.map { $0.sample.timestamp })
        XCTAssertEqual(saved.map(\.longitude), values.map { $0.sample.longitude })
        XCTAssertEqual(saved.map(\.systemSpeed), [1, 1, 1])
        XCTAssertTrue(saved.allSatisfy { $0.recordingQualityRaw != nil && $0.recordingConfidence != nil && $0.locationSourceRaw == "standard" })
        XCTAssertEqual(Set(saved.compactMap(\.sessionID)).count, 1)
        XCTAssertTrue(saved.first?.sessionID?.hasSuffix(values[0].sample.sampleID!.uuidString.lowercased()) == true)
        await writer.discardPendingAndWait()
    }

    func testWindowCheckpointCrashRetainsTailAndStartsNewSegmentOnNextProcess() async throws {
        let store = try container(), url = journalURL(), oldRun = UUID(), now = Date()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = try LocationJournal(url: url), epoch = try journal.state().epoch
        let value = envelope(0, runID: oldRun, at: now)
        try journal.append([value], epoch: epoch)
        var cp = RecordingCheckpoint(epoch: epoch)
        cp.runID = oldRun
        cp.lastSequence = try XCTUnwrap(journal.pendingRaw(after: 0, epoch: epoch).first?.sequence)
        _ = cp.pipeline.process(value.sample, now: value.receivedAt, wantsDisplay: false, wantsTrack: true,
                                receivedAtUptime: value.receivedUptime)
        try journal.checkpoint(cp, drafts: [], decisions: [value.sample.sampleID!: "pending"])
        let writer = TrackPointBatchWriter(); writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        try await engine.recover()
        try await waitUntil { try self.points(store).count == 1 }
        let live = envelope(1, runID: engine.runID, at: now, uptime: ProcessInfo.processInfo.systemUptime)
        engine.ingest([live.sample], receivedAt: live.receivedAt, receivedUptime: live.receivedUptime)
        try await engine.recover(); engine.flush(); try await engine.recover()
        try await waitUntil { try self.points(store).count == 2 && journal.pendingDrafts().isEmpty }
        let saved = try points(store)
        XCTAssertNotEqual(saved[0].sessionID, saved[1].sessionID)
        XCTAssertNotEqual(saved[0].segmentID, saved[1].segmentID)
        await writer.discardPendingAndWait()
    }

    func testSwiftDataCommitBeforeAcknowledgementIsNotDuplicatedAfterReplay() async throws {
        let store = try container(), url = journalURL(), journal = try LocationJournal(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let epoch = try journal.state().epoch
        var draft = FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(), source: "gps")
        draft.recordingReceiptKey = "\(epoch)/\(UUID())/v1"
        try journal.checkpoint(RecordingCheckpoint(epoch: epoch), drafts: [draft], decisions: [:])
        let saved = await FootprintStore.persistTrackBatch([draft], container: store)
        XCTAssertTrue(saved)
        XCTAssertEqual(try journal.pendingDrafts().count, 1)
        let writer = TrackPointBatchWriter(); writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        try await engine.recover()
        try await waitUntil { try journal.pendingDrafts().isEmpty }
        XCTAssertEqual(try points(store).count, 1)
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 1)
        await writer.discardPendingAndWait()
    }

    func testCommittedOutboxSurvivesReceiverLossBeforeSwiftDataIsConfigured() async throws {
        let store = try container(), url = journalURL(), previousRun = UUID()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = try LocationJournal(url: url), epoch = try journal.state().epoch
        let samples = (0..<2).map { envelope($0, runID: previousRun, at: Date()) }
        try journal.append(samples, epoch: epoch)
        let offlineWriter = TrackPointBatchWriter()
        let firstReceiver = RecordingRecoveryCoordinator(writer: offlineWriter) { try LocationJournal(url: url) }
        try await firstReceiver.recover()
        XCTAssertEqual(try journal.pendingDrafts().count, 2)
        let stableKeys = try journal.pendingDrafts().map(\.recordingReceiptKey)
        XCTAssertTrue(try points(store).isEmpty)
        let writer = TrackPointBatchWriter(); writer.configure(container: store)
        let restarted = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        try await restarted.recover()
        try await waitUntil { try self.points(store).count == 2 && journal.pendingDrafts().isEmpty }
        XCTAssertEqual(try points(store).map { $0.recordingReceipt?.key }, stableKeys)
        await offlineWriter.discardPendingAndWait()
        await writer.discardPendingAndWait()
    }

    func testInvalidCoordinateIsDecidedWithoutBlockingFollowingValidSample() async throws {
        let store = try container(), url = journalURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = try LocationJournal(url: url), writer = TrackPointBatchWriter()
        writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        let now = Date()
        let invalid = RawLocationSample(latitude: .nan, longitude: 121, timestamp: now,
                                        horizontalAccuracy: 5, source: .standard)
        let valid = envelope(1, runID: engine.runID, at: now)
        engine.ingest([invalid, valid.sample], receivedAt: valid.receivedAt)
        try await engine.recover(); engine.flush(); try await engine.recover()
        try await waitUntil { try self.points(store).count == 1 && journal.pendingDrafts().isEmpty }
        XCTAssertEqual(try points(store).first?.longitude, valid.sample.longitude)
        await writer.discardPendingAndWait()
    }

    func testDelayedVisitAndLateSampleAreHistoricalAndDoNotChangeLiveMotion() async throws {
        let store = try container(), url = journalURL(), writer = TrackPointBatchWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        let journal = try LocationJournal(url: url), base = Date()
        let live = envelope(2, runID: engine.runID, at: base)
        engine.ingest([live.sample], receivedAt: live.receivedAt, receivedUptime: live.receivedUptime)
        try await engine.recover()
        let visit = RawLocationSample(latitude: 31.2, longitude: 121.2,
            timestamp: base.addingTimeInterval(-2 * 86_400), horizontalAccuracy: 30,
            source: .visit, sampleID: UUID())
        let late = envelope(1, runID: engine.runID, at: base)
        engine.ingest([visit], receivedAt: live.receivedAt, receivedUptime: live.receivedUptime,
                      eventKind: .visitArrival)
        engine.ingest([late.sample], receivedAt: live.receivedAt, receivedUptime: live.receivedUptime)
        try await engine.recover(); engine.flush(); try await engine.recover()
        try await waitUntil { try self.points(store).count == 3 && journal.pendingDrafts().isEmpty }
        let saved = try points(store)
        XCTAssertEqual(saved.filter { $0.recordingQualityRaw == "event" }.count, 2)
        let state = try journal.state()
        let checkpoint = try RecordingCodec.decode(RecordingCheckpoint.self, from: XCTUnwrap(state.checkpoint))
        XCTAssertEqual(checkpoint.lastLiveTimestamp, live.sample.timestamp)
        XCTAssertEqual(Set(saved.compactMap(\.sessionID)).count, 3)
        let raw = try journal.pendingRaw(after: 0, epoch: state.epoch)
        XCTAssertEqual(raw.first { $0.envelope.sample.source == .visit }?.envelope.eventKind, .visitArrival)
        await writer.discardPendingAndWait()
    }

    func testWallClockRollbackStartsNewLiveSessionRatherThanDroppingAllFollowingPoints() async throws {
        let store = try container(), url = journalURL(), writer = TrackPointBatchWriter()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        let journal = try LocationJournal(url: url), now = Date()
        let first = envelope(0, runID: engine.runID, at: now, uptime: 100)
        let second = envelope(0, runID: engine.runID, at: now.addingTimeInterval(-60), uptime: 110)
        engine.ingest([first.sample], receivedAt: first.receivedAt, receivedUptime: first.receivedUptime)
        try await engine.recover()
        engine.ingest([second.sample], receivedAt: second.receivedAt, receivedUptime: second.receivedUptime)
        try await engine.recover(); engine.flush(); try await engine.recover()
        try await waitUntil { try self.points(store).count == 2 && journal.pendingDrafts().isEmpty }
        let saved = try points(store)
        XCTAssertNotEqual(saved[0].sessionID, saved[1].sessionID)
        XCTAssertFalse(saved.contains { $0.recordingQualityRaw == "event" })
        await writer.discardPendingAndWait()
    }

    func testAdmissionBudgetBoundsQueuedAndFailedUncommittedSamples() async throws {
        let writer = TrackPointBatchWriter(), now = Date(), run = UUID()
        let engine = RecordingRecoveryCoordinator(writer: writer, runID: run) {
            throw NSError(domain: "storage-unavailable", code: 1)
        }
        let values = (0..<256).map { envelope($0, runID: run, at: now).sample }
        engine.ingest(Array(values.prefix(128)))
        engine.ingest(Array(values.suffix(128)))
        engine.ingest([envelope(300, runID: run, at: now).sample])
        let health = try await engine.healthSnapshot()
        XCTAssertEqual(health.queueHighWater, 256)
        XCTAssertEqual(health.storageIssue, .queueFull)
        XCTAssertEqual(health.rawCommitted, 0)
        await writer.discardPendingAndWait()
    }

    func testResetCutoffRejectsLatePreResetLocation() async throws {
        let store = try container(), url = journalURL(), journal = try LocationJournal(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let writer = TrackPointBatchWriter(); writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        try await engine.beginReset()
        let late = envelope(0, runID: engine.runID, at: Date().addingTimeInterval(-60))
        engine.ingest([late.sample], receivedAt: Date())
        do { try await engine.recover(); XCTFail("Reset should block replay") } catch {}
        try await engine.finishReset()
        engine.ingest([late.sample], receivedAt: Date())
        try await engine.recover(); engine.flush(); try await engine.recover()
        XCTAssertTrue(try points(store).isEmpty)
        let state = try journal.state()
        let cp = try RecordingCodec.decode(RecordingCheckpoint.self, from: XCTUnwrap(state.checkpoint))
        XCTAssertGreaterThan(cp.lastSequence, 0)
        XCTAssertTrue(try journal.pendingDrafts().isEmpty)
        await writer.discardPendingAndWait()
    }

    func testResetMarkerRecoveryDeletesExistingModelsAndReceiptBeforeReenablingReplay() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let store = try ModelContainer(for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self, configurations: config)
        let url = journalURL(), journal = try LocationJournal(url: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var draft = FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(), source: "gps")
        draft.recordingReceiptKey = "\(try journal.state().epoch)/\(UUID())/v1"
        _ = await FootprintStore.persistTrackBatch([draft], container: store)
        _ = try journal.beginReset()
        let writer = TrackPointBatchWriter(); writer.configure(container: store)
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: url) }
        let pending = try await engine.resetIsPending()
        XCTAssertTrue(pending)
        try await DataManagementService.resetAllLocalData(in: store.mainContext, recording: engine)
        XCTAssertFalse(try journal.state().resetPending)
        XCTAssertTrue(try points(store).isEmpty)
        XCTAssertEqual(try ModelContext(store).fetchCount(FetchDescriptor<RecordingCommitReceipt>()), 0)
        await writer.discardPendingAndWait()
    }
}
