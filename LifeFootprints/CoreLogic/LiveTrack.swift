import Foundation

public enum LiveRecordingState: Equatable, Sendable {
    case off, waiting, recording, weakSignal

    public static func evaluate(enabled: Bool, fullAccuracy: Bool, paused: Bool,
                                latest: LiveTrackPoint?, moving: Bool, now: Date) -> Self {
        guard enabled else { return .off }
        if !fullAccuracy || paused { return .weakSignal }
        guard let latest else { return .waiting }
        if latest.measurement.horizontalAccuracy > 35
            || (moving && now.timeIntervalSince(latest.measurement.timestamp) > 20) {
            return .weakSignal
        }
        return .recording
    }
}

/// A display projection of real measurements. Pending points are never saved by this buffer.
public struct LiveTrackPoint: Equatable, Sendable {
    public let measurement: TrackCandidate
    public let segment: UInt64
    public var isFinalized: Bool
    public var isHistoryAnchor = false
    public var presentationCoordinate: CoordinateValue?
    public var id: UUID { measurement.id }
    public var key: LiveTrackMeasurementKey {
        .init(latitude: measurement.coordinate.latitude,
              longitude: measurement.coordinate.longitude, timestamp: measurement.timestamp)
    }
}

/// Exact measurement matching without adding per-point metadata to the large history cache.
public struct LiveTrackMeasurementKey: Hashable, Sendable {
    private let latitude: Double
    private let longitude: Double
    private let timestamp: Date
    public init(latitude: Double, longitude: Double, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
    }
}

public struct LiveTrackSnapshot: Equatable, Sendable {
    public let revision: UInt64
    public let points: [LiveTrackPoint]
    public static let empty = Self(revision: 0, points: [])

    public init(revision: UInt64, points: [LiveTrackPoint]) {
        self.revision = revision
        self.points = points
    }

    public func selecting(_ includes: (Date) -> Bool) -> Self {
        .init(revision: revision, points: points.filter { includes($0.measurement.timestamp) })
    }

    /// Called only after history's replacement geometry has become visible.
    /// Keep one shared anchor per seam, using the same road attachment as history.
    public func handingOff(to history: [LiveTrackMeasurementKey: CoordinateValue]) -> Self {
        var remaining: [LiveTrackPoint] = []
        for index in points.indices {
            var point = points[index]
            if point.isFinalized, let coordinate = history[point.key] {
                guard index + 1 < points.count,
                      points[index + 1].segment == point.segment,
                      history[points[index + 1].key] == nil else { continue }
                point.isHistoryAnchor = true
                point.presentationCoordinate = coordinate
            }
            remaining.append(point)
        }
        return .init(revision: revision, points: remaining)
    }
}

public struct LiveTrackBuffer: Sendable {
    public private(set) var snapshot = LiveTrackSnapshot.empty
    public let maximumPoints: Int
    private var segment: UInt64 = 0
    public init(maximumPoints: Int = 512) { self.maximumPoints = max(2, maximumPoints) }

    public mutating func consume(_ output: LocationPipelineOutput) {
        var points = snapshot.points
        switch output.realtimeDecision {
        case .candidate(let candidate):
            append(candidate, to: &points)
        case .newSegmentCandidate(let candidate, _):
            segment &+= 1
            append(candidate, to: &points)
        case .reject, nil: break
        }
        let removed = Set(output.postFilterOutput?.removedCandidates.map(\.candidateID) ?? [])
        if !removed.isEmpty { points.removeAll { removed.contains($0.id) } }
        let finalized = Set(output.finalizedTrackPoints.map(\.candidateID))
        for index in points.indices where finalized.contains(points[index].id) {
            points[index].isFinalized = true
        }
        publish(points)
    }

    public mutating func finalize(_ finalized: [FinalizedTrackPoint]) {
        let ids = Set(finalized.map(\.candidateID))
        guard !ids.isEmpty else { return }
        var points = snapshot.points
        for index in points.indices where ids.contains(points[index].id) {
            points[index].isFinalized = true
        }
        publish(points)
    }

    public mutating func startNewSegment() { segment &+= 1 }
    public mutating func reset() {
        segment &+= 1
        publish([])
    }

    private func append(_ candidate: TrackCandidate, to points: inout [LiveTrackPoint]) {
        guard !points.contains(where: { $0.id == candidate.id }) else { return }
        points.append(.init(measurement: candidate, segment: segment, isFinalized: false))
    }

    private mutating func publish(_ points: [LiveTrackPoint]) {
        let bounded = points.count > maximumPoints ? Array(points.suffix(maximumPoints)) : points
        guard bounded != snapshot.points else { return }
        snapshot = .init(revision: snapshot.revision &+ 1, points: bounded)
    }
}
