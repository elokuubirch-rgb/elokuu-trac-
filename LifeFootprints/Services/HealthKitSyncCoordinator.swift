import Foundation
import HealthKit
import SwiftData

@MainActor
final class HealthKitSyncCoordinator {
    static let shared = HealthKitSyncCoordinator()
    static let automaticSyncEnabledKey = "healthKitAutomaticSyncEnabled"

    private let store = HKHealthStore()
    private var observers: [HKObserverQuery] = []
    private var container: ModelContainer?
    private var isSyncing = false
    private var needsAnotherSync = false
    private var didYieldToMapStartup = false
    private var activationTask: Task<Void, Never>?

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
        self.container = container
        activationTask?.cancel()
        activationTask = Task { [weak self] in
            guard let self else { return }
            await self.enableBackgroundDelivery()
            guard !Task.isCancelled else { return }
            _ = await self.synchronize(forceFull: false, forcePendingRetry: false)
            guard !Task.isCancelled else { return }
            self.startObserversIfNeeded()
        }
    }

    func synchronizeManually(container: ModelContainer,
                             enableAutomaticSync: Bool,
                             progress: @escaping @Sendable (String) -> Void) async -> Int {
        self.container = container
        if enableAutomaticSync { await enableBackgroundDelivery() }
        while isSyncing {
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return 0
            }
        }
        let added = await synchronize(
            forceFull: true, forcePendingRetry: true, progress: progress)
        if enableAutomaticSync { startObserversIfNeeded() }
        return added
    }

    func disableAutomaticSync() async {
        activationTask?.cancel()
        activationTask = nil
        for observer in observers { store.stop(observer) }
        observers.removeAll()
        let types: [HKObjectType] = [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
        for type in types {
            let error: Error? = await withCheckedContinuation { continuation in
                store.disableBackgroundDelivery(for: type) { _, error in
                    continuation.resume(returning: error)
                }
            }
            if let error {
                appLog.error("[Health] 关闭后台投递失败: \(error.localizedDescription)")
            }
        }
        HealthKitSyncStatusStore.setEnabled(false)
    }

    func prepareForLocalDataReset() async {
        await disableAutomaticSync()
        while isSyncing {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        needsAnotherSync = false
        container = nil
    }

    @discardableResult
    private func synchronize(forceFull: Bool, forcePendingRetry: Bool,
                             progress: @escaping @Sendable (String) -> Void = { _ in }) async -> Int {
        guard let container else { return 0 }
        guard !isSyncing else {
            needsAnotherSync = true
            return 0
        }
        isSyncing = true
        if !forceFull, !didYieldToMapStartup {
            didYieldToMapStartup = true
            for _ in 0..<30 {
                let milestones = MapStartupDiagnostics.shared.snapshot()
                if milestones[MapStartupMilestone.cachedContentReady.rawValue] != nil
                    || milestones[MapStartupMilestone.visibleRegionFresh.rawValue] != nil { break }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { isSyncing = false; return 0 }
            }
        }
        #if DEBUG
        PerformanceDiagnostics.event("HealthKit.sync.start",
                                     metadata: forceFull ? "full" : "incremental")
        #endif
        HealthKitSyncStatusStore.markStarted()
        let added: Int
        if forceFull {
            added = await HealthKitService.performFullSync(
                store: store, container: container, progress: progress)
        } else {
            added = await HealthKitService.performIncrementalSync(
                store: store, container: container,
                forcePendingRetry: forcePendingRetry, progress: progress)
        }
        isSyncing = false
        #if DEBUG
        PerformanceDiagnostics.event("HealthKit.sync.finish", metadata: "added=\(added)")
        #endif
        if needsAnotherSync {
            needsAnotherSync = false
            Task { _ = await synchronize(forceFull: false, forcePendingRetry: false) }
        }
        return added
    }

    private func startObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let types: [HKSampleType] = [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
        for type in types {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, completion, error in
                #if DEBUG
                PerformanceDiagnostics.event("HealthKit.observer.callback",
                                             metadata: String(describing: type))
                #endif
                if let error {
                    appLog.error("[Health] Observer失败: \(error.localizedDescription)")
                    Task { @MainActor in
                        HealthKitSyncStatusStore.markFailed(error.localizedDescription)
                    }
                    completion()
                    return
                }
                Task { @MainActor [weak self] in
                    if let self {
                        _ = await self.synchronize(forceFull: false, forcePendingRetry: false)
                    }
                    completion()
                }
            }
            observers.append(query)
            store.execute(query)
        }
    }

    private func enableBackgroundDelivery() async {
        let types: [HKObjectType] = [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
        for type in types {
            let error: Error? = await withCheckedContinuation { continuation in
                store.enableBackgroundDelivery(for: type, frequency: .immediate) { _, error in
                    continuation.resume(returning: error)
                }
            }
            if let error {
                appLog.error("[Health] 后台投递启用失败: \(error.localizedDescription)")
            }
        }
    }
}
