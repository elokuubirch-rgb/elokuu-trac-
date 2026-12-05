import Foundation

public enum MotionActivityKind: String, Codable, CaseIterable, Sendable {
    case stationary, walking, running, cycling, automotive, unknown

    public var isMovement: Bool {
        switch self {
        case .walking, .running, .cycling, .automotive: return true
        case .stationary, .unknown: return false
        }
    }

    public var isVehicle: Bool { self == .cycling || self == .automotive }
}

public struct MotionActivitySample: Equatable, Sendable {
    public let time: TimeInterval
    public let kind: MotionActivityKind
    public let confidence: Int

    public init(time: TimeInterval, kind: MotionActivityKind, confidence: Int) {
        self.time = time
        self.kind = kind
        self.confidence = confidence
    }
}

public struct MotionActivityInterval: Equatable, Codable, Sendable {
    public var start: TimeInterval
    public var end: TimeInterval
    public let kind: MotionActivityKind
    public let confidence: Int

    public init(start: TimeInterval, end: TimeInterval, kind: MotionActivityKind, confidence: Int) {
        self.start = start
        self.end = end
        self.kind = kind
        self.confidence = confidence
    }

    public var duration: TimeInterval { max(0, end - start) }
}

public enum MotionActivityReducer {
    public static let minimumConfidence = 1
    public static let minimumDuration: TimeInterval = 20
    public static let retention: TimeInterval = 7 * 24 * 3600

    public static func reduce(_ samples: [MotionActivitySample], until end: TimeInterval) -> [MotionActivityInterval] {
        let ordered = samples.filter { $0.time.isFinite }.sorted { $0.time < $1.time }
        var raw: [MotionActivityInterval] = []
        for (index, sample) in ordered.enumerated() {
            let stop = index + 1 < ordered.count ? ordered[index + 1].time : end
            guard stop > sample.time, sample.confidence >= minimumConfidence,
                  sample.kind != .unknown else { continue }
            raw.append(MotionActivityInterval(start: sample.time, end: stop, kind: sample.kind,
                                              confidence: sample.confidence))
        }
        return merge(raw.filter { $0.duration >= minimumDuration })
    }

    public static func merge(_ intervals: [MotionActivityInterval]) -> [MotionActivityInterval] {
        var merged: [MotionActivityInterval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if var last = merged.last, last.kind == interval.kind,
               interval.start - last.end <= minimumDuration {
                last.end = max(last.end, interval.end)
                merged[merged.count - 1] = MotionActivityInterval(
                    start: last.start, end: last.end, kind: last.kind,
                    confidence: min(last.confidence, interval.confidence))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    public static func pruned(_ intervals: [MotionActivityInterval], now: TimeInterval) -> [MotionActivityInterval] {
        intervals.filter { $0.end >= now - retention }
    }

    public static func replacing(_ existing: [MotionActivityInterval], with fresh: [MotionActivityInterval],
                                 from start: TimeInterval, now: TimeInterval) -> [MotionActivityInterval] {
        let kept = existing.filter { $0.start < start }.map {
            MotionActivityInterval(start: $0.start, end: min($0.end, start), kind: $0.kind, confidence: $0.confidence)
        }
        return pruned(merge(kept + fresh), now: now)
    }
}
