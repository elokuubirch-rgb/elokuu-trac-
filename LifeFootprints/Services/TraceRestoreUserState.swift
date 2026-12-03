import Foundation

/// Portable decisions carried in the cold-restore journal. The history dictionary remains
/// decodable for existing requests; current sealed databases also contain its authoritative
/// records and completed migration marker. Permissions and device-specific cursors are excluded.
struct TraceRestoreUserState: Codable {
    let preferences: TraceBackupPreferences
    let hiddenPhotoIDs: Set<String>
    let reviewHistory: [String: ReviewHistoryEntry]
    /// Rollback preserves even an unreadable legacy blob byte for byte. Current database
    /// history is independent, so stale preferences must not prevent a valid restore.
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
        // Encode before changing any key. The transaction journal remains the source of truth
        // until the complete set has been applied and synchronized.
        // Keep this compatibility payload for old transaction journals. A current store's
        // completed migration marker prevents it from replacing persisted history on launch.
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
