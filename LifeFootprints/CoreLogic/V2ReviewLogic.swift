import Foundation

public enum ReviewCompletionKind: Equatable, Sendable {
    case global
    case location(hasUnseenPhotos: Bool)
}

public enum ReviewMediaFilter: String, CaseIterable, Equatable, Sendable {
    case all
    case livePhoto
    case selfie
    case screenshot

    public var title: String {
        switch self {
        case .all: return "全部照片"
        case .livePhoto: return "实况"
        case .selfie: return "自拍"
        case .screenshot: return "截屏"
        }
    }
}

public enum ReviewCompletionLogic {
    public static func primaryTitle(for kind: ReviewCompletionKind) -> String {
        switch kind {
        case .global: return "再来一组"
        case .location(let hasUnseen): return hasUnseen ? "继续看看" : "返回地图"
        }
    }
}

/// V2 地图统一时间范围。地图的足迹、运动与照片必须消费同一个选择结果。
public enum MapTimeScope: Hashable, Sendable {
    case today
    case all
    case year(Int)
    case day(Date)

    public static func choices(currentYear: Int) -> [MapTimeScope] {
        [.today, .all, .year(currentYear), .year(currentYear - 1)]
    }

    /// Freeze a relative selection once per display generation so every layer uses
    /// the same local day, even when background work finishes after midnight.
    public func resolved(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Self {
        if case .today = self { return .day(calendar.startOfDay(for: now)) }
        return self
    }

    public func dateInterval(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> DateInterval? {
        switch self {
        case .all: return nil
        case .today: return calendar.dateInterval(of: .day, for: now)
        case .day(let date): return calendar.dateInterval(of: .day, for: date)
        case .year(let year):
            guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) else { return nil }
            return calendar.dateInterval(of: .year, for: start)
        }
    }

    public func contains(_ date: Date, calendar: Calendar = .autoupdatingCurrent, now: Date = Date()) -> Bool {
        switch self {
        case .today: return calendar.isDate(date, inSameDayAs: now)
        case .all: return true
        case .year(let year): return calendar.component(.year, from: date) == year
        case .day(let selected): return calendar.isDate(date, inSameDayAs: selected)
        }
    }
}

/// 与 PhotoKit/SwiftData 解耦的候选快照，便于后台 Actor 计算及单元测试。
public struct ReviewCandidate: Equatable, Sendable {
    public let id: String
    public let date: Date
    public let latitude: Double?
    public let longitude: Double?
    public let lastReviewedAt: Date?
    public let reviewCount: Int

    public init(id: String, date: Date, latitude: Double? = nil, longitude: Double? = nil,
                lastReviewedAt: Date? = nil, reviewCount: Int = 0) {
        self.id = id
        self.date = date
        self.latitude = latitude
        self.longitude = longitude
        self.lastReviewedAt = lastReviewedAt
        self.reviewCount = reviewCount
    }
}

/// 第一阶段的可解释回顾抽样：时间分层、地点分散、连续拍摄降权、最近曝光降权。
/// 不读取图片，也不依赖 UI；后续可在相同接口下增加感知哈希和人生事件加权。
public enum ReviewSelectionLogic {
    public static func select(_ source: [ReviewCandidate], limit: Int = 20,
                              now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> [ReviewCandidate] {
        guard limit > 0, !source.isEmpty else { return [] }
        var remaining = source.sorted {
            score($0, now: now) == score($1, now: now) ? $0.id < $1.id : score($0, now: now) > score($1, now: now)
        }
        var result: [ReviewCandidate] = []
        var monthUse: [Int: Int] = [:]
        var placeUse: [String: Int] = [:]

        while result.count < min(limit, source.count), !remaining.isEmpty {
            var bestIndex = 0
            var bestScore = -Double.infinity
            for (index, candidate) in remaining.enumerated() {
                let month = monthKey(candidate.date, calendar: calendar)
                let place = placeKey(candidate)
                var value = score(candidate, now: now)
                value /= pow(2.4, Double(monthUse[month, default: 0]))
                value /= pow(2.0, Double(placeUse[place, default: 0]))
                if let last = result.last,
                   abs(candidate.date.timeIntervalSince(last.date)) < 90 { value *= 0.18 }
                if value > bestScore { bestScore = value; bestIndex = index }
            }
            let chosen = remaining.remove(at: bestIndex)
            result.append(chosen)
            monthUse[monthKey(chosen.date, calendar: calendar), default: 0] += 1
            placeUse[placeKey(chosen), default: 0] += 1
        }
        return result
    }

    private static func score(_ item: ReviewCandidate, now: Date) -> Double {
        let daysSinceReview = item.lastReviewedAt.map { max(0, now.timeIntervalSince($0) / 86_400) } ?? 3650
        let freshness = min(4, 0.35 + daysSinceReview / 120)
        return freshness / (1 + Double(max(0, item.reviewCount)) * 0.4)
    }

    private static func monthKey(_ date: Date, calendar: Calendar) -> Int {
        let c = calendar.dateComponents([.year, .month], from: date)
        return (c.year ?? 0) * 100 + (c.month ?? 0)
    }

    private static func placeKey(_ item: ReviewCandidate) -> String {
        guard let lat = item.latitude, let lon = item.longitude else { return "none:\(item.id)" }
        return "\(Int((lat * 50).rounded())):\(Int((lon * 50).rounded()))"
    }
}

/// Live Photo 自动播放的纯状态门控。异步资源返回时必须再次通过此判断，避免快速滑动串图。
public enum ReviewLivePlaybackLogic {
    public static func shouldStart(
        requestedAssetID: String,
        currentAssetID: String?,
        autoPlayEnabled: Bool,
        resourceReady: Bool,
        isInteracting: Bool,
        isActive: Bool = true
    ) -> Bool {
        autoPlayEnabled
            && isActive
            && resourceReady
            && !isInteracting
            && currentAssetID == requestedAssetID
    }
}

/// SwiftUI task identity for Live Photo preparation/autoplay. Resource readiness
/// is deliberately part of the identity: a request that was not ready at page
/// commit must run again when PhotoKit finishes preparing that same asset.
public struct ReviewLivePlaybackRequest: Hashable, Sendable {
    public let assetID: String
    public let autoPlayEnabled: Bool
    public let isLivePhoto: Bool
    public let resourceReady: Bool
    public let isActive: Bool

    public init(assetID: String, autoPlayEnabled: Bool,
                isLivePhoto: Bool, resourceReady: Bool, isActive: Bool = true) {
        self.assetID = assetID
        self.autoPlayEnabled = autoPlayEnabled
        self.isLivePhoto = isLivePhoto
        self.resourceReady = resourceReady
        self.isActive = isActive
    }
}
