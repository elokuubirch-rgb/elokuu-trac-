import Foundation
import SwiftData
import UIKit
import os

@MainActor
enum ReviewHistoryStore {
    private static var container: ModelContainer?
    private static var defaults: UserDefaults = .standard
    private static var lastGoodHistory: [String: ReviewHistoryEntry] = [:]
    private(set) static var lastFailure: Error?
    private static let log = Logger(subsystem: "com.footprints.LifeFootprints", category: "review-history")

    static func configure(container: ModelContainer?, defaults: UserDefaults = .standard) {
        flushNow()
        if terminationObserver == nil {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { _ = ReviewHistoryStore.flushNow() }
            }
        }
        self.container = container
        self.defaults = defaults
        lastGoodHistory = [:]
        lastFailure = nil
    }

    static let recentDedupInterval: TimeInterval = 30 * 86_400

    static func history() -> [String: ReviewHistoryEntry] {
        guard let container else { return [:] }
        flushNow()
        do {
            lastGoodHistory = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
            lastFailure = nil
        } catch {
            lastFailure = error
            log.error("Review history read failed; will retry: \(error.localizedDescription, privacy: .public)")
        }
        return lastGoodHistory
    }

    private static var pending: [String: ReviewIncrement] = [:]
    private static var flushTask: Task<Void, Never>?
    private static var terminationObserver: NSObjectProtocol?
    private static let flushDelay: Duration = .seconds(3)

    @discardableResult static func recordReviewed(photoIDs: [String], at date: Date) -> Bool {
        guard !photoIDs.isEmpty, container != nil, LocalImportCoordinator.shared.capture() != nil,
              date.timeIntervalSince1970.isFinite else { return false }
        for id in Set(photoIDs) where !id.isEmpty {
            var increment = pending[id] ?? ReviewIncrement(count: 0, date: date)
            increment.count += 1
            increment.date = max(increment.date, date)
            pending[id] = increment
        }
        scheduleFlush()
        return true
    }

    private static func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: flushDelay)
            guard !Task.isCancelled else { return }
            flushTask = nil
            await flushInBackground()
        }
    }

    static func flushInBackground() async {
        let imports = LocalImportCoordinator.shared
        guard let container, !pending.isEmpty, let token = imports.capture() else { return }
        let batch = pending
        pending = [:]
        let defaults = self.defaults
        do {
            try await imports.run(token: token) {
                try ReviewHistoryPersistence.record(increments: batch, in: container, defaults: defaults)
            }
            guard imports.isCurrent(token), self.container === container else { return }
            lastFailure = nil
        } catch {
            guard imports.isCurrent(token), self.container === container else { return }
            lastFailure = error
            log.error("Review history save failed; will retry: \(error.localizedDescription, privacy: .public)")
            requeue(batch)
        }
    }

    @discardableResult static func flushNow() -> Bool {
        guard let container, !pending.isEmpty else { return true }
        guard LocalImportCoordinator.shared.capture() != nil else { return false }
        let batch = pending
        pending = [:]
        flushTask?.cancel()
        flushTask = nil
        do {
            try ReviewHistoryPersistence.record(increments: batch, in: container, defaults: defaults)
            lastFailure = nil
            return true
        } catch {
            lastFailure = error
            log.error("Review history save failed; will retry: \(error.localizedDescription, privacy: .public)")
            requeue(batch)
            return false
        }
    }

    private static func requeue(_ batch: [String: ReviewIncrement]) {
        for (id, increment) in batch {
            var merged = pending[id] ?? ReviewIncrement(count: 0, date: increment.date)
            merged.count += increment.count
            merged.date = max(merged.date, increment.date)
            pending[id] = merged
        }
    }

    static func reset() {
        pending = [:]
        flushTask?.cancel()
        flushTask = nil
        defaults.removeObject(forKey: ReviewHistoryPersistence.legacyKey)
        lastGoodHistory = [:]
        lastFailure = nil
    }
}

enum ReviewSessionPersistence {
    static let groupsKey = "reviewSessionGroupsV2"
    static let currentIndexKey = "reviewSessionCurrentIndexV2"

    @MainActor
    static func save<T: Encodable>(_ groups: [T], currentIndex: Int?) {
        guard LocalImportCoordinator.shared.capture() != nil else { return }
        guard !groups.isEmpty else { reset(); return }
        guard let data = try? JSONEncoder().encode(groups) else { return }
        UserDefaults.standard.set(data, forKey: groupsKey)
        if let currentIndex { UserDefaults.standard.set(currentIndex, forKey: currentIndexKey) }
        else { UserDefaults.standard.removeObject(forKey: currentIndexKey) }
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: groupsKey)
        UserDefaults.standard.removeObject(forKey: currentIndexKey)
    }
}
