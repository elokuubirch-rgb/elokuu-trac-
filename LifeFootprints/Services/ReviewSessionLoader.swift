import Foundation
import SwiftData

/// Only IDs and group plans leave the background context, never SwiftData models.
enum ReviewSessionLoader {
    static func load(container: ModelContainer, filter: ReviewMediaFilter,
                     history: [String: ReviewHistoryEntry], excludeIDs: Set<String>,
                     recentInterval: TimeInterval?, groupSize: Int,
                     now: TimeInterval) throws -> [ReviewOverviewGroup] {
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let hidden = PhotoStore.hiddenPhotoIDs()
        let rows = try context.fetch(FetchDescriptor<PhotoRecord>())
        let ids = rows.map(\.localIdentifier).filter { !hidden.contains($0) }
        try Task.checkCancellation()
        let allowed = Set(PhotoThumbnailGenerator.matchingIDs(ids, filter: filter))
        let candidates = ids.filter { allowed.contains($0) }
        try Task.checkCancellation()
        let ordered = ReviewSessionLogic.orderedCandidates(
            candidates: candidates, history: history, excludeIDs: excludeIDs,
            recentInterval: recentInterval, now: now)
        let plans = ReviewSessionLogic.buildGroups(orderedIDs: ordered,
            groupSize: ReviewSessionLogic.clampedGroupSize(groupSize))
        try Task.checkCancellation()
        return plans.compactMap { plan in
            guard let first = plan.photoIDs.first else { return nil }
            return ReviewOverviewGroup(title: plan.title, photoIDs: plan.photoIDs,
                                       previewID: first)
        }
    }
}
