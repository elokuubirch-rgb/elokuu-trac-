import CryptoKit
import Foundation
import SwiftData

/// Reprocessing publishes derived decisions only, never new measured coordinates.
@MainActor
final class ObservationReprocessingService {
    enum Failure: Error, Equatable {
        case noObservations, dayNotClosed, invalidConfiguration, invalidEvidence
        case missingReceptionTime, capacity, inputChanged
    }
    struct Result: Equatable, Sendable {
        let observationCount: Int
        let changedCount: Int
    }
    enum Stage: Sendable { case preparing, replaying, publishing }
    nonisolated static let algorithmVersion = "location-replay-v1/pipeline-v3"
    private let container: ModelContainer
    private let now: @Sendable () -> Date
    private var requestID = UUID()
    private var worker: Task<Prepared, Error>?
    init(container: ModelContainer, now: @escaping @Sendable () -> Date = { Date() }) {
        self.container = container; self.now = now
    }

    /// Replays a bounded immutable snapshot and publishes only the selected closed day.
    /// Existing measurements/map geometry remain authoritative and are not rewritten.
    func submit(date: Date, configuration: LocationFilterConfiguration = .init(),
                calendar: Calendar = .current,
                onStage: @escaping @MainActor @Sendable (Stage) -> Void = { _ in }) async throws -> Result {
        cancel()
        let token = requestID
        try Task.checkCancellation()
        guard date.timeIntervalSince1970.isFinite else { throw Failure.dayNotClosed }
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start), end <= now() else {
            throw Failure.dayNotClosed
        }
        guard configuration.trackMaxAccuracy >= 0, configuration.maximumTrackAge >= 0,
              configuration.futureTimestampTolerance >= 0,
              configuration.postFilter.windowPointCount >= 5,
              configuration.postFilter.windowMaxDuration > 0,
              configuration.postFilter.windowMaxDuration <= 6 * 3_600 else { throw Failure.invalidConfiguration }
        let fingerprint: String
        do { fingerprint = try ObservationEvidenceStore.fingerprint(configuration) }
        catch { throw Failure.invalidConfiguration }
        onStage(.preparing)
        guard requestID == token else { throw CancellationError() }
        let upper = end.addingTimeInterval(configuration.postFilter.windowMaxDuration)
        // The backup contract uses secondsSince1970. Canonicalize this derived
        // completion time once so epoch conversion cannot alter it on restoration.
        let processedAt = Date(timeIntervalSince1970: now().timeIntervalSince1970)
        let source = container
        let job = Task.detached(priority: .userInitiated) {
            let original = try Self.snapshot(from: source, start: start, end: end, upper: upper)
            await onStage(.replaying)
            let decisions = try Self.replay(original.inputs, start: start, end: end,
                                           configuration: configuration, fingerprint: fingerprint,
                                           processedAt: processedAt)
            try Task.checkCancellation()
            await onStage(.publishing)
            let revision = DataRevisionStore.snapshot().evidence
            let current = try Self.snapshot(from: source, start: start, end: end, upper: upper)
            guard current.digest == original.digest else { throw Failure.inputChanged }
            return Prepared(decisions: decisions, evidenceRevision: revision)
        }
        worker = job
        defer { if requestID == token { worker = nil } }
        let prepared = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard token == requestID else { throw CancellationError() }
        // Hash validation runs off-main. All production evidence writes/reset commit
        // this revision synchronously on the main actor; no suspension before save.
        guard DataRevisionStore.snapshot().evidence == prepared.evidenceRevision else { throw Failure.inputChanged }
        let decisions = prepared.decisions
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let models = try context.fetch(FetchDescriptor<LocationProcessingDecision>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end }))
        let byID = Dictionary(uniqueKeysWithValues: models.map { ($0.observationID, $0) })
        var changed = 0
        do {
            for value in decisions {
                guard let model = byID[value.observationID], model.timestamp == value.timestamp else {
                    throw Failure.inputChanged
                }
                if Self.sameResult(BackupProcessingDecision(model), value) { continue }
                model.dispositionRaw = value.dispositionRaw; model.reason = value.reason
                model.segmentBreakReasonRaw = value.segmentBreakReasonRaw
                model.algorithmVersion = value.algorithmVersion
                model.configurationFingerprint = value.configurationFingerprint
                model.confidence = value.confidence; model.processedAt = processedAt
                changed += 1
            }
            try Task.checkCancellation()
            if changed > 0 { try context.save() }
        } catch { context.rollback(); throw error }
        if changed > 0 {
            ObservationEvidenceStore.shared.refreshDecisions(in: container)
            DataRevisionStore.commit(.evidence, reason: "ObservationReprocessingService", invalidatesDisplay: false)
        }
        return Result(observationCount: decisions.count, changedCount: changed)
    }

    func cancel() {
        requestID = UUID()
        worker?.cancel(); worker = nil
    }

    private struct Input: Sendable {
        let sample: RawLocationSample
        let original: BackupProcessingDecision
    }
    private struct Snapshot: Sendable {
        let inputs: [Input]
        let digest: Data
    }
    private struct Prepared: Sendable {
        let decisions: [BackupProcessingDecision]
        let evidenceRevision: Int
    }

    /// Warm up from the beginning of retained evidence, not an arbitrary midnight.
    /// Read up to the post-filter lookahead; only target-day decisions are published.
    private nonisolated static func snapshot(from container: ModelContainer,
                                            start: Date, end: Date, upper: Date) throws -> Snapshot {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let count = try context.fetchCount(FetchDescriptor<LocationObservation>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end }))
        guard count > 0 else { throw Failure.noObservations }
        let decisions = try context.fetch(FetchDescriptor<LocationProcessingDecision>(
            predicate: #Predicate { $0.timestamp < upper }))
        guard decisions.count <= ObservationEvidenceStore.maximumRecords else { throw Failure.capacity }
        let byID = Dictionary(uniqueKeysWithValues: decisions.map { ($0.observationID, BackupProcessingDecision($0)) })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var digest = SHA256()
        var inputs: [Input] = []
        var payloadBytes = 0
        try context.enumerate(FetchDescriptor<LocationObservation>(
            predicate: #Predicate { $0.timestamp < upper },
            sortBy: [SortDescriptor(\LocationObservation.observationID)]), batchSize: 500) { model in
            try Task.checkCancellation()
            guard inputs.count < ObservationEvidenceStore.maximumRecords,
                  model.payload.count <= ObservationEvidenceStore.maximumPayloadBytes - payloadBytes else {
                throw Failure.capacity
            }
            guard let sample = model.sample, ObservationEvidenceStore.isPersistable(sample),
                  sample.observationID.uuidString == model.observationID,
                  sample.timestamp == model.timestamp,
                  let decision = byID[model.observationID], decision.timestamp == sample.timestamp else {
                throw Failure.invalidEvidence
            }
            guard sample.receivedAt != nil else { throw Failure.missingReceptionTime }
            payloadBytes += model.payload.count
            digest.update(data: Data(model.observationID.utf8))
            digest.update(data: model.payload)
            digest.update(data: try encoder.encode(decision))
            inputs.append(Input(sample: sample, original: decision))
        }
        guard inputs.count == decisions.count else { throw Failure.invalidEvidence }
        return Snapshot(inputs: inputs, digest: Data(digest.finalize()))
    }

    private nonisolated static func replay(_ inputs: [Input], start: Date, end: Date,
                                          configuration: LocationFilterConfiguration,
                                          fingerprint: String, processedAt: Date) throws -> [BackupProcessingDecision] {
        let ordered = inputs.sorted {
            if $0.sample.receivedAt != $1.sample.receivedAt { return $0.sample.receivedAt! < $1.sample.receivedAt! }
            if $0.sample.timestamp != $1.sample.timestamp { return $0.sample.timestamp < $1.sample.timestamp }
            return $0.sample.observationID.uuidString < $1.sample.observationID.uuidString
        }
        var pipeline = CoreLocationPipeline()
        var values: [UUID: BackupProcessingDecision] = [:]
        var lastStandard: Date?
        func decide(_ id: UUID, disposition: String, reason: String, confidence: Double? = nil) {
            guard let previous = values[id] else { return }
            values[id] = BackupProcessingDecision(
                observationID: previous.observationID, timestamp: previous.timestamp,
                dispositionRaw: disposition, reason: reason,
                segmentBreakReasonRaw: previous.segmentBreakReasonRaw,
                algorithmVersion: algorithmVersion, configurationFingerprint: fingerprint,
                processedAt: processedAt, confidence: confidence)
        }
        func finalize(_ points: [FinalizedTrackPoint]) {
            for point in points {
                decide(point.candidateID, disposition: "accepted", reason: "recomputedFinalized",
                       confidence: point.finalConfidence)
            }
        }
        for input in ordered {
            try Task.checkCancellation()
            let sample = input.sample
            // Preserve the explicit restart boundary if retained; do not invent pauses.
            if input.original.segmentBreakReasonRaw == "locationRestart" {
                finalize(pipeline.flushTrack()); pipeline.resetTrackState()
            }
            if sample.source == .standard { lastStandard = sample.receivedAt }
            let routes = input.original.reason != "auxiliaryWakeOnly"
                && LocationCaptureRoutingPolicy.shouldProcessTrack(
                    source: sample.source, lastStandardReceivedAt: lastStandard, now: sample.receivedAt!)
            let output = pipeline.process(sample, now: sample.receivedAt!, wantsDisplay: false,
                                          wantsTrack: routes, configuration: configuration)
            let boundary = input.original.segmentBreakReasonRaw == "locationRestart"
                ? "locationRestart" : output.segmentBreakReason?.rawValue
            values[sample.observationID] = BackupProcessingDecision(
                observationID: sample.observationID.uuidString, timestamp: sample.timestamp,
                dispositionRaw: "pending", reason: "awaitingWindow", segmentBreakReasonRaw: boundary,
                algorithmVersion: algorithmVersion, configurationFingerprint: fingerprint,
                processedAt: processedAt, confidence: nil)
            if !routes { decide(sample.observationID, disposition: "excluded", reason: "auxiliaryWakeOnly") }
            else if let reason = output.trackQualityRejection {
                decide(sample.observationID, disposition: "excluded", reason: "quality:\(reason.rawValue)")
            } else if case .reject(let reason) = output.realtimeDecision {
                decide(sample.observationID, disposition: "excluded", reason: "realtime:\(reason.rawValue)")
            }
            for removal in output.postFilterOutput?.removedCandidates ?? [] {
                decide(removal.candidateID, disposition: "excluded", reason: "window:\(removal.reason.rawValue)")
            }
            finalize(output.finalizedTrackPoints)
        }
        finalize(pipeline.flushTrack())
        try Task.checkCancellation()
        return values.values.filter { $0.timestamp >= start && $0.timestamp < end }
            .sorted { $0.observationID < $1.observationID }
    }

    private nonisolated static func sameResult(_ lhs: BackupProcessingDecision,
                                              _ rhs: BackupProcessingDecision) -> Bool {
        lhs.observationID == rhs.observationID && lhs.timestamp == rhs.timestamp
            && lhs.dispositionRaw == rhs.dispositionRaw && lhs.reason == rhs.reason
            && lhs.segmentBreakReasonRaw == rhs.segmentBreakReasonRaw
            && lhs.algorithmVersion == rhs.algorithmVersion
            && lhs.configurationFingerprint == rhs.configurationFingerprint
            && lhs.confidence == rhs.confidence
    }
}
