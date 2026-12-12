import Foundation

final class TravelModeSpanCache: @unchecked Sendable {
    static let shared = TravelModeSpanCache()

    private let lock = NSLock()
    private var values: [String: [TravelSpan]] = [:]
    private let limit = 6_000

    func spans(routeID: String, points: [TravelPoint], intervals: [MotionActivityInterval],
               fixed: TravelMode? = nil) -> [TravelSpan] {
        guard points.count >= 2, let first = points.first, let last = points.last else { return [] }
        let overlapping = intervals.filter { $0.end >= first.t && $0.start <= last.t }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for interval in overlapping {
            for component in [interval.start.bitPattern, interval.end.bitPattern,
                              UInt64(interval.kind.rawValue.hashValue.magnitude)] {
                hash ^= component
                hash &*= 1_099_511_628_211
            }
        }
        let key = "\(routeID)|\(points.count)|\(first.t.bitPattern)|\(last.t.bitPattern)|\(hash)|\(fixed?.rawValue ?? "")"
        lock.lock()
        let cached = values[key]
        lock.unlock()
        if let cached { return cached }
        let computed = TravelModeClassifier.spans(points, intervals: overlapping, fixed: fixed)
        lock.lock()
        if values.count >= limit { values.removeAll(keepingCapacity: true) }
        values[key] = computed
        lock.unlock()
        return computed
    }
}
