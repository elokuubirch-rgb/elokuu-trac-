import Foundation
import CoreLocation

struct EstimatedRouteLine: Identifiable {
    let id: String
    let coordinates: [CLLocationCoordinate2D]
    let isSolid: Bool
    var isToday = false
    var isMetro = false
    let label: String
    let labelCoordinate: CLLocationCoordinate2D
    let fingerprint: UInt64
    let gapKey: ConnectorGapKey
}

struct RouteCompletionSettings: Sendable {
    var enabled = true
    var hidden: Set<ConnectorGapKey> = []
}

enum MetroGapEstimator {
    private enum Outcome {
        case metro(MetroTrip)
        case tunnel(TunnelCrossing)
        case departure
        case connector
        case none
    }

    private struct GapKey: Hashable {
        let start: Int64
        let end: Int64
    }

    private final class OutcomeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [GapKey: Outcome] = [:]
        private let limit = 2_000

        func value(for key: GapKey) -> Outcome? {
            lock.lock()
            defer { lock.unlock() }
            return values[key]
        }

        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            values.removeAll()
        }

        func store(_ outcome: Outcome, for key: GapKey) {
            lock.lock()
            defer { lock.unlock() }
            if values.count >= limit { values.removeAll(keepingCapacity: true) }
            values[key] = outcome
        }
    }

    private static let cache = OutcomeCache()

    nonisolated static func clearCache() { cache.removeAll() }
    private static let maximumGapsPerPass = 400

    nonisolated static func estimate(
        snapshots: [FootprintSnapshot],
        includes: (FootprintSnapshot) -> Bool,
        presentationSystem: CoordinateReferenceSystem,
        completion: RouteCompletionSettings = RouteCompletionSettings()
    ) throws -> [EstimatedRouteLine] {
        guard completion.enabled else { return [] }
        var gaps: [(from: FootprintSnapshot, to: FootprintSnapshot)] = []
        var previous: FootprintSnapshot?
        for (offset, snapshot) in snapshots.enumerated() {
            if offset.isMultiple(of: 1_024) { try Task.checkCancellation() }
            guard includes(snapshot), !MapLayerSemantics.isIsolatedRecordingEvent(snapshot) else { continue }
            if let previous {
                let gap = snapshot.t.timeIntervalSince(previous.t)
                if gap >= TunnelGapInference.minimumGap,
                   GeoMath.distanceMeters(from: (previous.lat, previous.lon),
                                          to: (snapshot.lat, snapshot.lon)) >= TunnelGapInference.minimumStraightDistance {
                    gaps.append((previous, snapshot))
                }
            }
            previous = snapshot
        }
        guard !gaps.isEmpty else { return [] }
        let intervals = MotionIntervalStore.shared.intervals()
        var lines: [EstimatedRouteLine] = []
        for (offset, gap) in gaps.suffix(maximumGapsPerPass).enumerated() {
            if offset.isMultiple(of: 8) { try Task.checkCancellation() }
            let from = MetroFix(latitude: gap.from.lat, longitude: gap.from.lon,
                                time: gap.from.t.timeIntervalSince1970)
            let to = MetroFix(latitude: gap.to.lat, longitude: gap.to.lon,
                              time: gap.to.t.timeIntervalSince1970)
            let key = GapKey(start: Int64(from.time.rounded()), end: Int64(to.time.rounded()))
            var outcome = resolve(key: key, from: from, to: to, intervals: intervals)
            if case .none = outcome,
               to.time - from.time > LocationFilterConfiguration().gapProfile(for: .standard).maximumTimeGap,
               DepartureGapInference.infer(from: GapFix(latitude: from.latitude, longitude: from.longitude, time: from.time),
                                           to: GapFix(latitude: to.latitude, longitude: to.longitude, time: to.time),
                                           intervals: intervals) != nil {
                outcome = .departure
            }
            if let line = line(for: outcome, key: key, from: from, to: to,
                               presentationSystem: presentationSystem) {
                lines.append(line)
            }
        }
        return ConnectorGapFilter.visible(lines, hidden: completion.hidden, enabled: true, key: \.gapKey)
    }

    private nonisolated static func resolve(key: GapKey, from: MetroFix, to: MetroFix,
                                            intervals: [MotionActivityInterval]) -> Outcome {
        if let cached = cache.value(for: key) { return cached }
        let outcome: Outcome
        if let network = RegionAssets.shared.metro.value(latitude: from.latitude, longitude: from.longitude),
           let trip = MetroTripInference.infer(network: network, from: from, to: to) {
            outcome = .metro(trip)
        } else if let network = RegionAssets.shared.tunnels.value(latitude: from.latitude, longitude: from.longitude),
                  let crossing = TunnelGapInference.infer(
                    network: network,
                    from: GapFix(latitude: from.latitude, longitude: from.longitude, time: from.time),
                    to: GapFix(latitude: to.latitude, longitude: to.longitude, time: to.time),
                    mode: travelMode(from: from.time, to: to.time, intervals: intervals)) {
            outcome = .tunnel(crossing)
        } else if MetroTripInference.isPlausibleConnector(from: from, to: to) {
            outcome = .connector
        } else {
            outcome = .none
        }
        if case .none = outcome { return outcome }
        cache.store(outcome, for: key)
        return outcome
    }

    private nonisolated static func travelMode(from: TimeInterval, to: TimeInterval,
                                               intervals: [MotionActivityInterval]) -> GapTravelMode {
        var seconds: [MotionActivityKind: TimeInterval] = [:]
        for interval in intervals where interval.kind.isMovement {
            let overlap = min(interval.end, to) - max(interval.start, from)
            if overlap > 0 { seconds[interval.kind, default: 0] += overlap }
        }
        return seconds.max(by: { $0.value < $1.value }).map { GapTravelMode($0.key) } ?? .unknown
    }

    private nonisolated static func line(
        for outcome: Outcome, key: GapKey, from: MetroFix, to: MetroFix,
        presentationSystem: CoordinateReferenceSystem
    ) -> EstimatedRouteLine? {
        let canonical: [MetroCoordinate]
        let isSolid: Bool
        let label: String
        switch outcome {
        case .none:
            return nil
        case .departure:
            canonical = [MetroCoordinate(latitude: from.latitude, longitude: from.longitude),
                         MetroCoordinate(latitude: to.latitude, longitude: to.longitude)]
            isSolid = false
            label = ""
        case .tunnel(let crossing):
            canonical = crossing.coordinates
            isSolid = true
            label = crossing.name
        case .connector:
            canonical = [MetroCoordinate(latitude: from.latitude, longitude: from.longitude),
                         MetroCoordinate(latitude: to.latitude, longitude: to.longitude)]
            isSolid = false
            label = "估算 · \(minutes(to.time - from.time)) 分钟"
        case .metro(let trip):
            var merged: [MetroCoordinate] = []
            for leg in trip.legs {
                for coordinate in leg.coordinates where merged.last != coordinate {
                    merged.append(coordinate)
                }
            }
            canonical = [MetroCoordinate(latitude: from.latitude, longitude: from.longitude)]
                + merged
                + [MetroCoordinate(latitude: to.latitude, longitude: to.longitude)]
            isSolid = true
            label = "\(trip.lineNames.joined(separator: " → ")) · \(trip.stationsPassed) 站 · \(minutes(trip.durationSeconds)) 分钟"
        }
        let displayed = canonical.map { coordinate -> CLLocationCoordinate2D in
            let value = MapCoordinatePresentation.display(
                CoordinateValue(latitude: coordinate.latitude, longitude: coordinate.longitude),
                targetSystem: presentationSystem)
            return CLLocationCoordinate2D(latitude: value.latitude, longitude: value.longitude)
        }
        var fingerprint: UInt64 = 14_695_981_039_346_656_037
        for component in [UInt64(bitPattern: key.start), UInt64(bitPattern: key.end),
                          UInt64(displayed.count), isSolid ? 1 : 0, UInt64(label.hashValue.magnitude)] {
            fingerprint ^= component
            fingerprint &*= 1_099_511_628_211
        }
        var line = EstimatedRouteLine(
            id: "estimated:\(key.start):\(key.end)", coordinates: displayed, isSolid: isSolid,
            label: label, labelCoordinate: midpoint(of: displayed), fingerprint: fingerprint,
            gapKey: ConnectorGapKey(start: key.start, end: key.end))
        if case .metro = outcome { line.isMetro = true }
        line.isToday = Date(timeIntervalSince1970: TimeInterval(key.end))
            >= Calendar.current.startOfDay(for: Date())
        return line
    }

    private nonisolated static func minutes(_ seconds: TimeInterval) -> Int {
        max(1, Int((seconds / 60).rounded()))
    }

    private nonisolated static func midpoint(of coordinates: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D {
        guard coordinates.count >= 2 else { return coordinates.first ?? CLLocationCoordinate2D() }
        var lengths: [Double] = []
        var total = 0.0
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            let length = GeoMath.distanceMeters(from: (a.latitude, a.longitude), to: (b.latitude, b.longitude))
            lengths.append(length)
            total += length
        }
        var remaining = total / 2
        for (index, length) in lengths.enumerated() {
            if remaining <= length, length > 0 {
                let fraction = remaining / length
                let a = coordinates[index]
                let b = coordinates[index + 1]
                return CLLocationCoordinate2D(
                    latitude: a.latitude + (b.latitude - a.latitude) * fraction,
                    longitude: a.longitude + (b.longitude - a.longitude) * fraction)
            }
            remaining -= length
        }
        return coordinates[coordinates.count / 2]
    }
}
