import Foundation

public struct MetroFix: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let time: TimeInterval

    public init(latitude: Double, longitude: Double, time: TimeInterval) {
        self.latitude = latitude
        self.longitude = longitude
        self.time = time
    }
}

public struct MetroCoarseSample: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let accuracy: Double
    public let time: TimeInterval

    public init(latitude: Double, longitude: Double, accuracy: Double, time: TimeInterval) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.time = time
    }
}

public struct MetroLeg: Equatable, Sendable {
    public let lineRef: String
    public let lineName: String
    public let fromStation: String
    public let toStation: String
    public let stationsPassed: Int
    public let meters: Double
    public let coordinates: [MetroCoordinate]
}

public struct MetroTrip: Equatable, Sendable {
    public let legs: [MetroLeg]
    public let totalMeters: Double
    public let stationsPassed: Int
    public let durationSeconds: TimeInterval

    public var entryStation: String { legs.first?.fromStation ?? "" }
    public var exitStation: String { legs.last?.toStation ?? "" }
    public var stationSequence: [String] {
        guard let first = legs.first else { return [] }
        return [first.fromStation] + legs.map(\.toStation)
    }
    public var lineNames: [String] { legs.map(\.lineName) }
}

public enum MetroTripInference {
    public static let stationRadius: Double = 400
    public static let transferPenalty: Double = 1_500
    public static let walkWeight: Double = 2
    public static let minimumGap: TimeInterval = 2 * 60
    public static let maximumGap: TimeInterval = 120 * 60
    public static let minimumSpeed: Double = 4
    public static let maximumSpeed: Double = 25
    public static let connectorMaximumSpeed: Double = 40
    public static let connectorMinimumDistance: Double = 800
    static let maximumCandidateStations = 6
    static let fitScale: Double = 200
    static let fitRatioCap: Double = 3

    public static func isPlausibleGap(from: MetroFix, to: MetroFix) -> Bool {
        let gap = to.time - from.time
        return gap >= minimumGap && gap <= maximumGap
    }

    public static func isPlausibleConnector(from: MetroFix, to: MetroFix) -> Bool {
        guard isPlausibleGap(from: from, to: to) else { return false }
        let distance = GeoMath.distanceMeters(from: (from.latitude, from.longitude),
                                              to: (to.latitude, to.longitude))
        let speed = distance / (to.time - from.time)
        return distance > connectorMinimumDistance && speed >= minimumSpeed && speed <= connectorMaximumSpeed
    }

    public static func infer(network: MetroNetwork, from: MetroFix, to: MetroFix,
                             coarse: [MetroCoarseSample] = []) -> MetroTrip? {
        guard GeoMath.isValid(latitude: from.latitude, longitude: from.longitude),
              GeoMath.isValid(latitude: to.latitude, longitude: to.longitude),
              isPlausibleGap(from: from, to: to) else { return nil }
        let entries = network.stations(near: from.latitude, longitude: from.longitude,
                                       within: stationRadius, limit: maximumCandidateStations)
        let exits = network.stations(near: to.latitude, longitude: to.longitude,
                                     within: stationRadius, limit: maximumCandidateStations)
        guard !entries.isEmpty, !exits.isEmpty else { return nil }
        let relevant = coarse.filter { $0.time >= from.time - 60 && $0.time <= to.time + 60 }
        var best: (cost: Double, trip: MetroTrip)?
        for entry in entries {
            let search = shortestPaths(network: network, entryStation: entry.station)
            for exit in exits where exit.station != entry.station {
                guard let target = bestNode(of: exit.station, in: network, distances: search.distances),
                      let trip = buildTrip(network: network, search: search, target: target,
                                           duration: to.time - from.time) else { continue }
                var cost = search.distances[target]
                cost += walkWeight * (entry.distance + exit.distance)
                cost += fitPenalty(trip: trip, samples: relevant)
                if best == nil || cost < best!.cost { best = (cost, trip) }
            }
        }
        guard let chosen = best?.trip, chosen.totalMeters > 0 else { return nil }
        let speed = chosen.totalMeters / chosen.durationSeconds
        guard speed >= minimumSpeed, speed <= maximumSpeed else { return nil }
        return chosen
    }

    private struct Search {
        var distances: [Double]
        var previous: [Int]
    }

    private static func shortestPaths(network: MetroNetwork, entryStation: Int) -> Search {
        let count = network.nodeCount
        var distances = [Double](repeating: .infinity, count: count)
        var previous = [Int](repeating: -1, count: count)
        var done = [Bool](repeating: false, count: count)
        for node in network.stationNodes[entryStation] { distances[node] = 0 }
        while true {
            var current = -1
            var currentDistance = Double.infinity
            for node in 0..<count where !done[node] && distances[node] < currentDistance {
                current = node
                currentDistance = distances[node]
            }
            if current < 0 { break }
            done[current] = true
            let lineIndex = network.nodeLine[current]
            let stop = network.nodeStop[current]
            let line = network.lines[lineIndex]
            let base = network.nodeOffsets[lineIndex]
            for neighborStop in [stop - 1, stop + 1] where neighborStop >= 0 && neighborStop < line.stopStations.count {
                let neighbor = base + neighborStop
                let step = abs(line.stopAlong[neighborStop] - line.stopAlong[stop])
                if currentDistance + step < distances[neighbor] {
                    distances[neighbor] = currentDistance + step
                    previous[neighbor] = current
                }
            }
            for neighbor in network.stationNodes[line.stopStations[stop]]
                where network.nodeLine[neighbor] != lineIndex {
                if currentDistance + transferPenalty < distances[neighbor] {
                    distances[neighbor] = currentDistance + transferPenalty
                    previous[neighbor] = current
                }
            }
        }
        return Search(distances: distances, previous: previous)
    }

    private static func bestNode(of station: Int, in network: MetroNetwork, distances: [Double]) -> Int? {
        var best: Int?
        for node in network.stationNodes[station] where distances[node].isFinite {
            if best == nil || distances[node] < distances[best!] { best = node }
        }
        return best
    }

    private static func buildTrip(network: MetroNetwork, search: Search, target: Int,
                                  duration: TimeInterval) -> MetroTrip? {
        var nodes: [Int] = [target]
        while search.previous[nodes[nodes.count - 1]] >= 0 {
            nodes.append(search.previous[nodes[nodes.count - 1]])
            if nodes.count > network.nodeCount { return nil }
        }
        nodes.reverse()
        var legs: [MetroLeg] = []
        var index = 0
        while index < nodes.count {
            let lineIndex = network.nodeLine[nodes[index]]
            var end = index
            while end + 1 < nodes.count, network.nodeLine[nodes[end + 1]] == lineIndex { end += 1 }
            let line = network.lines[lineIndex]
            let fromStop = network.nodeStop[nodes[index]]
            let toStop = network.nodeStop[nodes[end]]
            if fromStop != toStop {
                let fromAlong = line.stopAlong[fromStop]
                let toAlong = line.stopAlong[toStop]
                legs.append(MetroLeg(
                    lineRef: line.ref, lineName: line.name,
                    fromStation: network.stationNames[line.stopStations[fromStop]],
                    toStation: network.stationNames[line.stopStations[toStop]],
                    stationsPassed: abs(toStop - fromStop),
                    meters: abs(toAlong - fromAlong),
                    coordinates: network.slice(lineIndex: lineIndex, fromAlong: fromAlong, toAlong: toAlong)))
            }
            index = end + 1
        }
        guard !legs.isEmpty else { return nil }
        return MetroTrip(legs: legs, totalMeters: legs.reduce(0) { $0 + $1.meters },
                         stationsPassed: legs.reduce(0) { $0 + $1.stationsPassed },
                         durationSeconds: duration)
    }

    private static func fitPenalty(trip: MetroTrip, samples: [MetroCoarseSample]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var total = 0.0
        for sample in samples {
            var nearest = Double.infinity
            for leg in trip.legs {
                nearest = min(nearest, distance(from: sample, to: leg.coordinates))
            }
            let ratio = nearest / max(sample.accuracy, 100)
            total += fitScale * min(ratio, fitRatioCap)
        }
        return total
    }

    private static func distance(from sample: MetroCoarseSample, to polyline: [MetroCoordinate]) -> Double {
        guard let first = polyline.first else { return .infinity }
        let metersPerDegreeLatitude = 110_540.0
        let metersPerDegreeLongitude = 111_320.0 * cos(sample.latitude * .pi / 180)
        func point(_ coordinate: MetroCoordinate) -> (Double, Double) {
            ((coordinate.longitude - sample.longitude) * metersPerDegreeLongitude,
             (coordinate.latitude - sample.latitude) * metersPerDegreeLatitude)
        }
        var previous = point(first)
        var nearest = hypot(previous.0, previous.1)
        for coordinate in polyline.dropFirst() {
            let current = point(coordinate)
            let dx = current.0 - previous.0
            let dy = current.1 - previous.1
            let lengthSquared = dx * dx + dy * dy
            let fraction = lengthSquared > 0
                ? min(1, max(0, -(previous.0 * dx + previous.1 * dy) / lengthSquared)) : 0
            nearest = min(nearest, hypot(previous.0 + dx * fraction, previous.1 + dy * fraction))
            previous = current
        }
        return nearest
    }
}
