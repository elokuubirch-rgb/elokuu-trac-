import Foundation
import SwiftData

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
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private let ioQueue = DispatchQueue(label: "TrackPointBatchWriter.io", qos: .utility)
    private var lastPersistenceFailure: String?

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

    func submit(_ draft: FootprintDraft) {
        ioQueue.async { [self] in append(draft) }
    }

    func submitFlush(reason: String) {
        ioQueue.async { [self] in flush(reason: reason) }
    }

    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { [self] in
                let idle = lock.withLock { () -> Bool in
                    if container == nil || (buffer.pendingCount == 0 && buffer.inFlight == nil) { return true }
                    drainWaiters.append(continuation)
                    return false
                }
                if idle { continuation.resume() }
            }
        }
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
        Task.detached(priority: .utility) { [self] in
            let saved = await persist(work.batch.drafts, work.container)
            if saved, self.spool?.acknowledge(work.batch.drafts) == false {
                appLog.error("[TrackSpool] 数据库已保存，但暂存确认失败；下次恢复将由精确去重保护")
            }
            let completion = lock.withLock { () -> (Work?, [CheckedContinuation<Bool, Never>], [CheckedContinuation<Void, Never>], Int) in
                lastPersistenceFailure = saved ? nil : "databaseWriteFailed"
                buffer.complete(batchID: work.batch.id, succeeded: saved,
                                at: ProcessInfo.processInfo.systemUptime)
                var waiters: [CheckedContinuation<Bool, Never>] = []
                if buffer.finishResetIfIdle() {
                    waiters = resetWaiters
                    resetWaiters.removeAll()
                }
                let next = prepareWorkLocked()
                var drained: [CheckedContinuation<Void, Never>] = []
                if next == nil, buffer.pendingCount == 0, buffer.inFlight == nil {
                    drained = drainWaiters
                    drainWaiters.removeAll()
                }
                return (next, waiters, drained, buffer.pendingCount)
            }
            for waiter in completion.1 { waiter.resume(returning: true) }
            for waiter in completion.2 { waiter.resume() }
            if saved {
                appLog.info("[TrackBatch] \(reason) 已保存 \(work.batch.drafts.count) 点")
            } else {
                appLog.error("[TrackBatch] \(reason) 保存失败，待重试 \(completion.3) 点")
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
