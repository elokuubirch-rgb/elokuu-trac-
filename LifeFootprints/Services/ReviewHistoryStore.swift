import Foundation
import SwiftData
import os

/// 回顾历史持久化：photoID → lastReviewedAt / reviewCount。
/// 只有照片真正在 Viewer 展示（didPresentPhoto）才更新；预加载/封面/生成组都不算。
@MainActor
enum ReviewHistoryStore {
    private static var container: ModelContainer?
    private static var defaults: UserDefaults = .standard
    private static var lastGoodHistory: [String: ReviewHistoryEntry] = [:]
    private(set) static var lastFailure: Error?
    private static let log = Logger(subsystem: "com.footprints.LifeFootprints", category: "review-history")

    static func configure(container: ModelContainer?, defaults: UserDefaults = .standard) {
        self.container = container
        self.defaults = defaults
        lastGoodHistory = [:]
        lastFailure = nil
    }

    /// 近期不重复回顾的固定间隔（v1：30 天）。
    static let recentDedupInterval: TimeInterval = 30 * 86_400

    static func history() -> [String: ReviewHistoryEntry] {
        guard let container else { return [:] }
        do {
            lastGoodHistory = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
            lastFailure = nil
        } catch {
            lastFailure = error
            log.error("Review history read failed; will retry: \(error.localizedDescription, privacy: .public)")
        }
        return lastGoodHistory
    }

    /// 批量记录“真正看过”（追加 reviewCount，更新 lastReviewedAt）。
    @discardableResult static func recordReviewed(photoIDs: [String], at date: Date) -> Bool {
        guard !photoIDs.isEmpty, let container, LocalImportCoordinator.shared.capture() != nil else { return false }
        do {
            try ReviewHistoryPersistence.record(photoIDs: photoIDs, at: date, in: container, defaults: defaults)
            lastFailure = nil
            return true
        } catch {
            lastFailure = error
            log.error("Review history save failed; will retry: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func reset() {
        defaults.removeObject(forKey: ReviewHistoryPersistence.legacyKey)
        lastGoodHistory = [:]
        lastFailure = nil
    }
}

/// Global Review 的三组概览属于本地回顾状态，完整 Reset 后不可恢复旧 Model ID。
enum ReviewSessionPersistence {
    static let groupsKey = "reviewSessionGroupsV2"
    static let currentIndexKey = "reviewSessionCurrentIndexV2"

    @MainActor
    static func save<T: Encodable>(_ groups: [T], currentIndex: Int?) {
        guard LocalImportCoordinator.shared.capture() != nil else { return }
        // No session is absence, not an encoded empty array recreated after reset.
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
