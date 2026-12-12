import Foundation
import HealthKit
import SwiftData

final class HealthKitSyncCoordinator: @unchecked Sendable {
    static let shared = HealthKitSyncCoordinator()
    static let automaticSyncEnabledKey = "healthKitAutomaticSyncEnabled"

    private let store = HKHealthStore()
    private let queue = DispatchQueue(label: "trace.healthkit.sync", qos: .utility)
    private let generationLock = NSLock()
    private var generation = 0
    private var observers: [HKObserverQuery] = []
    private var container: ModelContainer?
    private var isSyncing = false
    private var needsAnotherSync = false
    private var didYieldToMapStartup = false

    private static let observedTypes: [HKSampleType] = [
        HKObjectType.workoutType(), HKSeriesType.workoutRoute(),
    ]

    private init() {}

    func restoreIfEnabled(container: ModelContainer) {
        guard UserDefaults.standard.bool(forKey: Self.automaticSyncEnabledKey),
              HKHealthStore.isHealthDataAvailable() else { return }
        #if DEBUG
        PerformanceDiagnostics.event("HealthKit.restoreIfEnabled")
        #endif
        activate(container: container)
    }

    func activate(container: ModelContainer) {
        let token = bumpGeneration()
        queue.async {
            self.container = container
            self.enableBackgroundDelivery()
            guard self.isCurrent(token) else { return }
            self.synchronize(forceFull: false, forcePendingRetry: false,
                             progress: { _ in }) { _ in
                guard self.isCurrent(token) else { return }
                self.startObserversIfNeeded()
            }
        }
    }

    func synchronizeManually(container: ModelContainer,
                             enableAutomaticSync: Bool,
                             progress: @escaping @Sendable (String) -> Void) async -> Int {
        await withCheckedContinuation { continuation in
            queue.async {
                self.container = container
                if enableAutomaticSync { self.enableBackgroundDelivery() }
                self.whenIdle {
                    self.synchronize(forceFull: true, forcePendingRetry: true,
                                     progress: progress) { added in
                        if enableAutomaticSync { self.startObserversIfNeeded() }
                        continuation.resume(returning: added)
                    }
                }
            }
        }
    }

    func disableAutomaticSync() async {
        _ = bumpGeneration()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopObserversAndDelivery()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { HealthKitSyncStatusStore.setEnabled(false) }
                    continuation.resume()
                }
            }
        }
    }

    func prepareForLocalDataReset() async {
        _ = bumpGeneration()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopObserversAndDelivery()
                self.whenIdle {
                    self.needsAnotherSync = false
                    self.container = nil
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { HealthKitSyncStatusStore.setEnabled(false) }
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func bumpGeneration() -> Int {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation += 1
        return generation
    }

    private func isCurrent(_ token: Int) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == token
    }

    private func whenIdle(_ body: @escaping () -> Void) {
        if !isSyncing {
            body()
            return
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { self.whenIdle(body) }
    }

    private func synchronize(forceFull: Bool, forcePendingRetry: Bool,
                             progress: @escaping @Sendable (String) -> Void,
                             completion: @escaping (Int) -> Void) {
        guard container != nil else {
            completion(0)
            return
        }
        guard !isSyncing else {
            needsAnotherSync = true
            completion(0)
            return
        }
        isSyncing = true
        if !forceFull, !didYieldToMapStartup {
            didYieldToMapStartup = true
            waitForMapStartup(attempt: 0) {
                self.runSync(forceFull: forceFull, forcePendingRetry: forcePendingRetry,
                             progress: progress, completion: completion)
            }
        } else {
            runSync(forceFull: forceFull, forcePendingRetry: forcePendingRetry,
                    progress: progress, completion: completion)
        }
    }

    private func waitForMapStartup(attempt: Int, then body: @escaping () -> Void) {
        let milestones = MapStartupDiagnostics.shared.snapshot()
        if attempt >= 30
            || milestones[MapStartupMilestone.cachedContentReady.rawValue] != nil
            || milestones[MapStartupMilestone.visibleRegionFresh.rawValue] != nil {
            body()
            return
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) {
            self.waitForMapStartup(attempt: attempt + 1, then: body)
        }
    }

    private func runSync(forceFull: Bool, forcePendingRetry: Bool,
                         progress: @escaping @Sendable (String) -> Void,
                         completion: @escaping (Int) -> Void) {
        guard let container else {
            isSyncing = false
            completion(0)
            return
        }
        #if DEBUG
        PerformanceDiagnostics.event("HealthKit.sync.start",
                                     metadata: forceFull ? "full" : "incremental")
        #endif
        DispatchQueue.main.async {
            MainActor.assumeIsolated { HealthKitSyncStatusStore.markStarted() }
        }
        let added: Int
        if forceFull {
            added = HealthKitService.performFullSync(
                store: store, container: container, progress: progress)
        } else {
            added = HealthKitService.performIncrementalSync(
                store: store, container: container,
                forcePendingRetry: forcePendingRetry, progress: progress)
        }
        isSyncing = false
        #if DEBUG
        PerformanceDiagnostics.event("HealthKit.sync.finish", metadata: "added=\(added)")
        #endif
        if needsAnotherSync {
            needsAnotherSync = false
            queue.async {
                self.synchronize(forceFull: false, forcePendingRetry: false,
                                 progress: { _ in }) { _ in }
            }
        }
        completion(added)
    }

    private func startObserversIfNeeded() {
        guard observers.isEmpty else { return }
        for type in Self.observedTypes {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, completion, error in
                #if DEBUG
                PerformanceDiagnostics.event("HealthKit.observer.callback",
                                             metadata: String(describing: type))
                #endif
                if let error {
                    appLog.error("[Health] Observer失败: \(error.localizedDescription)")
                    let message = error.localizedDescription
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { HealthKitSyncStatusStore.markFailed(message) }
                    }
                    completion()
                    return
                }
                guard let self else {
                    completion()
                    return
                }
                self.queue.async {
                    self.synchronize(forceFull: false, forcePendingRetry: false,
                                     progress: { _ in }) { _ in completion() }
                }
            }
            observers.append(query)
            store.execute(query)
        }
    }

    private func stopObserversAndDelivery() {
        for observer in observers { store.stop(observer) }
        observers.removeAll()
        let group = DispatchGroup()
        for type in Self.observedTypes {
            group.enter()
            store.disableBackgroundDelivery(for: type) { _, error in
                if let error {
                    appLog.error("[Health] 关闭后台投递失败: \(error.localizedDescription)")
                }
                group.leave()
            }
        }
        group.wait()
    }

    private func enableBackgroundDelivery() {
        let group = DispatchGroup()
        for type in Self.observedTypes {
            group.enter()
            store.enableBackgroundDelivery(for: type, frequency: .immediate) { _, error in
                if let error {
                    appLog.error("[Health] 后台投递启用失败: \(error.localizedDescription)")
                }
                group.leave()
            }
        }
        group.wait()
    }
}
