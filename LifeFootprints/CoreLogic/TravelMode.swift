import Foundation
import CoreGraphics

public enum TravelMode: String, Codable, CaseIterable, Sendable {
    case walk, run, cycle, car, metro, flight

    public var title: String {
        switch self {
        case .walk: "步行"
        case .run: "跑步"
        case .cycle: "骑行"
        case .car: "开车"
        case .metro: "地铁"
        case .flight: "飞行"
        }
    }

    public var color: TrackRGB {
        switch self {
        case .walk: TrackRGB(hex: 0x2FB56B)
        case .run: TrackRGB(hex: 0xF2A33A)
        case .cycle: TrackRGB(hex: 0x3FA7E8)
        case .car: TrackRGB(hex: 0xE5584D)
        case .metro: TrackRGB(hex: 0x9A6CF0)
        case .flight: TrackRGB(hex: 0xF07AA8)
        }
    }

    public init?(activityType: String?) {
        let value = activityType?.lowercased() ?? ""
        if value.contains("run") { self = .run }
        else if value.contains("walk") || value.contains("hik") { self = .walk }
        else if value.contains("cycl") || value.contains("bik") { self = .cycle }
        else if value.contains("auto") || value.contains("driv") || value.contains("car") { self = .car }
        else { return nil }
    }
}

public struct TravelPoint: Equatable, Sendable {
    public let t: TimeInterval
    public let lat: Double
    public let lon: Double

    public init(t: TimeInterval, lat: Double, lon: Double) {
        self.t = t
        self.lat = lat
        self.lon = lon
    }
}

public struct TravelSpan: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let mode: TravelMode

    public init(start: Double, end: Double, mode: TravelMode) {
        self.start = start
        self.end = end
        self.mode = mode
    }
}

public struct TravelTotals: Equatable, Sendable {
    public var seconds: [TravelMode: Double] = [:]
    public var meters: [TravelMode: Double] = [:]

    public init() {}

    public mutating func add(_ other: TravelTotals) {
        for (mode, value) in other.seconds { seconds[mode, default: 0] += value }
        for (mode, value) in other.meters { meters[mode, default: 0] += value }
    }
}

public enum TravelModeClassifier {
    public static let walkLimit = 2.2
    public static let runLimit = 4.0
    public static let cycleLimit = 9.0
    public static let carLimit = 70.0
    public static let flightJumpMeters = 100_000.0
    public static let smoothingRadius = 2

    public static func mode(speed: Double, motion: MotionActivityKind?) -> TravelMode {
        guard speed.isFinite, speed >= 0 else { return .walk }
        if speed >= carLimit { return .flight }
        switch motion {
        case .walking? where speed < runLimit: return .walk
        case .running? where speed < 7: return .run
        case .cycling? where speed < 30: return .cycle
        case .automotive?: return .car
        default: break
        }
        if speed < walkLimit { return .walk }
        if speed < runLimit { return motion == .running ? .run : .walk }
        if speed < cycleLimit { return .cycle }
        return .car
    }

    public static func segmentModes(_ points: [TravelPoint], intervals: [MotionActivityInterval],
                                    fixed: TravelMode? = nil) -> [TravelMode] {
        guard points.count >= 2 else { return [] }
        let count = points.count - 1
        var meters = [Double](repeating: 0, count: count)
        var speeds = [Double](repeating: 0, count: count)
        for index in 0..<count {
            let a = points[index], b = points[index + 1]
            meters[index] = GeoMath.distanceMeters(from: (a.lat, a.lon), to: (b.lat, b.lon))
            let gap = b.t - a.t
            speeds[index] = gap > 0 ? meters[index] / gap : 0
        }
        let sorted = intervals.filter { $0.kind.isMovement }.sorted { $0.start < $1.start }
        var result: [TravelMode] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            if meters[index] >= flightJumpMeters { result.append(.flight); continue }
            if let fixed { result.append(fixed); continue }
            let low = max(0, index - smoothingRadius), high = min(count - 1, index + smoothingRadius)
            let window = speeds[low...high].sorted()
            let median = window[window.count / 2]
            let middle = (points[index].t + points[index + 1].t) / 2
            result.append(mode(speed: median, motion: motion(at: middle, in: sorted)))
        }
        return absorbingSingles(result)
    }

    public static func spans(_ points: [TravelPoint], modes: [TravelMode]) -> [TravelSpan] {
        guard modes.count == points.count - 1, !modes.isEmpty else { return [] }
        var cumulative = [0.0]
        for index in 0..<modes.count {
            let a = points[index], b = points[index + 1]
            cumulative.append(cumulative[index]
                + GeoMath.distanceMeters(from: (a.lat, a.lon), to: (b.lat, b.lon)))
        }
        let total = cumulative[modes.count]
        func fraction(_ index: Int) -> Double {
            total > 0 ? cumulative[index] / total : Double(index) / Double(modes.count)
        }
        var result: [TravelSpan] = []
        var start = 0
        for index in 1...modes.count where index == modes.count || modes[index] != modes[start] {
            result.append(TravelSpan(start: fraction(start), end: fraction(index), mode: modes[start]))
            start = index
        }
        return result
    }

    public static func spans(_ points: [TravelPoint], intervals: [MotionActivityInterval],
                             fixed: TravelMode? = nil) -> [TravelSpan] {
        spans(points, modes: segmentModes(points, intervals: intervals, fixed: fixed))
    }

    public static func totals(_ points: [TravelPoint], intervals: [MotionActivityInterval],
                              maximumGap: TimeInterval = 300) -> TravelTotals {
        var result = TravelTotals()
        var chunk: [TravelPoint] = []
        func flush() {
            let modes = segmentModes(chunk, intervals: intervals)
            for (index, mode) in modes.enumerated() {
                let a = chunk[index], b = chunk[index + 1]
                result.seconds[mode, default: 0] += b.t - a.t
                result.meters[mode, default: 0] += GeoMath.distanceMeters(
                    from: (a.lat, a.lon), to: (b.lat, b.lon))
            }
            chunk = []
        }
        for point in points {
            if let last = chunk.last {
                let gap = point.t - last.t
                let jump = GeoMath.distanceMeters(from: (last.lat, last.lon), to: (point.lat, point.lon))
                if gap <= 0 || (gap > maximumGap && jump < flightJumpMeters) { flush() }
            }
            chunk.append(point)
        }
        flush()
        return result
    }

    public static func totals(snapshots: [FootprintSnapshot],
                              intervals: [MotionActivityInterval]) -> TravelTotals {
        var result = TravelTotals()
        var chunk: [TravelPoint] = []
        var previous: FootprintSnapshot?
        func flush() {
            result.add(totals(chunk, intervals: intervals))
            chunk = []
        }
        for snapshot in snapshots where MapLayerSemantics.isAutoTrajectory(snapshot)
            || MapLayerSemantics.isWorkoutTrajectory(snapshot) {
            if let previous, MapLayerSemantics.crossesTrajectoryBoundary(previous, snapshot) { flush() }
            chunk.append(TravelPoint(t: snapshot.t.timeIntervalSince1970,
                                     lat: snapshot.lat, lon: snapshot.lon))
            previous = snapshot
        }
        flush()
        return result
    }

    private static func motion(at time: TimeInterval,
                               in sorted: [MotionActivityInterval]) -> MotionActivityKind? {
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        var index = low - 1
        while index >= 0, index >= low - 4 {
            if sorted[index].end > time { return sorted[index].kind }
            index -= 1
        }
        return nil
    }

    private static func absorbingSingles(_ modes: [TravelMode]) -> [TravelMode] {
        guard modes.count >= 3 else { return modes }
        var result = modes
        for index in 1..<(modes.count - 1)
        where modes[index - 1] == modes[index + 1] && modes[index] != modes[index - 1]
            && modes[index] != .flight && modes[index - 1] != .flight {
            result[index] = modes[index - 1]
        }
        return result
    }
}

public enum RouteSlicer {
    public static func cumulativeLengths(_ points: [CGPoint]) -> [Double] {
        var result = [0.0]
        result.reserveCapacity(points.count)
        for index in 1..<max(1, points.count) {
            result.append(result[index - 1] + Double(hypot(
                points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)))
        }
        return result
    }

    public static func slice(_ points: [CGPoint], lengths: [Double],
                             from start: Double, to end: Double) -> [CGPoint] {
        guard points.count >= 2, lengths.count == points.count, let total = lengths.last, total > 0
        else { return points }
        let a = min(1, max(0, start)) * total, b = min(1, max(a / total, end)) * total
        func point(at distance: Double, after index: inout Int) -> CGPoint {
            while index < points.count - 2, lengths[index + 1] < distance { index += 1 }
            let span = lengths[index + 1] - lengths[index]
            let t = span > 0 ? min(1, max(0, (distance - lengths[index]) / span)) : 0
            return CGPoint(x: points[index].x + (points[index + 1].x - points[index].x) * CGFloat(t),
                           y: points[index].y + (points[index + 1].y - points[index].y) * CGFloat(t))
        }
        var cursor = 0
        var result = [point(at: a, after: &cursor)]
        var inner = cursor + 1
        while inner < points.count, lengths[inner] < b {
            if lengths[inner] > a { result.append(points[inner]) }
            inner += 1
        }
        var endCursor = cursor
        result.append(point(at: b, after: &endCursor))
        return result
    }
}
