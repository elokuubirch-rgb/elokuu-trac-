import Foundation

@MainActor
enum ReviewHistoryStore {
    private static let key = "reviewPhotoHistoryV1"

    static let recentDedupInterval: TimeInterval = 30 * 86_400

    static func history() -> [String: ReviewHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let dict = try? JSONDecoder().decode([String: ReviewHistoryEntry].self, from: data) else {
            return [:]
        }
        return dict
    }

    static func recordReviewed(photoIDs: [String], at date: Date) {
        guard !photoIDs.isEmpty else { return }
        var dict = history()
        let timestamp = date.timeIntervalSince1970
        for id in photoIDs {
            var entry = dict[id] ?? ReviewHistoryEntry()
            entry.lastReviewedAt = timestamp
            entry.reviewCount += 1
            dict[id] = entry
        }
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: key)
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
