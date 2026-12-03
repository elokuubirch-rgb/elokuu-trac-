import Foundation

struct TraceRestoreUserState: Codable {
    let preferences: TraceBackupPreferences
    let hiddenPhotoIDs: Set<String>
    let reviewHistory: [String: ReviewHistoryEntry]
    let legacyReviewHistoryData: Data?

    init(defaults: UserDefaults) throws {
        preferences = TraceBackupPreferences(defaults: defaults)
        hiddenPhotoIDs = Set(defaults.stringArray(forKey: "hiddenPhotoLocalIdentifiers") ?? [])
        legacyReviewHistoryData = defaults.data(forKey: "reviewPhotoHistoryV1")
        if let data = legacyReviewHistoryData {
            reviewHistory = (try? JSONDecoder().decode([String: ReviewHistoryEntry].self, from: data)) ?? [:]
        } else { reviewHistory = [:] }
    }

    init(prepared: PreparedTraceRestore) {
        preferences = prepared.preferences
        hiddenPhotoIDs = prepared.hiddenPhotoIDs
        reviewHistory = prepared.reviewHistory
        legacyReviewHistoryData = nil
    }

    func apply(to defaults: UserDefaults) throws {
        let history = try legacyReviewHistoryData ?? JSONEncoder().encode(reviewHistory)
        let values: [(String, Any?)] = [
            ("theme", preferences.theme), ("appLanguage", preferences.appLanguage),
            ("reviewGroupSize", preferences.reviewGroupSize),
            ("reviewRecentDedupEnabled", preferences.reviewRecentDedupEnabled),
            ("mapType", preferences.mapType), ("customMapSources.v1", preferences.customMapSources),
            ("reviewSessionGroupsV2", preferences.reviewSessionGroups),
            ("reviewSessionCurrentIndexV2", preferences.reviewSessionCurrentIndex),
            ("dayReviewSession.v1", preferences.dayReviewSession),
            ("hiddenPhotoLocalIdentifiers", Array(hiddenPhotoIDs).sorted()),
            ("reviewPhotoHistoryV1", history)
        ]
        for (key, value) in values {
            if let value { defaults.set(value, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
    }
}
