import Foundation

public struct ReviewHistoryEntry: Codable, Equatable {
    public var lastReviewedAt: TimeInterval?
    public var reviewCount: Int

    public init(lastReviewedAt: TimeInterval? = nil, reviewCount: Int = 0) {
        self.lastReviewedAt = lastReviewedAt
        self.reviewCount = reviewCount
    }
}

public struct ReviewGroupPlan: Equatable {
    public let title: String
    public let photoIDs: [String]

    public init(title: String, photoIDs: [String]) {
        self.title = title
        self.photoIDs = photoIDs
    }
}

public enum ReviewSessionLogic {

    public static func clampedGroupSize(_ value: Int) -> Int {
        min(max(value, 1), 100)
    }

    public static func orderedCandidates(
        candidates: [String],
        history: [String: ReviewHistoryEntry],
        excludeIDs: Set<String>,
        recentInterval: TimeInterval?,
        now: TimeInterval
    ) -> [String] {
        var never: [String] = []
        var stale: [String] = []
        var recent: [String] = []
        for id in candidates where !excludeIDs.contains(id) {
            guard let entry = history[id], let last = entry.lastReviewedAt else {
                never.append(id)
                continue
            }
            if let interval = recentInterval, now - last < interval {
                recent.append(id)
            } else {
                stale.append(id)
            }
        }
        recent.sort {
            (history[$0]?.lastReviewedAt ?? 0) < (history[$1]?.lastReviewedAt ?? 0)
        }
        return never.shuffled() + stale.shuffled() + recent
    }

    public static func buildGroups(
        orderedIDs: [String],
        groupSize: Int,
        groupCount: Int = 3,
        titles: [String] = ["回顾一", "回顾二", "回顾三"]
    ) -> [ReviewGroupPlan] {
        let size = max(groupSize, 1)
        var groups: [ReviewGroupPlan] = []
        var index = 0
        for title in titles.prefix(groupCount) {
            guard index < orderedIDs.count else { break }
            let end = min(index + size, orderedIDs.count)
            groups.append(ReviewGroupPlan(title: title, photoIDs: Array(orderedIDs[index..<end])))
            index = end
        }
        return groups
    }
}
