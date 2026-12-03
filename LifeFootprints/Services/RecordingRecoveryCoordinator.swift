import Foundation
import SQLite3

/// Serial utility executor owns journal and filtering state. A durable outbox
/// bridges two databases; SwiftData's receipt makes a repeated offer idempotent.
final class RecordingRecoveryCoordinator: @unchecked Sendable {
    struct Progress: Sendable {
        let revision: UInt64
        let pendingCount: Int
        let motion: MotionState?
        let error: String?
        let health: RecordingHealthSnapshot
    }
    private let queue = DispatchQueue(label: "Trace.recording-recovery", qos: .utility)
    private let queueIdentity = DispatchSpecificKey<Bool>()
    private let factory: @Sendable () throws -> LocationJournal
    private let writer: TrackPointBatchWriter
    private let diagnostics: RecordingDiagnostics?
    private var receiptTraces: [UUID: RecordingDiagnosticBatch] = [:]
    private var receiptTraceOrder: [UUID] = []
    private let observerLock = NSLock()
    private let admissionLock = NSLock()
    private var reservedSamples = 0
    private var observer: (@Sendable (Progress) -> Void)?
    private var journal: LocationJournal?
    private var checkpoint: RecordingCheckpoint?
    private var recovered = false
    private var handedKeys = Set<String>()
    private var retry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 2
    private var tailTimer: DispatchWorkItem?
    private var tailGeneration: UInt64 = 0
    private var retryGeneration: UInt64 = 0
    private var inbound: [[RecordingEnvelope]] = []
    private var revision: UInt64 = 0
    private var lastError: String?
    private var health = RecordingHealthSnapshot()
    private var materializationFailed = false
    private var successfulCommits = 0
    private var durationWindowEndPending = false
    private var pendingLease: BackgroundExecutionLease?
    private var pendingLeaseDeadline: TimeInterval?
    let runID: UUID

    init(writer: TrackPointBatchWriter, runID: UUID = UUID(), diagnostics: RecordingDiagnostics? = nil,
         journal: @escaping @Sendable () throws -> LocationJournal) {
        self.writer = writer
        self.diagnostics = diagnostics
        self.runID = runID
        self.factory = journal
        queue.setSpecific(key: queueIdentity, value: true)
        writer.setCommitObserver { [weak self] drafts in self?.acknowledge(drafts) }
        writer.setFailureObserver { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard (try? self.store().state().resetPending) != true else { return }
                self.materializationFailed = true
                self.failed(NSError(domain: "RecordingMaterialization", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "轨迹保存失败，待保存数据已保留，正在重试"]))
            }
        }
    }

    deinit {
        if let lease = pendingLease { Task { @MainActor in lease.end() } }
    }

    func setProgressObserver(_ observer: @escaping @Sendable (Progress) -> Void) {
        observerLock.withLock { self.observer = observer }
    }

    func start() {
        queue.async { [self] in
            do { try recoverOnQueue() } catch { failed(error) }
        }
    }

    struct IntakeResult: Sendable {
        let durableSamples: Int
        let queuedSamples: Int
        let refusedSamples: Int
    }

    @discardableResult
    func ingest(_ samples: [RawLocationSample], receivedAt: Date = Date(),
                receivedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                configuration: LocationFilterConfiguration = .init(),
                lease: BackgroundExecutionLease? = nil,
                eventKind: RecordingEventKind? = nil,
                diagnosticBatch: RecordingDiagnosticBatch? = nil) -> IntakeResult {
        guard !samples.isEmpty else {
            if let lease { Task { @MainActor in lease.end() } }
            return .init(durableSamples: 0, queuedSamples: 0, refusedSamples: 0)
        }
        let admitted = admissionLock.withLock { () -> Bool in
            guard reservedSamples + samples.count <= 256 else { return false }
            reservedSamples += samples.count
            return true
        }
        guard admitted else {
            if let diagnosticBatch {
                diagnostics?.record("overflowReceipt", batchID: diagnosticBatch.id,
                                    values: ["count": Double(samples.count)])
            }
            // Apply backpressure only on overflow: commit bounded raw chunks
            // before returning, rather than discard an OS-delivered batch.
            let receive = {
                if let diagnosticBatch {
                    self.diagnostics?.record("overflowQueueEntered", batchID: diagnosticBatch.id,
                        values: ["queueDelaySeconds": max(0, ProcessInfo.processInfo.systemUptime - receivedUptime)])
                }
                let result = self.receiveOverflow(samples, receivedAt: receivedAt,
                    receivedUptime: receivedUptime, configuration: configuration,
                    lease: lease, eventKind: eventKind)
                if let diagnosticBatch {
                    self.diagnostics?.record("overflowCompleted", batchID: diagnosticBatch.id,
                        values: ["durableCount": Double(result.durableSamples),
                            "queuedCount": Double(result.queuedSamples), "refusedCount": Double(result.refusedSamples),
                            "callbackToOverflowSeconds": max(0, ProcessInfo.processInfo.systemUptime - receivedUptime)])
                }
                return result
            }
            if DispatchQueue.getSpecific(key: queueIdentity) == true { return receive() }
            return queue.sync(execute: receive)
        }
        let envelopes = samples.map {
            RecordingEnvelope(sample: $0, receivedAt: receivedAt, receivedUptime: receivedUptime,
                              runID: runID, configuration: configuration, eventKind: eventKind)
        }
        queue.async { [self] in
            if let diagnosticBatch {
                diagnostics?.record("recordingQueueEntered", batchID: diagnosticBatch.id,
                    values: ["queueDelaySeconds": max(0, ProcessInfo.processInfo.systemUptime - receivedUptime)])
                for envelope in envelopes {
                    guard let id = envelope.sample.sampleID else { continue }
                    receiptTraces[id] = diagnosticBatch; receiptTraceOrder.append(id)
                }
                while receiptTraceOrder.count > 1024 {
                    receiptTraces.removeValue(forKey: receiptTraceOrder.removeFirst())
                }
            }
            inbound.append(envelopes.sorted { $0.sample.timestamp < $1.sample.timestamp })
            health.queueHighWater = max(health.queueHighWater, inbound.reduce(0) { $0 + $1.count })
            do {
                try recoverOnQueue(); try admitOnQueue()
                retainReceiptLease(lease)
            } catch { endLease(lease); failed(error) }
        }
        return .init(durableSamples: 0, queuedSamples: samples.count, refusedSamples: 0)
    }

    /// Caller-owned input is retained only for this synchronous receipt. Encoding
    /// and FULL/WAL transactions are capped at 128; expensive filtering stays async.
    private func receiveOverflow(_ samples: [RawLocationSample], receivedAt: Date,
                                 receivedUptime: TimeInterval, configuration: LocationFilterConfiguration,
                                 lease: BackgroundExecutionLease?, eventKind: RecordingEventKind?) -> IntakeResult {
        let order = samples.indices.sorted { samples[$0].timestamp < samples[$1].timestamp }
        var committed = 0
        func envelopes(_ indices: ArraySlice<Int>) -> [RecordingEnvelope] {
            indices.map { RecordingEnvelope(sample: samples[$0], receivedAt: receivedAt,
                receivedUptime: receivedUptime, runID: runID,
                configuration: configuration, eventKind: eventKind) }
        }
        do {
            let state = try store().state()
            guard !state.resetPending else { throw LocationJournal.Failure.resetPending }
            if !recovered || lastError != nil { try store().prune(before: Date().addingTimeInterval(-7 * 86_400)) }
            // Earlier failed receipts retain priority and release their budget
            // only after the raw transaction succeeds.
            while !inbound.isEmpty {
                let batch = inbound[0]
                let inserted = try store().append(batch, epoch: state.epoch)
                registerRawReceipt(inserted: inserted, batch: batch)
                inbound.removeFirst(); releaseAdmission(batch.count)
            }
            while committed < order.count {
                let end = min(order.count, committed + 128)
                let batch = envelopes(order[committed..<end])
                let inserted = try store().append(batch, epoch: state.epoch)
                registerRawReceipt(inserted: inserted, batch: batch)
                committed = end
            }
            queue.async { [self] in
                do { try recoverOnQueue(); try admitOnQueue(); retainReceiptLease(lease) }
                catch { endLease(lease); failed(error) }
            }
            return .init(durableSamples: committed, queuedSamples: 0, refusedSamples: 0)
        } catch {
            // A genuinely unavailable/full store still has a finite retry buffer.
            // Report any remainder explicitly; never claim it was committed.
            let retained = admissionLock.withLock { () -> Int in
                let count = min(order.count - committed, max(0, 256 - reservedSamples))
                reservedSamples += count
                return count
            }
            if retained > 0 {
                inbound.append(envelopes(order[committed..<(committed + retained)]))
                health.queueHighWater = max(health.queueHighWater, inbound.reduce(0) { $0 + $1.count })
            }
            endLease(lease)
            let refused = order.count - committed - retained
            if refused > 0 {
                failed(NSError(domain: "RecordingAdmission", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "原始收件暂存已满，\(refused)个样本尚未接收"]))
            } else { failed(error) }
            return .init(durableSamples: committed, queuedSamples: retained, refusedSamples: refused)
        }
    }

    private func registerRawReceipt(inserted: Int, batch: [RecordingEnvelope]) {
        health.rawCommitted += inserted
        health.duplicateMeasurements += batch.count - inserted
        health.lastReceiptAt = Date()
        if let receipt = batch.first?.receivedUptime {
            health.callbackToCommitMilliseconds = max(0, (ProcessInfo.processInfo.systemUptime - receipt) * 1_000)
        }
        if let trace = batch.compactMap({ $0.sample.sampleID.flatMap { receiptTraces[$0] } }).first {
            diagnostics?.record("rawCommitted", batchID: trace.id,
                values: ["receivedCount": Double(batch.count), "insertedCount": Double(inserted),
                    "callbackToRawSeconds": max(0, ProcessInfo.processInfo.systemUptime - trace.receivedUptime)])
        }
    }

    private func endLease(_ lease: BackgroundExecutionLease?) {
        if let lease { Task { @MainActor in lease.end() } }
    }

    private func releasePendingLease() {
        endLease(pendingLease)
        pendingLease = nil; pendingLeaseDeadline = nil
    }

    private func releaseSettledLease() {
        guard pendingLease != nil else { return }
        let deadline = checkpoint?.pipeline.pendingTrackDeadline(configuration: checkpoint?.configuration ?? .init())
        if deadline != pendingLeaseDeadline { releasePendingLease() }
    }

    private func retainReceiptLease(_ lease: BackgroundExecutionLease?) {
        releaseSettledLease()
        guard let lease, let checkpoint,
              let deadline = checkpoint.pipeline.pendingTrackDeadline(configuration: checkpoint.configuration),
              deadline > ProcessInfo.processInfo.systemUptime else { endLease(lease); return }
        guard pendingLease == nil else { endLease(lease); return }
        pendingLease = lease; pendingLeaseDeadline = deadline
    }

    private func releaseAdmission(_ count: Int) {
        admissionLock.withLock { reservedSamples = max(0, reservedSamples - count) }
    }

    func recordEvent(_ kind: RecordingEventKind, detail: Int? = nil) {
        let event = RecordingLifecycleEvent(kind: kind, detail: detail)
        queue.async { [self] in
            // Explicit enable starts a fresh window too: a prior disable may
            // have happened while storage was blocked in a terminated process.
            let changesWindow = kind == .recordingDisabled || kind == .recordingEnabled
            if changesWindow { durationWindowEndPending = true }
            do {
                try recoverOnQueue()
                guard let durableState = self.checkpoint else { throw LocationJournal.Failure.staleEpoch }
                var next = try RecordingCodec.decode(RecordingCheckpoint.self,
                    from: RecordingCodec.encode(durableState))
                if changesWindow || durationWindowEndPending { next.durations?.endWindow() }
                try store().recordLifecycle(event, checkpoint: next)
                self.checkpoint = next
                durationWindowEndPending = false
                publish(motion: nil, error: nil)
            }
            catch { failed(error) }
        }
    }

    func recover() async throws { try await perform { try self.recoverOnQueue() } }

    func healthSnapshot() async throws -> RecordingHealthSnapshot {
        try await perform {
            self.health.durations = self.checkpoint?.durations?.summary
            return self.health
        }
    }

    func resetIsPending() async throws -> Bool {
        try await perform { try self.store().state().resetPending }
    }

    func beginReset() async throws {
        try await perform {
            _ = try self.store().beginReset()
            self.retryGeneration &+= 1
            self.retry?.cancel(); self.retry = nil
            self.tailGeneration &+= 1
            self.tailTimer?.cancel(); self.tailTimer = nil
            self.releaseAdmission(self.inbound.reduce(0) { $0 + $1.count })
            self.inbound.removeAll()
            self.receiptTraces.removeAll(); self.receiptTraceOrder.removeAll()
            self.health = .init()
            self.durationWindowEndPending = false
            self.releasePendingLease()
            self.materializationFailed = false
            self.handedKeys.removeAll()
            self.checkpoint = nil
            self.recovered = false
            self.publish(motion: nil, error: nil)
        }
        await writer.discardPendingAndWait()
    }

    func finishReset() async throws {
        try await perform {
            try self.store().finishReset()
            self.checkpoint = nil
            self.recovered = false
            try self.recoverOnQueue()
        }
    }

    /// Close a live window without discarding received samples. A real restart
    /// resets track context; a plain lifecycle flush preserves its continuity.
    func flush(reason: TrackSegmentBreakReason? = nil) {
        queue.async { [self] in
            do {
                try recoverOnQueue()
                try admitOnQueue()
                try settleTail(reason: reason)
                try offerDrafts()
            } catch { failed(error) }
        }
    }

    private func store() throws -> LocationJournal {
        if let journal { return journal }
        let created = try factory()
        journal = created
        return created
    }

    private func recoverOnQueue() throws {
        let state = try store().state()
        guard !state.resetPending else { throw LocationJournal.Failure.resetPending }
        if checkpoint?.epoch != state.epoch {
            recovered = false
            if let data = state.checkpoint {
                let restored = try RecordingCodec.decode(RecordingCheckpoint.self, from: data)
                guard restored.version == 1, (1...2).contains(restored.algorithmVersion),
                      restored.epoch == state.epoch else { throw LocationJournal.Failure.unsupportedVersion }
                checkpoint = restored
            } else { checkpoint = RecordingCheckpoint(epoch: state.epoch) }
        }
        // Reclaim only acknowledged history before replay/admission needs new
        // pages. A full database must not prevent its own eligible cleanup.
        if !recovered || lastError != nil {
            try store().prune(before: Date().addingTimeInterval(-7 * 86_400))
        }
        try drainRaw()
        if durationWindowEndPending, let durableState = checkpoint {
            var next = try RecordingCodec.decode(RecordingCheckpoint.self,
                from: RecordingCodec.encode(durableState))
            next.durations?.endWindow()
            try store().checkpoint(next, drafts: [], decisions: [:])
            self.checkpoint = next
            durationWindowEndPending = false
        }
        if !recovered {
            // Finish historical tails under their original session before new
            // live samples. Old monotonic times cannot become a new timer.
            if checkpoint?.runID != nil, checkpoint?.runID != runID {
                try settleTail(reason: .locationRestart)
            }
            recovered = true
        }
        try offerDrafts()
        scheduleTail()
        lastError = nil
        if !materializationFailed { health.storageIssue = nil }
        publish(motion: nil, error: nil)
    }

    private func admitOnQueue() throws {
        while !inbound.isEmpty {
            guard let epoch = checkpoint?.epoch else { throw LocationJournal.Failure.staleEpoch }
            let batch = inbound[0]
            let inserted = try store().append(batch, epoch: epoch)
            registerRawReceipt(inserted: inserted, batch: batch)
            inbound.removeFirst()
            releaseAdmission(batch.count)
            try drainRaw()
        }
        try offerDrafts()
        scheduleTail()
    }

    private func drainRaw() throws {
        guard let checkpoint else { return }
        var cursor = checkpoint.lastSequence
        while true {
            let records = try store().pendingRaw(after: cursor, epoch: checkpoint.epoch)
            if records.isEmpty { return }
            // Decode a deep copy: CoreLocationPipeline contains a reference
            // window. A failed checkpoint commit must not mutate durable state.
            var next = try RecordingCodec.decode(RecordingCheckpoint.self,
                from: RecordingCodec.encode(self.checkpoint!))
            var drafts: [FootprintDraft] = []
            var decisions: [UUID: String] = [:]
            var motion: MotionState?
            let cutoff = try store().state().resetCutoff
            for record in records {
                let envelope = record.envelope
                let sample = envelope.sample
                let id = sample.sampleID!
                if cutoff.map({ sample.timestamp < $0 }) == true {
                    decisions[id] = "rejected:beforeDataReset"
                    next.lastSequence = record.sequence
                    continue
                }
                let wallJump = next.lastReceivedAt.map { previous in
                    let wallElapsed = envelope.receivedAt.timeIntervalSince(previous)
                    let monotonicElapsed = envelope.receivedUptime - (next.lastReceivedUptime ?? envelope.receivedUptime)
                    return next.runID == envelope.runID && monotonicElapsed >= 0 && wallElapsed - monotonicElapsed < -5
                } ?? false
                if wallJump {
                    let tail = next.pipeline.flushTrack()
                    appendFinalized(tail, state: &next, drafts: &drafts, decisions: &decisions)
                    next.pipeline.resetTrackState(); next.recorder.beginNewSegment(.locationRestart)
                    next.lastLiveTimestamp = nil
                }
                let historical = next.lastLiveTimestamp.map { sample.timestamp <= $0 } ?? false
                if envelope.configuration.algorithmVersion == 2, sample.source != .standard || historical {
                    var gate = LocationQualityGate()
                    let maximumAge = sample.source == .visit ? 7 * 86_400.0 : envelope.configuration.maximumTrackAge
                    switch gate.evaluate(sample, now: envelope.receivedAt,
                        maximumAccuracy: envelope.configuration.trackMaxAccuracy,
                        maximumAge: maximumAge, futureTolerance: envelope.configuration.futureTimestampTolerance) {
                    case .reject(let rejection): decisions[id] = "rejected:event:\(rejection.rawValue)"
                    case .accept:
                        var draft = FootprintDraft(latitude: sample.latitude, longitude: sample.longitude,
                            timestamp: sample.timestamp, source: "gps", trajectoryID: "event:\(id)",
                            sessionID: "event:\(id)", segmentID: "event:\(id):isolated",
                            altitude: sample.altitude.isFinite ? sample.altitude : nil,
                            horizontalAccuracy: sample.horizontalAccuracy,
                            sourceCoordinateSystem: .wgs84)
                        draft.recordingReceiptKey = "\(next.epoch)/\(id)/v2"
                        draft.recordingQualityRaw = RecordingPointQuality.event.rawValue
                        draft.recordingConfidence = max(0, 1 - sample.horizontalAccuracy / 100)
                        draft.systemSpeed = sample.systemSpeed.isFinite && sample.systemSpeed >= 0 ? sample.systemSpeed : nil
                        draft.locationSourceRaw = sample.source.rawValue
                        drafts.append(draft); decisions[id] = historical ? "accepted:lateHistorical" : "accepted:event"
                    }
                    next.lastSequence = record.sequence
                    continue
                }
                if let previous = next.runID, previous != envelope.runID {
                    let historicalTail = next.pipeline.flushTrack()
                    appendFinalized(historicalTail, state: &next,
                                    drafts: &drafts, decisions: &decisions)
                    next.pipeline.resetTrackState()
                    next.recorder.markLocationRestart()
                }
                if next.configuration.algorithmVersion != envelope.configuration.algorithmVersion {
                    let tail = next.pipeline.flushTrack()
                    appendFinalized(tail, state: &next, drafts: &drafts, decisions: &decisions)
                    next.pipeline.resetTrackState(); next.recorder.beginNewSegment(.sourceBoundary)
                }
                next.runID = envelope.runID
                next.configuration = envelope.configuration
                next.algorithmVersion = envelope.configuration.algorithmVersion ?? 1
                next.lastReceivedAt = envelope.receivedAt
                next.lastReceivedUptime = envelope.receivedUptime
                if cutoff.map({ envelope.sample.timestamp < $0 }) == true {
                    decisions[id] = "rejected:beforeDataReset"
                } else {
                    let output = next.pipeline.process(envelope.sample, now: envelope.receivedAt,
                        wantsDisplay: false, wantsTrack: true, configuration: envelope.configuration,
                        receivedAtUptime: envelope.receivedUptime)
                    if sample.source == .standard {
                        var durations = next.durations ?? RecordingDurationAccumulator()
                        durations.observe(envelope, realtimeDecision: output.realtimeDecision)
                        next.durations = durations
                    }
                    motion = output.motion?.state
                    health.latestAccuracy = sample.horizontalAccuracy
                    if case .candidate(let candidate)? = output.realtimeDecision {
                        health.latestDerivedSpeed = candidate.derivedSpeed
                    } else if case .newSegmentCandidate(let candidate, _)? = output.realtimeDecision {
                        health.latestDerivedSpeed = candidate.derivedSpeed
                    }
                    if output.trackQualityRejection == nil { next.lastLiveTimestamp = sample.timestamp }
                    if let reject = output.trackQualityRejection {
                        decisions[id] = "rejected:quality:\(reject.rawValue)"
                    } else if case .reject(let reject) = output.realtimeDecision {
                        decisions[id] = "rejected:realtime:\(reject.rawValue)"
                    } else { decisions[id] = "pending" }
                    appendFinalized(output.finalizedTrackPoints, state: &next,
                                    drafts: &drafts, decisions: &decisions)
                    for removed in output.postFilterOutput?.removedCandidates ?? [] {
                        decisions[removed.candidateID] = "rejected:post:\(removed.reason.rawValue)"
                    }
                    if let reason = output.segmentBreakReason { next.recorder.beginNewSegment(reason) }
                }
                next.lastSequence = record.sequence
            }
            try store().checkpoint(next, drafts: drafts, decisions: decisions)
            self.checkpoint = next
            releaseSettledLease()
            cursor = next.lastSequence
            successfulCommits += 1
            health.replayed += records.filter { $0.envelope.runID != runID }.count
            if successfulCommits.isMultiple(of: 128) {
                try store().prune(before: Date().addingTimeInterval(-7 * 86_400))
            }
            publish(motion: motion, error: nil)
        }
    }

    private func appendFinalized(_ points: [FinalizedTrackPoint], state: inout RecordingCheckpoint,
                                 drafts: inout [FootprintDraft], decisions: inout [UUID: String]) {
        for point in points {
            drafts.append(state.draft(for: point))
            decisions[point.candidateID] = "accepted"
        }
    }

    private func settleTail(reason: TrackSegmentBreakReason? = nil) throws {
        guard let checkpoint else { return }
        var next = try RecordingCodec.decode(RecordingCheckpoint.self,
                                              from: RecordingCodec.encode(checkpoint))
        var drafts: [FootprintDraft] = []
        var decisions: [UUID: String] = [:]
        let points = next.pipeline.flushTrack()
        appendFinalized(points, state: &next, drafts: &drafts, decisions: &decisions)
        if let reason {
            next.pipeline.resetTrackState()
            next.recorder.beginNewSegment(reason)
            next.durations?.interrupt()
        }
        next.runID = runID
        try store().checkpoint(next, drafts: drafts, decisions: decisions)
        self.checkpoint = next
        releasePendingLease()
        tailGeneration &+= 1
        tailTimer?.cancel(); tailTimer = nil
        publish(motion: nil, error: nil)
    }

    private func offerDrafts() throws {
        for draft in try store().pendingDrafts() {
            guard let key = draft.recordingReceiptKey, handedKeys.insert(key).inserted else { continue }
            writer.append(draft)
        }
        if !handedKeys.isEmpty { writer.flush(reason: "durable-outbox") }
    }

    private func acknowledge(_ drafts: [FootprintDraft]) {
        let keys = drafts.compactMap(\.recordingReceiptKey)
        guard !keys.isEmpty else { return }
        queue.async { [self] in
            do {
                let state = try store().state()
                guard !state.resetPending, keys.allSatisfy({ $0.hasPrefix(state.epoch.uuidString + "/") }) else {
                    handedKeys.subtract(keys); return
                }
                try store().acknowledge(keys)
                materializationFailed = false
                health.storageIssue = nil
                health.materialized += keys.count
                health.lastSavedAt = Date()
                var acknowledged: [String: (RecordingDiagnosticBatch, Int)] = [:]
                for key in keys {
                    let parts = key.split(separator: "/")
                    guard parts.count >= 2, let id = UUID(uuidString: String(parts[1])),
                          let trace = receiptTraces.removeValue(forKey: id) else { continue }
                    let count = acknowledged[trace.id]?.1 ?? 0
                    acknowledged[trace.id] = (trace, count + 1)
                }
                for (batchID, entry) in acknowledged {
                    let trajectoryRevision = DataRevisionStore.snapshot().trajectory
                    diagnostics?.record("modelAcknowledged", batchID: batchID,
                        values: ["count": Double(entry.1), "callbackToModelSeconds":
                            max(0, ProcessInfo.processInfo.systemUptime - entry.0.receivedUptime),
                            "trajectoryRevision": Double(trajectoryRevision)])
                }
                handedKeys.subtract(keys)
                try offerDrafts()
                publish(motion: nil, error: nil)
            } catch {
                handedKeys.subtract(keys)
                failed(error)
            }
        }
    }

    private func scheduleTail() {
        tailGeneration &+= 1
        tailTimer?.cancel(); tailTimer = nil
        guard let checkpoint, checkpoint.runID == runID,
              let deadline = checkpoint.pipeline.pendingTrackDeadline(configuration: checkpoint.configuration)
        else { return }
        let generation = tailGeneration
        let scheduled = DispatchWorkItem { [weak self] in
            guard let self, self.tailGeneration == generation else { return }
            do {
                try self.settleTail()
                try self.offerDrafts()
            } catch { self.failed(error) }
        }
        tailTimer = scheduled
        queue.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime),
                         execute: scheduled)
    }

    private func failed(_ error: Error) {
        lastError = String(describing: error)
        switch error {
        case LocationJournal.Failure.sqlite(let code, _):
            health.storageIssue = code == SQLITE_FULL ? .diskFull : .database
        case LocationJournal.Failure.resetPending: health.storageIssue = .resetPending
        default:
            let ns = error as NSError
            health.storageIssue = ns.domain == "RecordingAdmission" ? .queueFull
                : (ns.domain == NSCocoaErrorDomain && [257, 513].contains(ns.code) ? .protectedData : .database)
        }
        appLog.error("[Recording.Storage] \(self.lastError ?? "unknown")")
        publish(motion: nil, error: lastError)
        if case LocationJournal.Failure.resetPending = error {
            releaseAdmission(inbound.reduce(0) { $0 + $1.count })
            inbound.removeAll()
            return
        }
        guard retry == nil else { return }
        let generation = retryGeneration
        let scheduled = DispatchWorkItem { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            self.retry = nil
            self.health.recoveryAttempts += 1
            do {
                try self.recoverOnQueue()
                try self.admitOnQueue()
                self.retryDelay = 2
            } catch { self.failed(error) }
        }
        retry = scheduled
        queue.asyncAfter(deadline: .now() + retryDelay, execute: scheduled)
        retryDelay = min(60, retryDelay * 2)
    }

    private func publish(motion: MotionState?, error: String?) {
        revision &+= 1
        health.pendingWindow = checkpoint?.pipeline.pendingTrackPointCount ?? 0
        health.durations = checkpoint?.durations?.summary
        health.pendingWrites = (try? journal?.pendingDraftCount()) ?? 0
        let progress = Progress(revision: revision,
            pendingCount: health.pendingWindow, motion: motion, error: error, health: health)
        observerLock.withLock { observer }?(progress)
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }
}

enum RecordingServices {
    static let coordinator: RecordingRecoveryCoordinator? = {
        #if DEBUG
        // UI fixtures must not replay a durable user-store journal into their
        // isolated in-memory model container.
        if ProcessInfo.processInfo.environment["FP_UI_TEST"] == "1" { return nil }
        #endif
        return RecordingRecoveryCoordinator(writer: .shared, runID: RecordingDiagnostics.shared.runIdentifier,
                                             diagnostics: .shared) {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                      in: .userDomainMask)[0]
                .appendingPathComponent("Recording", isDirectory: true)
            return try LocationJournal(url: directory.appendingPathComponent("location-journal-v1.sqlite"))
        }
    }()
}
