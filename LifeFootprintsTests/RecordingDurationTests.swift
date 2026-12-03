import XCTest
import SwiftData
@testable import LifeFootprints

final class RecordingDurationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private let run = UUID()
    private func receipt(_ seconds: Double, north: Double = 0, accuracy: Double = 5,
                         speed: Double = -1, source: LocationSampleSource = .standard,
                         runID: UUID? = nil, wall: Double? = nil, uptime: Double? = nil) -> RecordingEnvelope {
        let sample = RawLocationSample(latitude: 31 + north / 111_000, longitude: 121,
            timestamp: base.addingTimeInterval(seconds), speed: speed,
            horizontalAccuracy: accuracy, source: source)
        return RecordingEnvelope(sample: sample, receivedAt: base.addingTimeInterval(wall ?? seconds),
            receivedUptime: uptime ?? seconds, runID: runID ?? run, configuration: .init())
    }
    private func stationary() -> RecordingDurationAccumulator {
        var value = RecordingDurationAccumulator()
        for i in 0...12 { value.observe(receipt(Double(i) * 10)) }
        return value
    }
    func testConfirmedStationaryTimeSurvivesRoutePointThinning() {
        let value = stationary().summary
        XCTAssertEqual(value.stationaryDuration, 80)
        XCTAssertEqual(value.unclassifiedDuration, 40)
        XCTAssertEqual(value.movingDuration, 0)
        XCTAssertEqual(value.gapDuration, 0)
        XCTAssertEqual(value.coverage, 1)
        XCTAssertEqual(value.observedDuration, 120)
    }
    func testMovingRequiresTwoConfirmedEndpoints() {
        var value = RecordingDurationAccumulator()
        for i in 0...6 { value.observe(receipt(Double(i) * 10, north: Double(i) * 40, speed: 4)) }
        XCTAssertEqual(value.summary.movingDuration, 30)
        XCTAssertEqual(value.summary.unclassifiedDuration, 30)
        XCTAssertEqual(value.summary.observedDuration, 60)
    }
    func testConfirmedStationaryMaySpan75SecondsButNotAnUnobservedPause() {
        var value = stationary()
        value.observe(receipt(195))
        XCTAssertEqual(value.summary.stationaryDuration, 155)
        value.observe(receipt(400))
        XCTAssertEqual(value.summary.gapDuration, 205)
        XCTAssertEqual(value.summary.stationaryDuration, 155)
        value.observe(receipt(410))
        XCTAssertEqual(value.summary.unclassifiedDuration, 50)
    }
    func testUnknownIntervalsCannotUseStationaryAllowance() {
        var value = RecordingDurationAccumulator()
        value.observe(receipt(0)); value.observe(receipt(60))
        XCTAssertEqual(value.summary.gapDuration, 60)
        XCTAssertEqual(value.summary.coverage, 0)
    }
    func testPoorAccuracyCreatesGapOnBothSides() {
        var value = stationary()
        value.observe(receipt(130, accuracy: 80))
        value.observe(receipt(140))
        XCTAssertEqual(value.summary.gapDuration, 20)
        XCTAssertEqual(value.summary.stationaryDuration, 80)
        XCTAssertEqual(value.summary.coverage!, 120.0 / 140, accuracy: 0.00001)
    }
    func testLargeUnsupportedJumpCannotBecomeCoveredTime() {
        var value = RecordingDurationAccumulator()
        value.observe(receipt(0)); value.observe(receipt(5, north: 1_000))
        XCTAssertEqual(value.summary.gapDuration, 5)
    }
    func testMovingGapUsesRouteContinuityPolicy() {
        var value = RecordingDurationAccumulator()
        for i in 0...6 { value.observe(receipt(Double(i) * 10, north: Double(i) * 40, speed: 4)) }
        value.observe(receipt(91, north: 360, speed: 4))
        XCTAssertEqual(value.summary.gapDuration, 31)
        XCTAssertEqual(value.summary.movingDuration, 30)
    }
    func testContinuousHighSpeedEvidenceFromPipelineMatchesCoverageRules() {
        var value = RecordingDurationAccumulator(), pipeline = CoreLocationPipeline()
        for i in 0...8 {
            let envelope = receipt(Double(i) * 10, north: Double(i) * 1_000)
            let output = pipeline.process(envelope.sample, now: envelope.receivedAt,
                wantsDisplay: false, wantsTrack: true, receivedAtUptime: envelope.receivedUptime)
            value.observe(envelope, realtimeDecision: output.realtimeDecision)
        }
        XCTAssertEqual(value.summary.gapDuration, 20)
        XCTAssertGreaterThan(value.summary.movingDuration, 0)
        XCTAssertEqual(value.summary.observedDuration, 80)
    }
    func testVisitSignificantChangeDuplicateAndLatePointsDoNotChangeSummary() {
        var value = stationary()
        let reference = value.summary
        value.observe(receipt(125, source: .visit))
        value.observe(receipt(126, source: .significantChange))
        value.observe(receipt(120)); value.observe(receipt(100, wall: 120, uptime: 120))
        XCTAssertEqual(value.summary, reference)
        value.observe(receipt(130))
        XCTAssertEqual(value.summary.stationaryDuration, reference.stationaryDuration + 10)
        XCTAssertEqual(value.summary.lastObservationAt, base.addingTimeInterval(130))
    }
    func testOffWindowDoesNotInflateGapOrCoverageDenominator() {
        var value = stationary()
        value.endWindow()
        value.observe(receipt(3_600)); value.observe(receipt(3_610))
        XCTAssertEqual(value.summary.gapDuration, 0)
        XCTAssertEqual(value.summary.observedDuration, 130)
    }
    func testRestartIsGapEvenWithCloseCoordinates() {
        var value = stationary()
        value.observe(receipt(130, runID: UUID()))
        XCTAssertEqual(value.summary.gapDuration, 10)
        XCTAssertEqual(value.summary.stationaryDuration, 80)
    }
    func testServiceInterruptionIsGapWithoutPretendingProcessRestart() {
        var value = stationary()
        value.interrupt(); value.observe(receipt(130))
        XCTAssertEqual(value.summary.gapDuration, 10)
        XCTAssertEqual(value.summary.stationaryDuration, 80)
    }
    func testClockRollbackAndForwardJumpUseMonotonicGap() {
        for jump in [-3_600.0, 3_600] {
            var value = stationary()
            value.observe(receipt(130 + jump, wall: 130 + jump, uptime: 130))
            XCTAssertEqual(value.summary.gapDuration, 10)
            XCTAssertEqual(value.summary.observedDuration, 130)
        }
    }
    func testClockRollbackAcrossProcessStartsNewWindowWithoutNegativeTime() {
        var value = stationary()
        value.observe(receipt(-3_000, runID: UUID(), uptime: 1))
        XCTAssertEqual(value.summary.observedDuration, 120)
        XCTAssertEqual(value.summary.lastObservationAt, base.addingTimeInterval(-3_000))
    }
    func testSinglePointHasNoPercentageAndSerializationPreservesEvidence() throws {
        var value = RecordingDurationAccumulator()
        XCTAssertNil(value.summary.coverage)
        value.observe(receipt(0))
        XCTAssertNil(value.summary.coverage)
        value = try RecordingCodec.decode(RecordingDurationAccumulator.self, from: RecordingCodec.encode(value))
        value.observe(receipt(10))
        XCTAssertEqual(value.summary.observedDuration, 10)
        XCTAssertEqual(value.summary.coverage, 1)
    }
    func testOldCheckpointDoesNotInventHistoricalDuration() throws {
        let checkpoint = RecordingCheckpoint(epoch: UUID())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: RecordingCodec.encode(checkpoint)) as? [String: Any])
        json.removeValue(forKey: "durations")
        let decoded = try RecordingCodec.decode(RecordingCheckpoint.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.durations)
    }
    func testAllBucketsPartitionObservedTimeAcrossMixedStream() throws {
        var value = RecordingDurationAccumulator()
        for i in 0...1_000 {
            let time = Double(i) * 10
            value.observe(receipt(time, north: i < 100 ? 0 : Double(i) * 40,
                accuracy: i.isMultiple(of: 37) ? 80 : 5, speed: i < 100 ? -1 : 4))
        }
        let s = value.summary
        XCTAssertEqual(s.observedDuration, 10_000)
        XCTAssertEqual(s.coveredDuration + s.gapDuration, s.observedDuration)
        XCTAssertTrue((0...1).contains(s.coverage!))
        XCTAssertGreaterThan(s.movingDuration, 0)
        XCTAssertGreaterThan(s.stationaryDuration, 0)
        XCTAssertLessThan(try RecordingCodec.encode(value).count, 16_000)
    }
}

@MainActor final class RecordingDurationPersistenceTests: XCTestCase {
    private func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("duration-\(UUID())/journal.sqlite")
    }
    private func envelopes(run: UUID, base: Date) -> [RecordingEnvelope] {
        (0...12).map { i in
            let date = base.addingTimeInterval(Double(i) * 10)
            return RecordingEnvelope(sample: RawLocationSample(latitude: 31, longitude: 121,
                timestamp: date, horizontalAccuracy: 5, source: .standard), receivedAt: date,
                receivedUptime: Double(i) * 10, runID: run, configuration: .init())
        }
    }
    func testRawOnlyCrashAndRepeatedRecoveryCountDurationExactlyOnce() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let values = envelopes(run: UUID(), base: Date().addingTimeInterval(-4 * 86_400))
        try journal.append(values, epoch: journal.state().epoch)
        let writer = TrackPointBatchWriter()
        let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: path) }
        try await engine.recover()
        let first = try await engine.healthSnapshot().durations
        XCTAssertEqual(first?.stationaryDuration, 80)
        try await engine.recover()
        let repeated = try await engine.healthSnapshot().durations
        XCTAssertEqual(repeated, first)
        let reopened = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter()) { try LocationJournal(url: path) }
        try await reopened.recover()
        let restored = try await reopened.healthSnapshot().durations
        XCTAssertEqual(restored, first)
        await writer.discardPendingAndWait()
    }
    func testCommittedSummarySurvivesRawPruningAndResetClearsIt() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let values = envelopes(run: UUID(), base: Date().addingTimeInterval(-9 * 86_400))
        let epoch = try journal.state().epoch
        try journal.append(values, epoch: epoch)
        var checkpoint = RecordingCheckpoint(epoch: epoch)
        var accumulator = RecordingDurationAccumulator()
        for value in values { accumulator.observe(value) }
        checkpoint.durations = accumulator
        checkpoint.lastSequence = try XCTUnwrap(journal.pendingRaw(after: 0, epoch: epoch).last?.sequence)
        try journal.checkpoint(checkpoint, drafts: [], decisions: Dictionary(uniqueKeysWithValues: values.map { ($0.sample.sampleID!, "rejected:stationary") }))
        try journal.prune(before: Date())
        XCTAssertTrue(try journal.pendingRaw(after: 0, epoch: epoch).isEmpty)
        let engine = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter()) { try LocationJournal(url: path) }
        try await engine.recover()
        let restored = try await engine.healthSnapshot().durations
        XCTAssertEqual(restored, accumulator.summary)
        try await engine.beginReset(); try await engine.finishReset()
        let reset = try await engine.healthSnapshot().durations
        XCTAssertNil(reset)
    }
    func testDisabledBoundaryPersistsAndExcludesOffTimeAfterRelaunch() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let run = UUID(), base = Date()
        try journal.append(envelopes(run: run, base: base), epoch: journal.state().epoch)
        let engine = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: run) { try LocationJournal(url: path) }
        try await engine.recover()
        engine.recordEvent(.recordingDisabled)
        _ = try await engine.healthSnapshot() // serial queue barrier
        let newRun = UUID(), values = envelopes(run: newRun, base: base.addingTimeInterval(3_600))
        try journal.append(Array(values.prefix(2)), epoch: journal.state().epoch)
        let reopened = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: newRun) { try LocationJournal(url: path) }
        try await reopened.recover()
        let summary = try await reopened.healthSnapshot().durations
        XCTAssertEqual(summary?.gapDuration, 0)
        XCTAssertEqual(summary?.observedDuration, 130)
    }
    func testFailedCheckpointDoesNotPublishOrDoubleCountDurationOnRetry() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let run = UUID(), base = Date(), epoch = try journal.state().epoch
        let values = envelopes(run: run, base: base)
        try journal.append(values, epoch: epoch)
        let engine = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: run) { try LocationJournal(url: path) }
        try await engine.recover()
        var next = try RecordingCodec.decode(RecordingCheckpoint.self, from: XCTUnwrap(journal.state().checkpoint))
        let extra = RecordingEnvelope(sample: RawLocationSample(latitude: 31, longitude: 121,
            timestamp: base.addingTimeInterval(130), horizontalAccuracy: 5, source: .standard),
            receivedAt: base.addingTimeInterval(130), receivedUptime: 130, runID: run, configuration: .init())
        try journal.append([extra, extra], epoch: epoch)
        next.durations?.observe(extra)
        next.lastSequence = try XCTUnwrap(journal.pendingRaw(after: next.lastSequence, epoch: epoch).last?.sequence)
        let badDraft = FootprintDraft(latitude: 31, longitude: 121, timestamp: extra.sample.timestamp, source: "gps")
        XCTAssertThrowsError(try journal.checkpoint(next, drafts: [badDraft], decisions: [:]))
        let afterFailure = try RecordingCodec.decode(RecordingCheckpoint.self, from: XCTUnwrap(journal.state().checkpoint))
        XCTAssertEqual(afterFailure.durations?.summary.stationaryDuration, 80)
        try await engine.recover()
        let afterRetry = try await engine.healthSnapshot().durations
        XCTAssertEqual(afterRetry?.stationaryDuration, 90)
        XCTAssertEqual(afterRetry?.observedDuration, 130)
        try await engine.recover()
        let repeated = try await engine.healthSnapshot().durations
        XCTAssertEqual(repeated, afterRetry)
    }
    func testBlockedDisableBoundaryRetriesBeforeAdmittingNextWindow() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let run = UUID(), base = Date()
        try journal.append(envelopes(run: run, base: base), epoch: journal.state().epoch)
        let probe = DurationJournalFactory(journal: journal)
        probe.blocked = true
        let engine = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: run) { try probe.open() }
        engine.recordEvent(.recordingDisabled)
        _ = try await engine.healthSnapshot()
        probe.blocked = false
        try await engine.recover()
        let values = Array(envelopes(run: run, base: base.addingTimeInterval(3_600)).prefix(2))
        try journal.append(values, epoch: journal.state().epoch)
        try await engine.recover()
        let summary = try await engine.healthSnapshot().durations
        XCTAssertEqual(summary?.gapDuration, 0)
        XCTAssertEqual(summary?.observedDuration, 130)
    }
    func testExplicitEnableStartsNewWindowIfPreviousDisableWasNeverPersisted() async throws {
        let path = url(), journal = try LocationJournal(url: path)
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let oldRun = UUID(), base = Date()
        try journal.append(envelopes(run: oldRun, base: base), epoch: journal.state().epoch)
        let first = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: oldRun) { try LocationJournal(url: path) }
        try await first.recover()
        // Emulate a process exit before the disabled event could reach disk.
        let newRun = UUID()
        let reopened = RecordingRecoveryCoordinator(writer: TrackPointBatchWriter(), runID: newRun) { try LocationJournal(url: path) }
        reopened.recordEvent(.recordingEnabled)
        _ = try await reopened.healthSnapshot()
        try journal.append(Array(envelopes(run: newRun, base: base.addingTimeInterval(3_600)).prefix(2)), epoch: journal.state().epoch)
        try await reopened.recover()
        let summary = try await reopened.healthSnapshot().durations
        XCTAssertEqual(summary?.gapDuration, 0)
        XCTAssertEqual(summary?.observedDuration, 130)
    }
}

private final class DurationJournalFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var isBlocked = false
    let journal: LocationJournal
    var blocked: Bool {
        get { lock.withLock { isBlocked } }
        set { lock.withLock { isBlocked = newValue } }
    }
    init(journal: LocationJournal) { self.journal = journal }
    func open() throws -> LocationJournal {
        if blocked { throw NSError(domain: "DurationStorage", code: 1) }
        return journal
    }
}
