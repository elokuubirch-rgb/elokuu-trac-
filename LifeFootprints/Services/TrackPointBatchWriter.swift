import Foundation
import SwiftData

/// Serial, bounded batches with an oldest-point deadline, autonomous retry and
/// a local write-ahead spool for crash recovery.
final class TrackPointBatchWriter: @unchecked Sendable {
    static let shared = TrackPointBatchWriter(spool: .shared)
    typealias Persistence = @Sendable ([FootprintDraft], ModelContainer) async -> Bool
    private typealias Work = (batch: TrackBatchBuffer.Batch, container: ModelContainer)

    private let lock = NSLock()
    private let persist: Persistence
    private let spool: PersistentTrackSpool?
    private var buffer = TrackBatchBuffer()
    private var container: ModelContainer?
    private var timer: DispatchWorkItem?
    private var timerGeneration: UInt64 = 0
    private var resetWaiters: [CheckedContinuation<Bool, Never>] = []
    private var lastPersistenceFailure: String?

    // Internal injection keeps tests off the shared writer and real user stores.
    init(spool: PersistentTrackSpool? = nil,
         persist: @escaping Persistence = { drafts, container in
        await FootprintStore.persistTrackBatch(drafts, container: container)
    }) {
        self.spool = spool
        self.persist = persist
    }

    func configure(container: ModelContainer,
                   configuration: LocationFilterConfiguration = .init(),
                   retryInitialDelay: TimeInterval = 2,
                   retryMaximumDelay: TimeInterval = 60) {
        let work = lock.withLock {
            self.container = container
            buffer.configuration = .init(
                batchSize: configuration.batchSize,
                maximumWait: configuration.batchMaxDuration,
                retryInitialDelay: retryInitialDelay,
                retryMaximumDelay: retryMaximumDelay)
            if buffer.pendingCount == 0, buffer.inFlight == nil {
                for draft in spool?.pending ?? [] {
                    buffer.append(draft, at: ProcessInfo.processInfo.systemUptime)
                }
                if !(spool?.pending.isEmpty ?? true) { buffer.requestFlush() }
            }
            return prepareWorkLocked()
        }
        start(work, reason: "configure")
    }

    @discardableResult
    func append(_ draft: FootprintDraft) -> Bool {
        var accepted = false
        let work: Work? = lock.withLock {
            guard !buffer.isResetting else { return nil }
            guard buffer.pendingCount < 50_000 else { lastPersistenceFailure = "journalFull"; return nil }
            var journaled = draft
            if let spool {
                guard let saved = spool.enqueue(draft) else {
                    appLog.error("[TrackSpool] 无法接收新点，请检查记录保存状态")
                    return nil
                }
                journaled = saved
            }
            accepted = buffer.append(journaled, at: ProcessInfo.processInfo.systemUptime)
            return prepareWorkLocked()
        }
        start(work, reason: "count")
        return accepted
    }

    func flush(reason: String) {
        let work = lock.withLock {
            buffer.requestFlush()
            return prepareWorkLocked()
        }
        start(work, reason: reason)
    }

    func discardPending() {
        lock.withLock {
            if spool?.removeAll() == false {
                appLog.error("[TrackSpool] 清除暂存失败")
                return
            }
            buffer.discardPending()
            cancelTimerLocked()
        }
    }

    /// Reject new points during the barrier; stale failures cannot resurrect points.
    /// Reserving work and starting the reset share a lock, closing the old enter race.
    @discardableResult
    func discardPendingAndWait() async -> Bool {
        await withCheckedContinuation { continuation in
            let immediate: Bool? = lock.withLock {
                guard spool?.removeAll() != false else { return false }
                buffer.beginReset()
                cancelTimerLocked()
                if buffer.finishResetIfIdle() { return true }
                resetWaiters.append(continuation)
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    private func cancelTimerLocked() {
        timer?.cancel()
        timer = nil
        timerGeneration &+= 1
    }

    /// Called only under lock. Reserve before launching any asynchronous work.
    private func prepareWorkLocked() -> Work? {
        cancelTimerLocked()
        guard let container else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if let batch = buffer.beginBatch(at: now) { return (batch, container) }
        guard let deadline = buffer.nextAttemptTime else { return nil }
        let generation = timerGeneration
        let scheduled = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let work = self.lock.withLock { () -> Work? in
                guard generation == self.timerGeneration else { return nil }
                return self.prepareWorkLocked()
            }
            self.start(work, reason: "deadline/retry")
        }
        timer = scheduled
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + max(0, deadline - now), execute: scheduled)
        return nil
    }

    private func start(_ work: Work?, reason: String) {
        guard let work else { return }
        // Strong ownership lasts until completion so reset waiters always resume.
        Task.detached(priority: .utility) { [self] in
            let saved = await persist(work.batch.drafts, work.container)
            let completion = lock.withLock { () -> (Work?, [CheckedContinuation<Bool, Never>], Int) in
                var consumed = saved
                lastPersistenceFailure = saved ? nil : "databaseWriteFailed"
                if saved, !buffer.isResetting, self.spool?.acknowledge(work.batch.drafts) == false {
                    appLog.error("[TrackSpool] 数据库已保存，但暂存确认失败；下次恢复将由精确去重保护")
                    consumed = false
                }
                buffer.complete(batchID: work.batch.id, succeeded: consumed,
                                at: ProcessInfo.processInfo.systemUptime)
                var waiters: [CheckedContinuation<Bool, Never>] = []
                if buffer.finishResetIfIdle() {
                    waiters = resetWaiters
                    resetWaiters.removeAll()
                }
                return (prepareWorkLocked(), waiters, buffer.pendingCount)
            }
            for waiter in completion.1 { waiter.resume(returning: true) }
            if saved {
                appLog.info("[TrackBatch] \(reason) 已保存 \(work.batch.drafts.count) 点")
            } else {
                appLog.error("[TrackBatch] \(reason) 保存失败，待重试 \(completion.2) 点")
            }
            start(completion.0, reason: "drain/retry")
        }
    }

    var recordingStatus: PersistentTrackSpool.Status? {
        lock.withLock {
            guard let status = spool?.status else { return nil }
            return .init(pendingCount: status.pendingCount, bytes: status.bytes,
                         lastError: status.lastError ?? lastPersistenceFailure, lastSavedAt: status.lastSavedAt)
        }
    }

    #if DEBUG
    var pendingCount: Int { lock.withLock { buffer.pendingCount } }
    var isResetting: Bool { lock.withLock { buffer.isResetting } }
    #endif
}
