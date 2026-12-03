import Foundation

public struct TrajectoryConflictConfiguration: Equatable, Sendable {
    public var minimumOverlapDuration: TimeInterval
    public var minimumOverlapRatio: Double
    public var maximumInterpolationGap: TimeInterval
    public var matchingDistanceMeters: Double
    public var maximumMedianDistanceMeters: Double
    public var minimumMatchingPointRatio: Double
    public var maximumProbeCount: Int

    public init(minimumOverlapDuration: TimeInterval = 60,
                minimumOverlapRatio: Double = 0.6,
                maximumInterpolationGap: TimeInterval = 15 * 60,
                matchingDistanceMeters: Double = 180,
                maximumMedianDistanceMeters: Double = 90,
                minimumMatchingPointRatio: Double = 0.7,
                maximumProbeCount: Int = 64) {
        self.minimumOverlapDuration = minimumOverlapDuration
        self.minimumOverlapRatio = minimumOverlapRatio
        self.maximumInterpolationGap = maximumInterpolationGap
        self.matchingDistanceMeters = matchingDistanceMeters
        self.maximumMedianDistanceMeters = maximumMedianDistanceMeters
        self.minimumMatchingPointRatio = minimumMatchingPointRatio
        self.maximumProbeCount = maximumProbeCount
    }
}

public struct TrajectoryConflict: Codable, Equatable, Sendable {
    public let winnerTrajectoryID: String
    public let suppressedTrajectoryID: String
    public let startTime: Date
    public let endTime: Date
    public let overlapRatio: Double
    public let matchingPointRatio: Double
    public let medianDistanceMeters: Double
}

public struct ResolvedTrajectoryPoint: Equatable, Sendable {
    public let trajectoryID: String
    public let sessionID: String
    public let segmentID: String
    public let source: TrajectorySource
    public let point: TrajectoryPoint
    public let confidence: Double
    public let suppressedByTrajectoryID: String?
    public let suppressedBySource: TrajectorySource?
}

public struct TrajectoryResolution: Equatable, Sendable {
    public let trajectories: [Trajectory]
    public let conflicts: [TrajectoryConflict]
    public let points: [ResolvedTrajectoryPoint]
    public let comparedPairCount: Int

    public var visiblePoints: [ResolvedTrajectoryPoint] {
        points.filter { $0.suppressedByTrajectoryID == nil }
    }
}

public enum TrajectoryConflictResolver {
    private struct PreparedTrajectory {
        let trajectory: Trajectory
        let pointsBySegment: [[TrajectoryPoint]]

        init(_ trajectory: Trajectory) {
            self.trajectory = trajectory
            pointsBySegment = trajectory.segments.map { segment in
                Self.isChronological(segment.points)
                    ? segment.points
                    : segment.points.sorted { $0.timestamp < $1.timestamp }
            }
        }

        static func isChronological(_ points: [TrajectoryPoint]) -> Bool {
            guard points.count > 1 else { return true }
            for index in 1..<points.count
            where points[index].timestamp < points[index - 1].timestamp {
                return false
            }
            return true
        }
    }

    public static func resolve(
        _ trajectories: [Trajectory],
        configuration: TrajectoryConflictConfiguration = .init(),
        reusingConflicts previousConflicts: [TrajectoryConflict] = [],
        changedTrajectoryIDs: Set<String>? = nil
    ) -> TrajectoryResolution {
        let ordered = trajectories.sorted { $0.id < $1.id }
        #if DEBUG && !SWIFT_PACKAGE
        let prepared = PerformanceDiagnostics.measure(
            "TrajectoryConflictResolver.prepare",
            metadata: "trajectories=\(ordered.count)"
        ) {
            ordered.map(PreparedTrajectory.init)
        }
        #else
        let prepared = ordered.map(PreparedTrajectory.init)
        #endif
        let currentIDs = Set(ordered.map(\.id))
        var conflicts: [TrajectoryConflict] = previousConflicts.filter {
            guard let changedTrajectoryIDs else { return false }
            return currentIDs.contains($0.winnerTrajectoryID) && currentIDs.contains($0.suppressedTrajectoryID)
                && !changedTrajectoryIDs.contains($0.winnerTrajectoryID)
                && !changedTrajectoryIDs.contains($0.suppressedTrajectoryID)
        }
        var comparedPairCount = 0
        let chronological = prepared.sorted {
            let left = $0.trajectory
            let right = $1.trajectory
            return left.startTime == right.startTime
                ? left.id < right.id : left.startTime < right.startTime
        }
        if chronological.count > 1 {
            for leftIndex in 0..<(chronological.count - 1) {
                for rightIndex in (leftIndex + 1)..<chronological.count {
                    if chronological[rightIndex].trajectory.startTime
                        > chronological[leftIndex].trajectory.endTime {
                        break
                    }
                    if let changedTrajectoryIDs,
                       !changedTrajectoryIDs.contains(chronological[leftIndex].trajectory.id),
                       !changedTrajectoryIDs.contains(chronological[rightIndex].trajectory.id) { continue }
                    comparedPairCount += 1
                    if let conflict = conflict(
                        between: chronological[leftIndex], and: chronological[rightIndex],
                        configuration: configuration) {
                        conflicts.append(conflict)
                    }
                }
            }
        }
        conflicts.sort {
            if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
            if $0.suppressedTrajectoryID != $1.suppressedTrajectoryID {
                return $0.suppressedTrajectoryID < $1.suppressedTrajectoryID
            }
            return $0.winnerTrajectoryID < $1.winnerTrajectoryID
        }
        return materialize(
            ordered, conflicts: conflicts, comparedPairCount: comparedPairCount)
    }

    public static func materialize(
        _ trajectories: [Trajectory],
        conflicts: [TrajectoryConflict],
        comparedPairCount: Int,
        adjustingPoints adjust: ((inout [ResolvedTrajectoryPoint]) -> Void)? = nil
    ) -> TrajectoryResolution {
        let context = MaterializationContext(trajectories, conflicts: conflicts)
        var points: [ResolvedTrajectoryPoint] = []
        points.reserveCapacity(context.ordered.reduce(0) { $0 + $1.quality.pointCount })
        for trajectory in context.ordered {
            points.append(contentsOf: context.resolvedPoints(for: trajectory))
        }
        points.sort(by: Self.precedes)
        adjust?(&points)
        return TrajectoryResolution(trajectories: context.ordered,
                                    conflicts: context.orderedConflicts,
                                    points: points,
                                    comparedPairCount: comparedPairCount)
    }

    public static func forEachMaterializedTrajectory(
        _ trajectories: [Trajectory],
        conflicts: [TrajectoryConflict],
        _ body: (Trajectory, [ResolvedTrajectoryPoint]) throws -> Void
    ) rethrows {
        let context = MaterializationContext(trajectories, conflicts: conflicts)
        for trajectory in context.ordered {
            var points = context.resolvedPoints(for: trajectory)
            points.sort(by: Self.precedes)
            try body(trajectory, points)
        }
    }

    private static func precedes(_ left: ResolvedTrajectoryPoint,
                                 _ right: ResolvedTrajectoryPoint) -> Bool {
        if left.point.timestamp != right.point.timestamp {
            return left.point.timestamp < right.point.timestamp
        }
        if left.trajectoryID != right.trajectoryID { return left.trajectoryID < right.trajectoryID }
        return left.point.id < right.point.id
    }

    private struct MaterializationContext {
        let ordered: [Trajectory]
        let orderedConflicts: [TrajectoryConflict]
        let conflictsByLoser: [String: [TrajectoryConflict]]
        let preferenceRank: [String: Int]
        let sourceByID: [String: TrajectorySource]

        init(_ trajectories: [Trajectory], conflicts: [TrajectoryConflict]) {
            ordered = trajectories.sorted { $0.id < $1.id }
            orderedConflicts = conflicts.sorted {
                if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
                if $0.suppressedTrajectoryID != $1.suppressedTrajectoryID {
                    return $0.suppressedTrajectoryID < $1.suppressedTrajectoryID
                }
                return $0.winnerTrajectoryID < $1.winnerTrajectoryID
            }
            conflictsByLoser = Dictionary(
                grouping: orderedConflicts, by: \.suppressedTrajectoryID)
            preferenceRank = Dictionary(ordered.sorted {
                TrajectoryConflictResolver.prefers($0, over: $1)
            }.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            sourceByID = Dictionary(ordered.map { ($0.id, $0.source) }, uniquingKeysWith: { first, _ in first })
        }

        func resolvedPoints(for trajectory: Trajectory) -> [ResolvedTrajectoryPoint] {
            TrajectoryConflictResolver.resolvedPoints(
                for: trajectory, conflicts: conflictsByLoser[trajectory.id] ?? [],
                preferenceRank: preferenceRank, sourceByID: sourceByID)
        }
    }

    private static func conflict(
        between preparedLeft: PreparedTrajectory, and preparedRight: PreparedTrajectory,
        configuration: TrajectoryConflictConfiguration
    ) -> TrajectoryConflict? {
        let left = preparedLeft.trajectory
        let right = preparedRight.trajectory
        let overlapStart = max(left.startTime, right.startTime)
        let overlapEnd = min(left.endTime, right.endTime)
        let overlapDuration = overlapEnd.timeIntervalSince(overlapStart)
        guard overlapDuration >= configuration.minimumOverlapDuration else { return nil }
        let shorterDuration = min(left.quality.duration, right.quality.duration)
        guard shorterDuration > 0 else { return nil }
        let overlapRatio = min(1, overlapDuration / shorterDuration)
        guard overlapRatio >= configuration.minimumOverlapRatio else { return nil }

        let leftPoints = points(in: preparedLeft, from: overlapStart, through: overlapEnd)
        let rightPoints = points(in: preparedRight, from: overlapStart, through: overlapEnd)
        let probes = sampled(
            leftPoints.count <= rightPoints.count ? leftPoints : rightPoints,
            maximumCount: configuration.maximumProbeCount)
        let comparison = leftPoints.count <= rightPoints.count ? preparedRight : preparedLeft
        guard probes.count >= 2 else { return nil }
        let distances = probes.compactMap { probe -> Double? in
            guard let coordinate = interpolatedCoordinate(
                in: comparison, at: probe.timestamp,
                maximumGap: configuration.maximumInterpolationGap) else { return nil }
            return GeoMath.distanceMeters(
                from: (probe.latitude, probe.longitude), to: coordinate)
        }
        guard distances.count >= 2 else { return nil }
        let matchingRatio = Double(distances.filter {
            $0 <= configuration.matchingDistanceMeters
        }.count) / Double(probes.count)
        let sortedDistances = distances.sorted()
        let median = sortedDistances[sortedDistances.count / 2]
        guard matchingRatio >= configuration.minimumMatchingPointRatio,
              median <= configuration.maximumMedianDistanceMeters else { return nil }

        let preferred = preferredTrajectory(left, right)
        let loser = preferred.id == left.id ? right : left
        return TrajectoryConflict(
            winnerTrajectoryID: preferred.id, suppressedTrajectoryID: loser.id,
            startTime: overlapStart, endTime: overlapEnd, overlapRatio: overlapRatio,
            matchingPointRatio: matchingRatio, medianDistanceMeters: median)
    }

    private static func preferredTrajectory(_ left: Trajectory,
                                            _ right: Trajectory) -> Trajectory {
        prefers(left, over: right) ? left : right
    }

    private static func prefers(_ left: Trajectory, over right: Trajectory) -> Bool {
        let leftScore = selectionScore(left)
        let rightScore = selectionScore(right)
        return leftScore == rightScore ? left.id < right.id : leftScore > rightScore
    }

    private static func selectionScore(_ trajectory: Trajectory) -> Double {
        Double(trajectory.displayPriority)
            + trajectory.confidence * 50
            + trajectory.quality.accuratePointRatio * 20
            + min(10, log2(Double(max(1, trajectory.quality.pointCount))))
    }

    private static func resolvedPoints(for trajectory: Trajectory,
                                       conflicts: [TrajectoryConflict],
                                       preferenceRank: [String: Int],
                                       sourceByID: [String: TrajectorySource]) -> [ResolvedTrajectoryPoint] {
        trajectory.segments.flatMap { segment in
            let ordered = segment.points.sorted {
                $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
            }
            let suppressors = ordered.map { point in
                conflicts.filter { $0.startTime <= point.timestamp && point.timestamp <= $0.endTime }
                    .map(\.winnerTrajectoryID).min {
                        (preferenceRank[$0] ?? Int.max) < (preferenceRank[$1] ?? Int.max)
                    }
            }
            let hasSuppressedPoint = suppressors.contains { $0 != nil }
            var pieceIndex = 0
            var previousWasSuppressed = false
            return ordered.enumerated().map { index, point in
                let suppressor = suppressors[index]
                if suppressor == nil, previousWasSuppressed { pieceIndex += 1 }
                previousWasSuppressed = suppressor != nil
                let resolvedSegmentID = hasSuppressedPoint
                    ? "\(segment.id):visible:\(pieceIndex)" : segment.id
                return ResolvedTrajectoryPoint(
                    trajectoryID: trajectory.id, sessionID: segment.sessionID,
                    segmentID: resolvedSegmentID, source: trajectory.source,
                    point: point, confidence: segment.quality.confidence,
                    suppressedByTrajectoryID: suppressor,
                    suppressedBySource: suppressor.flatMap { sourceByID[$0] })
            }
        }
    }

    private static func points(in prepared: PreparedTrajectory, from start: Date,
                               through end: Date) -> [TrajectoryPoint] {
        var result: [TrajectoryPoint] = []
        for points in prepared.pointsBySegment {
            guard let first = points.first, let last = points.last,
                  first.timestamp <= end, last.timestamp >= start else { continue }
            var lower = 0
            var upper = points.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if points[middle].timestamp < start {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            let startIndex = lower
            upper = points.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if points[middle].timestamp <= end {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            result.append(contentsOf: points[startIndex..<lower])
        }
        if !PreparedTrajectory.isChronological(result) {
            result.sort { $0.timestamp < $1.timestamp }
        }
        return result
    }

    private static func sampled(_ points: [TrajectoryPoint], maximumCount: Int) -> [TrajectoryPoint] {
        guard maximumCount > 0, points.count > maximumCount else { return points }
        if maximumCount == 1 { return [points[points.count / 2]] }
        let last = points.count - 1
        return (0..<maximumCount).map { index in
            points[index * last / (maximumCount - 1)]
        }
    }

    private static func interpolatedCoordinate(in prepared: PreparedTrajectory, at time: Date,
                                               maximumGap: TimeInterval) -> (Double, Double)? {
        for points in prepared.pointsBySegment {
            guard let first = points.first, let last = points.last,
                  first.timestamp <= time, time <= last.timestamp else { continue }
            if time == first.timestamp { return (first.latitude, first.longitude) }
            if time == last.timestamp { return (last.latitude, last.longitude) }
            var low = 0
            var high = points.count - 1
            while high - low > 1 {
                let middle = (low + high) / 2
                if points[middle].timestamp <= time { low = middle } else { high = middle }
            }
            let left = points[low]
            let right = points[high]
            let span = right.timestamp.timeIntervalSince(left.timestamp)
            guard span > 0, span <= maximumGap else { return nil }
            let fraction = time.timeIntervalSince(left.timestamp) / span
            return (left.latitude + (right.latitude - left.latitude) * fraction,
                    left.longitude + (right.longitude - left.longitude) * fraction)
        }
        return nil
    }
}
