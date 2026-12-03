import Foundation
import SwiftData

enum ReviewSessionLoader {
    struct Result: Sendable {
        let candidateIDs: [String]
        let groups: [ReviewOverviewGroup]
    }

    static func load(container: ModelContainer, filter: ReviewMediaFilter,
                     history: [String: ReviewHistoryEntry], excludeIDs: Set<String>,
                     recentInterval: TimeInterval?, groupSize: Int,
                     now: TimeInterval, planningGroups: Bool = true) throws -> Result {
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let candidates = PhotoStore.reviewIDsInBackground(filter: filter, in: context)
        try Task.checkCancellation()
        guard planningGroups else { return Result(candidateIDs: candidates, groups: []) }
        let ordered = ReviewSessionLogic.orderedCandidates(
            candidates: candidates, history: history, excludeIDs: excludeIDs,
            recentInterval: recentInterval, now: now)
        let plans = ReviewSessionLogic.buildGroups(orderedIDs: ordered,
            groupSize: ReviewSessionLogic.clampedGroupSize(groupSize))
        try Task.checkCancellation()
        let groups = plans.compactMap { plan -> ReviewOverviewGroup? in
            guard let first = plan.photoIDs.first else { return nil }
            return ReviewOverviewGroup(title: plan.title, photoIDs: plan.photoIDs,
                                       previewID: first)
        }
        return Result(candidateIDs: candidates, groups: groups)
    }
}
