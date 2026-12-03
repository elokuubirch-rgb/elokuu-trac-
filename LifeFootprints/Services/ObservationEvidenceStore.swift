import CryptoKit
import Foundation
import SwiftData

final class ObservationEvidenceStore: @unchecked Sendable {
    static let shared = ObservationEvidenceStore()
    nonisolated static let enabledKey = "rawObservationEvidenceEnabledV1"
    nonisolated static let maximumRecords = 50_000
    nonisolated static let maximumPayloadBytes = 32 * 1_024 * 1_024

    enum Failure: String { case capacity, writeFailed, invalidSample, unavailable, identityConflict }
    private let operationLock = NSLock()
    private let stateLock = NSLock()
    private var counters = (recordCount: 0, payloadBytes: 0, failure: Optional<Failure>.none, failedCaptureCount: 0)
    var recordCount: Int {
        get { stateLock.withLock { counters.recordCount } }
        set { stateLock.withLock { counters.recordCount = newValue } }
    }
    var payloadBytes: Int {
        get { stateLock.withLock { counters.payloadBytes } }
        set { stateLock.withLock { counters.payloadBytes = newValue } }
    }
    var failure: Failure? {
        get { stateLock.withLock { counters.failure } }
        set { stateLock.withLock { counters.failure = newValue } }
    }
    var failedCaptureCount: Int {
        get { stateLock.withLock { counters.failedCaptureCount } }
        set { stateLock.withLock { counters.failedCaptureCount = newValue } }
    }
    private var context: ModelContext?
    private var container: ModelContainer?
    private let defaults: UserDefaults
    private let maximumRecords: Int
    private let maximumPayloadBytes: Int

    init(defaults: UserDefaults = .standard,
         maximumRecords: Int = ObservationEvidenceStore.maximumRecords,
         maximumPayloadBytes: Int = ObservationEvidenceStore.maximumPayloadBytes) {
        self.defaults = defaults
        self.maximumRecords = maximumRecords
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    var enabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    func setEnabled(_ enabled: Bool) { defaults.set(enabled, forKey: Self.enabledKey) }

    func configure(container: ModelContainer) {
        operationLock.lock(); defer { operationLock.unlock() }
        self.container = container
        context = ModelContext(container)
        context?.autosaveEnabled = false
        do {
            let audit = ModelContext(container)
            let actualCount = try audit.fetchCount(FetchDescriptor<LocationObservation>())
            let ledger = try audit.fetch(FetchDescriptor<ObservationCapacityLedger>()).first
            guard ledger?.recordCount == actualCount || (ledger == nil && actualCount == 0),
                  (ledger?.payloadBytes ?? 0) >= 0 else { throw CocoaError(.fileReadCorruptFile) }
            recordCount = actualCount; payloadBytes = ledger?.payloadBytes ?? 0
            failure = recordCount >= maximumRecords || payloadBytes >= maximumPayloadBytes ? .capacity : nil
        } catch { failure = .unavailable }
    }

    @discardableResult
    func capture(_ sample: RawLocationSample, configuration: LocationFilterConfiguration) -> Bool {
        operationLock.lock(); defer { operationLock.unlock() }
        guard enabled else { return false }
        guard let context, failure != .unavailable else { return fail(.unavailable) }
        guard Self.isPersistable(sample) else { return fail(.invalidSample) }
        do {
            let id = sample.observationID.uuidString
            if let existing = try observation(id, context: context) {
                guard existing.sample == sample else { return fail(.identityConflict) }
                return true
            }
            let raw = try LocationObservation(sample: sample)
            guard recordCount < maximumRecords,
                  raw.payload.count <= maximumPayloadBytes - payloadBytes else { return fail(.capacity) }
            let fingerprint = try Self.fingerprint(configuration)
            context.insert(raw)
            context.insert(LocationProcessingDecision(observationID: id, timestamp: sample.timestamp,
                                                       configurationFingerprint: fingerprint))
            let ledger: ObservationCapacityLedger
            if let existing = try context.fetch(FetchDescriptor<ObservationCapacityLedger>()).first {
                ledger = existing
            } else { ledger = ObservationCapacityLedger(); context.insert(ledger) }
            ledger.recordCount = recordCount + 1
            ledger.payloadBytes = payloadBytes + raw.payload.count
            try context.save()
            recordCount += 1; payloadBytes += raw.payload.count
            failure = nil
            commit()
            refreshContext()
            return true
        } catch {
            context.rollback()
            return fail(.writeFailed)
        }
    }

    func record(_ output: LocationPipelineOutput, for sample: RawLocationSample) {
        operationLock.lock(); defer { operationLock.unlock() }
        guard recordCount > 0, let context else { return }
        do {
            if let decision = try decision(sample.observationID.uuidString, context: context),
               decision.dispositionRaw == ObservationDisposition.pending.rawValue {
                if let reason = output.trackQualityRejection {
                    decision.dispositionRaw = ObservationDisposition.excluded.rawValue
                    decision.reason = "quality:\(reason.rawValue)"
                } else if case .reject(let reason) = output.realtimeDecision {
                    decision.dispositionRaw = ObservationDisposition.excluded.rawValue
                    decision.reason = "realtime:\(reason.rawValue)"
                } else {
                    decision.reason = "awaitingWindow"
                }
                decision.segmentBreakReasonRaw = output.segmentBreakReason?.rawValue
                decision.processedAt = Date()
            }
            for removal in output.postFilterOutput?.removedCandidates ?? [] {
                if let decision = try decision(removal.candidateID.uuidString, context: context),
                   decision.dispositionRaw == ObservationDisposition.pending.rawValue {
                    decision.dispositionRaw = ObservationDisposition.excluded.rawValue
                    decision.reason = "window:\(removal.reason.rawValue)"
                    decision.processedAt = Date()
                }
            }
            try finalize(output.finalizedTrackPoints, context: context)
            try saveIfChanged(context)
        } catch { context.rollback(); failure = .writeFailed }
    }

    func recordFinalized(_ points: [FinalizedTrackPoint]) {
        operationLock.lock(); defer { operationLock.unlock() }
        guard let context, !points.isEmpty, recordCount > 0 else { return }
        do {
            try finalize(points, context: context)
            try saveIfChanged(context)
        } catch { context.rollback(); failure = .writeFailed }
    }

    func recordSkipped(_ sample: RawLocationSample, reason: String) {
        operationLock.lock(); defer { operationLock.unlock() }
        guard recordCount > 0, let context else { return }
        do {
            if let decision = try decision(sample.observationID.uuidString, context: context),
               decision.dispositionRaw == ObservationDisposition.pending.rawValue {
                decision.dispositionRaw = ObservationDisposition.excluded.rawValue
                decision.reason = reason; decision.processedAt = Date()
            }
            try saveIfChanged(context)
        } catch { context.rollback(); failure = .writeFailed }
    }

    func didReset() {
        operationLock.lock(); defer { operationLock.unlock() }
        recordCount = 0; payloadBytes = 0; failure = nil; failedCaptureCount = 0
        setEnabled(false)
        refreshContext()
    }

    func refreshDecisions(in publishedContainer: ModelContainer) {
        operationLock.lock(); defer { operationLock.unlock() }
        guard container === publishedContainer else { return }
        refreshContext()
    }

    nonisolated static func isPersistable(_ sample: RawLocationSample) -> Bool {
        GeoMath.isValid(latitude: sample.latitude, longitude: sample.longitude)
            && [sample.timestamp.timeIntervalSince1970, sample.altitude,
                sample.horizontalAccuracy, sample.verticalAccuracy, sample.speed, sample.course]
                .allSatisfy(\.isFinite)
            && (sample.receivedAt?.timeIntervalSince1970.isFinite ?? true)
    }

    nonisolated static func fingerprint(_ configuration: LocationFilterConfiguration) throws -> String {
        let encoder = JSONEncoder()
        guard var object = try JSONSerialization.jsonObject(with: encoder.encode(configuration)) as? [String: Any]
        else { throw CocoaError(.coderInvalidValue) }
        var profiles: [String: Any] = [:]
        for (source, profile) in configuration.segmentGapProfiles {
            profiles[source.rawValue] = try JSONSerialization.jsonObject(with: encoder.encode(profile))
        }
        object["segmentGapProfiles"] = profiles
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func observation(_ id: String, context: ModelContext) throws -> LocationObservation? {
        var request = FetchDescriptor<LocationObservation>(predicate: #Predicate { $0.observationID == id })
        request.fetchLimit = 1
        return try context.fetch(request).first
    }
    private func decision(_ id: String, context: ModelContext) throws -> LocationProcessingDecision? {
        var request = FetchDescriptor<LocationProcessingDecision>(predicate: #Predicate { $0.observationID == id })
        request.fetchLimit = 1
        return try context.fetch(request).first
    }
    private func finalize(_ points: [FinalizedTrackPoint], context: ModelContext) throws {
        for point in points {
            if let decision = try decision(point.candidateID.uuidString, context: context),
               decision.dispositionRaw == ObservationDisposition.pending.rawValue {
                decision.dispositionRaw = ObservationDisposition.accepted.rawValue
                decision.reason = "finalized"
                decision.confidence = point.finalConfidence
                decision.processedAt = Date()
            }
        }
    }
    private func saveIfChanged(_ context: ModelContext) throws {
        guard context.hasChanges else { return }
        try context.save(); commit()
        refreshContext()
    }
    private func refreshContext() {
        guard let container else { return }
        context = ModelContext(container); context?.autosaveEnabled = false
    }
    private func commit() {
        DataRevisionStore.commit(.evidence, reason: "ObservationEvidenceStore", invalidatesDisplay: false)
    }
    private func fail(_ error: Failure) -> Bool {
        failure = error; failedCaptureCount += 1
        return false
    }
}
