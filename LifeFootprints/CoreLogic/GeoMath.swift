import Foundation
import CoreLocation

public enum GeoMath {

    public static func distanceMeters(from a: (lat: Double, lon: Double), to b: (lat: Double, lon: Double)) -> Double {
        let radius = 6371000.0
        let dLat = (b.lat - a.lat) * .pi / 180
        let dLon = (b.lon - a.lon) * .pi / 180
        let la1 = a.lat * .pi / 180
        let la2 = b.lat * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(la1) * cos(la2) * sin(dLon / 2) * sin(dLon / 2)
        return radius * 2 * atan2(sqrt(h), sqrt(1 - h))
    }

    public static func isValid(latitude: Double, longitude: Double) -> Bool {
        abs(latitude) <= 90 && abs(longitude) <= 180
    }

    public static func topClusters(
        _ pts: [(lat: Double, lon: Double)],
        cellDegrees: Double = 0.005,
        topN: Int = 5
    ) -> [(lat: Double, lon: Double, count: Int)] {
        var cells: [String: (latSum: Double, lonSum: Double, count: Int)] = [:]
        for p in pts {
            let key = "\(Int((p.lat / cellDegrees).rounded()))_\(Int((p.lon / cellDegrees).rounded()))"
            var c = cells[key, default: (0, 0, 0)]
            c.latSum += p.lat
            c.lonSum += p.lon
            c.count += 1
            cells[key] = c
        }
        return cells.values
            .sorted { $0.count > $1.count }
            .prefix(topN)
            .map { (lat: $0.latSum / Double($0.count), lon: $0.lonSum / Double($0.count), count: $0.count) }
    }
}

public struct DedupeIndex {
    private struct GridKey: Hashable {
        let day: Int
        let latitudeCell: Int
        let longitudeCell: Int
    }

    private var grid: [GridKey: [(Double, Double)]] = [:]
    private let cell = 0.001

    public init() {}

    private func key(_ day: Int, _ lat: Double, _ lon: Double) -> GridKey {
        GridKey(day: day,
                latitudeCell: Int((lat / cell).rounded()),
                longitudeCell: Int((lon / cell).rounded()))
    }

    public mutating func add(day: Int, lat: Double, lon: Double) {
        grid[key(day, lat, lon), default: []].append((lat, lon))
    }

    public func hasNearby(day: Int, lat: Double, lon: Double, withinMeters: Double) -> Bool {
        let range = Int(ceil(withinMeters / 110_000 / cell))
        for dx in -range...range {
            for dy in -range...range {
                if let bucket = grid[key(day, lat + Double(dx) * cell, lon + Double(dy) * cell)] {
                    for (blat, blon) in bucket
                    where GeoMath.distanceMeters(from: (lat, lon), to: (blat, blon)) <= withinMeters {
                        return true
                    }
                }
            }
        }
        return false
    }
}

public func catmullRom(a: CLLocationCoordinate2D, b: CLLocationCoordinate2D,
                       c: CLLocationCoordinate2D, d: CLLocationCoordinate2D,
                       t: Double) -> CLLocationCoordinate2D {
    let t2 = t * t
    let t3 = t2 * t
    let lat = 0.5 * ((2 * b.latitude) + (-a.latitude + c.latitude) * t
        + (2 * a.latitude - 5 * b.latitude + 4 * c.latitude - d.latitude) * t2
        + (-a.latitude + 3 * b.latitude - 3 * c.latitude + d.latitude) * t3)
    let lon = 0.5 * ((2 * b.longitude) + (-a.longitude + c.longitude) * t
        + (2 * a.longitude - 5 * b.longitude + 4 * c.longitude - d.longitude) * t2
        + (-a.longitude + 3 * b.longitude - 3 * c.longitude + d.longitude) * t3)
    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

public func smoothTrail(_ coords: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
    guard coords.count > 2 else { return coords }
    var result: [CLLocationCoordinate2D] = []
    result.reserveCapacity(coords.count * 2)
    result.append(coords[0])
    for i in 0..<(coords.count - 1) {
        let b = coords[i]
        let c = coords[i + 1]
        let a = coords[max(i - 1, 0)]
        let d = coords[min(i + 2, coords.count - 1)]
        let dist = GeoMath.distanceMeters(from: (b.latitude, b.longitude),
                                          to: (c.latitude, c.longitude))
        if dist > 20_000 {
            for k in 1...5 {
                result.append(catmullRom(a: a, b: b, c: c, d: d, t: Double(k) / 6))
            }
        }
        result.append(c)
    }
    return result
}

public struct TrailPoint: Equatable, Sendable {
    public let lat: Double
    public let lon: Double
    public let t: TimeInterval
    public let source: TrajectorySource
    public let trajectoryID: String?
    public let sessionID: String?
    public let segmentID: String?
    public let horizontalAccuracy: Double?
    public let confidence: Double
    public let originalPointID: String?

    public init(lat: Double, lon: Double, t: TimeInterval,
                source: TrajectorySource = .inferred,
                trajectoryID: String? = nil, sessionID: String? = nil,
                segmentID: String? = nil, horizontalAccuracy: Double? = nil,
                confidence: Double = 0.5, originalPointID: String? = nil) {
        self.lat = lat
        self.lon = lon
        self.t = t
        self.source = source
        self.trajectoryID = trajectoryID
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.horizontalAccuracy = horizontalAccuracy
        self.confidence = min(1, max(0, confidence))
        self.originalPointID = originalPointID
    }

    fileprivate func sharesBoundary(with other: TrailPoint) -> Bool {
        guard source == other.source else { return false }
        let hasBoundary = trajectoryID != nil || other.trajectoryID != nil ||
            sessionID != nil || other.sessionID != nil ||
            segmentID != nil || other.segmentID != nil
        guard hasBoundary else { return true }
        return trajectoryID == other.trajectoryID &&
            sessionID == other.sessionID && segmentID == other.segmentID
    }
}

private struct TrailSegment {
    let aIndex: Int
    let bIndex: Int
}

public struct TrailIndexQueryStats: Equatable, Sendable {
    public let totalSegmentCount: Int
    public let indexedCandidateCount: Int
    public let containingCandidateCount: Int
}

private struct TrailSegmentTimeIndex {
    private struct Entry {
        let start: TimeInterval
        let end: TimeInterval
        let segmentIndex: Int
    }

    private static let bucketWidth: TimeInterval = 300
    private static let maximumBucketedSpan: TimeInterval = 1_200

    private let buckets: [Int64: [Entry]]
    private let longEntries: [Entry]
    private let maximumSpan: TimeInterval

    init(segments: [TrailSegment], points: [TrailPoint], maximumSpan: TimeInterval) {
        self.maximumSpan = maximumSpan
        var builtBuckets: [Int64: [Entry]] = [:]
        var builtLongEntries: [Entry] = []
        for (segmentIndex, segment) in segments.enumerated() {
            let start = points[segment.aIndex].t
            let end = points[segment.bIndex].t
            let entry = Entry(start: start, end: end, segmentIndex: segmentIndex)
            if end - start <= Self.maximumBucketedSpan {
                let startBucket = Self.bucket(for: start)
                let endBucket = Self.bucket(for: end)
                for bucket in startBucket...endBucket {
                    builtBuckets[bucket, default: []].append(entry)
                }
            } else {
                builtLongEntries.append(entry)
            }
        }
        buckets = builtBuckets
        longEntries = builtLongEntries.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.segmentIndex < $1.segmentIndex
        }
    }

    func candidates(containing time: TimeInterval) -> (indices: [Int], indexedCount: Int) {
        let bucketEntries = buckets[Self.bucket(for: time)] ?? []
        var indices: [Int] = []
        indices.reserveCapacity(bucketEntries.count + 4)
        for entry in bucketEntries where entry.start <= time && entry.end >= time {
            indices.append(entry.segmentIndex)
        }

        let lower = lowerBound(for: time - maximumSpan)
        let upper = upperBound(for: time)
        if lower < upper {
            for entry in longEntries[lower..<upper] where entry.end >= time {
                indices.append(entry.segmentIndex)
            }
        }
        return (indices, bucketEntries.count + max(0, upper - lower))
    }

    private static func bucket(for time: TimeInterval) -> Int64 {
        Int64(floor(time / bucketWidth))
    }

    private func lowerBound(for time: TimeInterval) -> Int {
        var low = 0
        var high = longEntries.count
        while low < high {
            let mid = low + (high - low) / 2
            if longEntries[mid].start < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func upperBound(for time: TimeInterval) -> Int {
        var low = 0
        var high = longEntries.count
        while low < high {
            let mid = low + (high - low) / 2
            if longEntries[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

fileprivate struct TrailLocationMatch {
    let lat: Double
    let lon: Double
    let time: TimeInterval
    let source: TrajectorySource
    let trajectoryID: String?
    let sessionID: String?
    let segmentID: String?
    let confidence: Double
}

struct TrailSnapQueryContext {
    fileprivate struct SpatialKey: Hashable {
        let latitudeBits: UInt64
        let longitudeBits: UInt64
    }

    fileprivate enum CachedSpatialMatch {
        case match(TrailLocationMatch, Double)
        case noMatch
    }

    fileprivate var spatialMatches: [SpatialKey: CachedSpatialMatch] = [:]
    private(set) var spatialCacheHits = 0
    private(set) var spatialCacheMisses = 0

    fileprivate mutating func cachedSpatialMatch(
        lat: Double, lon: Double,
        build: () -> (match: TrailLocationMatch, distance: Double)?
    ) -> (match: TrailLocationMatch, distance: Double)? {
        let key = SpatialKey(latitudeBits: lat.bitPattern, longitudeBits: lon.bitPattern)
        if let cached = spatialMatches[key] {
            spatialCacheHits += 1
            switch cached {
            case let .match(match, distance): return (match, distance)
            case .noMatch: return nil
            }
        }
        spatialCacheMisses += 1
        let result = build()
        if spatialMatches.count >= 4_096 { spatialMatches.removeAll(keepingCapacity: true) }
        if let result {
            spatialMatches[key] = .match(result.match, result.distance)
        } else {
            spatialMatches[key] = .noMatch
        }
        return result
    }
}

public struct TrailIndex {
    private static let maximumInterpolationSpan: TimeInterval = 7_200
    private static let segmentSpatialCell = 0.0005
    private static let maximumSegmentSpatialCells = 512

    private struct GridKey: Hashable {
        let latitudeCell: Int
        let longitudeCell: Int
        let latitudeNegativeZero: Bool
        let longitudeNegativeZero: Bool
    }

    private struct SegmentSpatialKey: Hashable {
        let latitudeCell: Int
        let longitudeCell: Int
    }

    public let points: [TrailPoint]
    private let grid: [GridKey: [Int]]
    private let segments: [TrailSegment]
    private let segmentSpatialGrid: [SegmentSpatialKey: [Int]]
    private let largeSpatialSegments: [Int]
    private let polarSpatialSegments: [Int]
    private let segmentTimeIndex: TrailSegmentTimeIndex

    public init(points: [TrailPoint]) {
        self.points = points.sorted { $0.t < $1.t }
        var grid: [GridKey: [Int]] = [:]
        for (i, p) in self.points.enumerated() {
            grid[Self.key(p.lat, p.lon), default: []].append(i)
        }
        self.grid = grid

        let indexedPoints = self.points
        var builtSegments: [TrailSegment] = []
        var builtSpatialGrid: [SegmentSpatialKey: [Int]] = [:]
        var builtLargeSpatialSegments: [Int] = []
        var builtPolarSpatialSegments: [Int] = []
        struct Boundary: Hashable {
            let source: TrajectorySource
            let trajectory: String?
            let session: String?
            let segment: String?
        }
        let boundaryGroups = Dictionary(grouping: indexedPoints.indices) { index in
            let point = indexedPoints[index]
            return Boundary(source: point.source, trajectory: point.trajectoryID,
                            session: point.sessionID, segment: point.segmentID)
        }
        for group in boundaryGroups.values {
            let ordered = group.sorted { indexedPoints[$0].t < indexedPoints[$1].t }
            if ordered.count > 1 {
                for i in 0..<(ordered.count - 1) {
                    let aIndex = ordered[i], bIndex = ordered[i + 1]
                    let a = indexedPoints[aIndex], b = indexedPoints[bIndex]
                    guard a.sharesBoundary(with: b) else { continue }
                    let dt = b.t - a.t
                    guard dt > 0, dt <= Self.maximumInterpolationSpan else { continue }
                    let distance = GeoMath.distanceMeters(from: (a.lat, a.lon), to: (b.lat, b.lon))
                    if a.source != .inferred {
                        guard TrackConnectionPolicy.decision(source: a.source, elapsed: dt, distance: distance,
                            accuracy: max(a.horizontalAccuracy ?? 0, b.horizontalAccuracy ?? 0)).isConnected else { continue }
                    } else {
                        let plausibleDistance = min(20_000, max(2_000, dt * 15))
                        guard distance <= plausibleDistance else { continue }
                    }
                    let segmentIndex = builtSegments.count
                    builtSegments.append(TrailSegment(aIndex: aIndex, bIndex: bIndex))
                    if max(abs(a.lat), abs(b.lat)) >= 85 {
                        builtPolarSpatialSegments.append(segmentIndex)
                    }
                    let latitudeCells = Self.spatialCellRange(a.lat, b.lat)
                    let longitudeCells = Self.spatialCellRange(a.lon, b.lon)
                    let cellCount = latitudeCells.count * longitudeCells.count
                    if cellCount <= Self.maximumSegmentSpatialCells {
                        for latitudeCell in latitudeCells {
                            for longitudeCell in longitudeCells {
                                builtSpatialGrid[SegmentSpatialKey(
                                    latitudeCell: latitudeCell,
                                    longitudeCell: longitudeCell), default: []]
                                    .append(segmentIndex)
                            }
                        }
                    } else {
                        builtLargeSpatialSegments.append(segmentIndex)
                    }
                }
            }
        }
        self.segments = builtSegments
        self.segmentSpatialGrid = builtSpatialGrid
        self.largeSpatialSegments = builtLargeSpatialSegments
        self.polarSpatialSegments = builtPolarSpatialSegments
        self.segmentTimeIndex = TrailSegmentTimeIndex(
            segments: builtSegments, points: indexedPoints,
            maximumSpan: Self.maximumInterpolationSpan)
    }

    private static func key(_ lat: Double, _ lon: Double) -> GridKey {
        let latitudeCell = (lat * 500).rounded()
        let longitudeCell = (lon * 500).rounded()
        return GridKey(
            latitudeCell: Int(latitudeCell),
            longitudeCell: Int(longitudeCell),
            latitudeNegativeZero: latitudeCell == 0 && latitudeCell.sign == .minus,
            longitudeNegativeZero: longitudeCell == 0 && longitudeCell.sign == .minus)
    }

    private static func spatialCellRange(_ first: Double, _ second: Double)
        -> ClosedRange<Int> {
        let lower = Int(floor(min(first, second) / segmentSpatialCell))
        let upper = Int(floor(max(first, second) / segmentSpatialCell))
        return lower...upper
    }

    public func nearest(to lat: Double, lon: Double, within maxMeters: Double) -> (lat: Double, lon: Double, distance: Double)? {
        var best: (Double, Double, Double)?
        let cell = 0.002
        let range = Int(ceil(maxMeters / 111_000 / cell)) + 1
        for dx in -range...range {
            for dy in -range...range {
                guard let idxs = grid[Self.key(lat + Double(dx) * cell, lon + Double(dy) * cell)] else { continue }
                for i in idxs {
                    let p = points[i]
                    let d = GeoMath.distanceMeters(from: (lat, lon), to: (p.lat, p.lon))
                    if d <= maxMeters, best == nil || d < best!.2 {
                        best = (p.lat, p.lon, d)
                    }
                }
            }
        }
        return best
    }

    public func nearestOnRoute(to lat: Double, lon: Double, within maxMeters: Double)
        -> (lat: Double, lon: Double, distance: Double, time: TimeInterval)? {
        guard let detailed = nearestOnRouteMatch(to: lat, lon: lon, within: maxMeters) else { return nil }
        return (detailed.match.lat, detailed.match.lon, detailed.distance, detailed.match.time)
    }

    fileprivate func nearestOnRouteMatch(to lat: Double, lon: Double, within maxMeters: Double)
        -> (match: TrailLocationMatch, distance: Double)? {
        guard !segments.isEmpty else { return nil }
        let latitudeDelta = maxMeters / 110_000
        let maximumAbsoluteLatitude = min(
            89.999_999,
            max(abs(lat - latitudeDelta), abs(lat + latitudeDelta)))
        let longitudeMetersPerDegree = max(
            1, 110_000 * cos(maximumAbsoluteLatitude * .pi / 180))
        let longitudeDelta = maxMeters / longitudeMetersPerDegree
        let latitudeCells = Self.spatialCellRange(lat - latitudeDelta, lat + latitudeDelta)
        let longitudeCells = Self.spatialCellRange(lon - longitudeDelta, lon + longitudeDelta)
        var candidates = Set<Int>(minimumCapacity: 256)
        let (queryCellCount, overflow) = latitudeCells.count.multipliedReportingOverflow(
            by: longitudeCells.count)
        if overflow || queryCellCount > 65_536 {
            if abs(lat) - latitudeDelta >= 85 {
                candidates.formUnion(polarSpatialSegments)
            } else {
                candidates.formUnion(segments.indices)
            }
        } else {
            for latitudeCell in latitudeCells {
                for longitudeCell in longitudeCells {
                    if let ids = segmentSpatialGrid[SegmentSpatialKey(
                        latitudeCell: latitudeCell, longitudeCell: longitudeCell)] {
                        candidates.formUnion(ids)
                    }
                }
            }
        }
        candidates.formUnion(largeSpatialSegments)
        var best: (segmentIndex: Int, lat: Double, lon: Double,
                   time: TimeInterval, distance: Double)?
        for id in candidates {
            let segment = segments[id]
            let aLat = points[segment.aIndex].lat
            let aLon = points[segment.aIndex].lon
            let aTime = points[segment.aIndex].t
            let bLat = points[segment.bIndex].lat
            let bLon = points[segment.bIndex].lon
            let bTime = points[segment.bIndex].t
            let meanLat = (lat + aLat + bLat) / 3 * .pi / 180
            let metersPerLon = max(1, 111_320 * cos(meanLat))
            let ax = (aLon - lon) * metersPerLon
            let ay = (aLat - lat) * 111_320
            let bx = (bLon - lon) * metersPerLon
            let by = (bLat - lat) * 111_320
            let vx = bx - ax, vy = by - ay
            let lengthSquared = vx * vx + vy * vy
            let fraction = lengthSquared > 0
                ? min(1, max(0, -(ax * vx + ay * vy) / lengthSquared)) : 0
            let projectedLat = aLat + (bLat - aLat) * fraction
            let projectedLon = aLon + (bLon - aLon) * fraction
            let distance = GeoMath.distanceMeters(from: (lat, lon),
                                                  to: (projectedLat, projectedLon))
            if distance <= maxMeters, best == nil || distance < best!.distance {
                best = (id, projectedLat, projectedLon,
                        aTime + (bTime - aTime) * fraction, distance)
            }
        }
        guard let best else { return nil }
        let segment = segments[best.segmentIndex]
        let a = points[segment.aIndex]
        return (TrailLocationMatch(
            lat: best.lat, lon: best.lon, time: best.time,
            source: a.source,
            trajectoryID: a.trajectoryID,
            sessionID: a.sessionID,
            segmentID: a.segmentID,
            confidence: min(a.confidence, points[segment.bIndex].confidence)), best.distance)
    }

    public func interpolate(at time: TimeInterval) -> (lat: Double, lon: Double)? {
        guard let match = interpolateMatch(at: time) else { return nil }
        return (match.lat, match.lon)
    }

    fileprivate func interpolateMatch(
        at time: TimeInterval,
        onQuery: ((TrailIndexQueryStats) -> Void)? = nil
    ) -> TrailLocationMatch? {
        guard points.count >= 2 else { return nil }
        guard let first = points.first, let last = points.last else { return nil }
        guard time >= first.t, time <= last.t else { return nil }
        if time == first.t { return locationMatch(at: first) }
        if time == last.t { return locationMatch(at: last) }

        let query = segmentTimeIndex.candidates(containing: time)
        onQuery?(TrailIndexQueryStats(
            totalSegmentCount: segments.count,
            indexedCandidateCount: query.indexedCount,
            containingCandidateCount: query.indices.count))
        let candidates = query.indices
        var selectedIndex: Int?
        var selectedConfidence = -Double.infinity
        for index in candidates {
            let segment = segments[index]
            guard points[segment.bIndex].t - points[segment.aIndex].t <=
                    TrackConnectionPolicy.maximumPhotoInterpolationInterval else { continue }
            let confidence = min(points[segment.aIndex].confidence,
                                 points[segment.bIndex].confidence)
            if confidence > selectedConfidence ||
                (confidence == selectedConfidence && index < (selectedIndex ?? .max)) {
                selectedIndex = index
                selectedConfidence = confidence
            }
        }
        guard let selectedIndex else { return nil }
        let segment = segments[selectedIndex]
        let a = points[segment.aIndex]
        let b = points[segment.bIndex]
        guard a.sharesBoundary(with: b) else { return nil }
        let span = b.t - a.t
        guard span > 0, span <= TrackConnectionPolicy.maximumPhotoInterpolationInterval else { return nil }
        let k = (time - a.t) / span
        return TrailLocationMatch(
            lat: a.lat + (b.lat - a.lat) * k,
            lon: a.lon + (b.lon - a.lon) * k,
            time: time, source: a.source,
            trajectoryID: a.trajectoryID,
            sessionID: a.sessionID,
            segmentID: a.segmentID,
            confidence: min(a.confidence, b.confidence))
    }

    public func interpolationQueryStats(at time: TimeInterval) -> TrailIndexQueryStats {
        let query = segmentTimeIndex.candidates(containing: time)
        return TrailIndexQueryStats(
            totalSegmentCount: segments.count,
            indexedCandidateCount: query.indexedCount,
            containingCandidateCount: query.indices.count)
    }

    private func locationMatch(at point: TrailPoint) -> TrailLocationMatch {
        TrailLocationMatch(lat: point.lat, lon: point.lon, time: point.t,
                           source: point.source, trajectoryID: point.trajectoryID,
                           sessionID: point.sessionID, segmentID: point.segmentID,
                           confidence: point.confidence)
    }
}

public enum TrailMatchKind: Equatable, Sendable {
    case exact
    case snapped
    case interpolated
    case kept
}

public struct TrailSnapResult: Equatable, Sendable {
    public let kind: TrailMatchKind
    public let lat: Double
    public let lon: Double
    public let trajectoryID: String?
    public let sessionID: String?
    public let segmentID: String?
    public let source: TrajectorySource?
    public let confidence: Double
    public let distance: Double?
    public let timeDelta: TimeInterval?

    public init(kind: TrailMatchKind, lat: Double, lon: Double,
                trajectoryID: String? = nil, sessionID: String? = nil,
                segmentID: String? = nil, source: TrajectorySource? = nil,
                confidence: Double = 0, distance: Double? = nil,
                timeDelta: TimeInterval? = nil) {
        self.kind = kind
        self.lat = lat
        self.lon = lon
        self.trajectoryID = trajectoryID
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.source = source
        self.confidence = min(1, max(0, confidence))
        self.distance = distance
        self.timeDelta = timeDelta
    }
}

public func snapPhotoToTrailResult(lat: Double, lon: Double, time: TimeInterval,
                                   trails: TrailIndex?,
                                   onTemporalQuery: ((TrailIndexQueryStats) -> Void)? = nil)
    -> TrailSnapResult {
    var queryContext = TrailSnapQueryContext()
    return snapPhotoToTrailResult(
        lat: lat, lon: lon, time: time, trails: trails,
        queryContext: &queryContext, onTemporalQuery: onTemporalQuery)
}

func snapPhotoToTrailResult(lat: Double, lon: Double, time: TimeInterval,
                            trails: TrailIndex?,
                            queryContext: inout TrailSnapQueryContext,
                            onTemporalQuery: ((TrailIndexQueryStats) -> Void)? = nil)
    -> TrailSnapResult {
    guard let trails else { return TrailSnapResult(kind: .kept, lat: lat, lon: lon) }
    let valid = GeoMath.isValid(latitude: lat, longitude: lon)
    if valid {
        if let p = trails.interpolateMatch(at: time, onQuery: onTemporalQuery) {
            let d = GeoMath.distanceMeters(from: (lat, lon), to: (p.lat, p.lon))
            if d <= 60 { return matchResult(.exact, p, distance: d, photoTime: time) }
            if d <= 500 { return matchResult(.snapped, p, distance: d, photoTime: time) }
        }
        let near = queryContext.cachedSpatialMatch(lat: lat, lon: lon) {
            if let exact = trails.nearestOnRouteMatch(to: lat, lon: lon, within: 60) {
                return exact
            }
            for radius in [125.0, 250.0, 500.0] {
                if let snapped = trails.nearestOnRouteMatch(
                    to: lat, lon: lon, within: radius) {
                    return snapped
                }
            }
            return nil
        }
        if let near {
            let kind: TrailMatchKind = near.distance <= 60 ? .exact : .snapped
            return matchResult(kind, near.match, distance: near.distance, photoTime: time)
        }
        return TrailSnapResult(kind: .kept, lat: lat, lon: lon)
    }
    if let p = trails.interpolateMatch(at: time, onQuery: onTemporalQuery) {
        return matchResult(.interpolated, p, distance: nil, photoTime: time)
    }
    return TrailSnapResult(kind: .kept, lat: lat, lon: lon)
}

private func matchResult(_ kind: TrailMatchKind, _ match: TrailLocationMatch,
                         distance: Double?, photoTime: TimeInterval) -> TrailSnapResult {
    TrailSnapResult(kind: kind, lat: match.lat, lon: match.lon,
                    trajectoryID: match.trajectoryID, sessionID: match.sessionID,
                    segmentID: match.segmentID, source: match.source,
                    confidence: match.confidence, distance: distance,
                    timeDelta: abs(photoTime - match.time))
}

public func snapPhotoToTrail(lat: Double, lon: Double, time: TimeInterval,
                             trails: TrailIndex?) -> (lat: Double, lon: Double) {
    let result = snapPhotoToTrailResult(lat: lat, lon: lon, time: time, trails: trails)
    return (result.lat, result.lon)
}
