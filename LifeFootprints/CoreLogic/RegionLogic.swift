import Foundation

public enum RegionLevel {
    public static let country = "country"
    public static let province = "province"
    public static let city = "city"
    public static let district = "district"

    public static let all = [country, province, city, district]
}

public struct RegionInfo: Equatable {
    public var country: String?
    public var province: String?
    public var city: String?
    public var district: String?

    public init(country: String? = nil, province: String? = nil, city: String? = nil, district: String? = nil) {
        self.country = country
        self.province = province
        self.city = city
        self.district = district
    }

    public var finestLevel: String {
        if district != nil { return RegionLevel.district }
        if city != nil { return RegionLevel.city }
        if province != nil { return RegionLevel.province }
        return RegionLevel.country
    }

    public func name(at level: String) -> String? {
        switch level {
        case RegionLevel.country: return country
        case RegionLevel.province: return province
        case RegionLevel.city: return city
        case RegionLevel.district: return district
        default: return nil
        }
    }
}

public func yearStartIndex(months: [Date], year: Int) -> Int {
    guard let index = months.firstIndex(where: { Calendar.current.component(.year, from: $0) == year }) else {
        return max(0, months.count - 1)
    }
    return index
}

public func randomCandidate<T: Hashable>(_ candidates: [T], excluding: T, recent: [T]) -> T? {
    var pool = Set(candidates)
    pool.remove(excluding)
    for r in recent {
        pool.remove(r)
    }
    guard !pool.isEmpty else { return nil }
    return Array(pool).randomElement()
}

public struct AltitudeSmoother {
    public let windowSize: Int
    private var history: [Double] = []

    public init(windowSize: Int = 5) {
        self.windowSize = max(1, windowSize)
    }

    public mutating func push(_ value: Double) -> Double {
        history.append(value)
        if history.count > windowSize {
            history.removeFirst()
        }
        return history.reduce(0, +) / Double(history.count)
    }

    public var smoothed: Double? {
        history.isEmpty ? nil : history.reduce(0, +) / Double(history.count)
    }
}
