import Foundation

public struct MetroCoordinate: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public struct MetroNetwork: Sendable {
    public struct Line: Sendable {
        public let ref: String
        public let name: String
        public let stopStations: [Int]
        public let stopAlong: [Double]
        public let shapeLatitudes: [Double]
        public let shapeLongitudes: [Double]
        public let shapeAlong: [Double]
    }

    public let stationNames: [String]
    public let stationLatitudes: [Double]
    public let stationLongitudes: [Double]
    public let lines: [Line]
    let nodeOffsets: [Int]
    let nodeCount: Int
    let nodeLine: [Int]
    let nodeStop: [Int]
    let stationNodes: [[Int]]

    private struct RawStation: Decodable {
        let name: String
        let lat: Double
        let lon: Double
    }

    private struct RawStop: Decodable {
        let station: Int
        let along: Double
    }

    private struct RawLine: Decodable {
        let ref: String
        let name: String
        let stops: [RawStop]
        let shape: [[Double]]
        let shapeAlong: [Double]
    }

    private struct Raw: Decodable {
        let stations: [RawStation]
        let lines: [RawLine]
    }

    public init?(data: Data) {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        var built: [Line] = []
        for line in raw.lines {
            guard line.shape.count >= 2, line.shape.count == line.shapeAlong.count,
                  line.shape.allSatisfy({ $0.count >= 2 }) else { continue }
            let stops = line.stops
                .filter { $0.station >= 0 && $0.station < raw.stations.count }
                .sorted { $0.along < $1.along }
            guard stops.count >= 2 else { continue }
            built.append(Line(
                ref: line.ref, name: line.name,
                stopStations: stops.map(\.station), stopAlong: stops.map(\.along),
                shapeLatitudes: line.shape.map { $0[0] }, shapeLongitudes: line.shape.map { $0[1] },
                shapeAlong: line.shapeAlong))
        }
        guard !built.isEmpty, !raw.stations.isEmpty else { return nil }
        stationNames = raw.stations.map(\.name)
        stationLatitudes = raw.stations.map(\.lat)
        stationLongitudes = raw.stations.map(\.lon)
        lines = built
        var offsets: [Int] = []
        var total = 0
        var lineOfNode: [Int] = []
        var stopOfNode: [Int] = []
        var perStation = [[Int]](repeating: [], count: raw.stations.count)
        for (lineIndex, line) in built.enumerated() {
            offsets.append(total)
            for (stopIndex, station) in line.stopStations.enumerated() {
                perStation[station].append(total)
                lineOfNode.append(lineIndex)
                stopOfNode.append(stopIndex)
                total += 1
            }
        }
        nodeOffsets = offsets
        nodeCount = total
        nodeLine = lineOfNode
        nodeStop = stopOfNode
        stationNodes = perStation
    }

    public func stations(near latitude: Double, longitude: Double,
                         within radius: Double, limit: Int) -> [(station: Int, distance: Double)] {
        var found: [(station: Int, distance: Double)] = []
        for index in stationNames.indices where !stationNodes[index].isEmpty {
            let distance = GeoMath.distanceMeters(
                from: (latitude, longitude),
                to: (stationLatitudes[index], stationLongitudes[index]))
            if distance <= radius { found.append((index, distance)) }
        }
        found.sort { $0.distance < $1.distance }
        return Array(found.prefix(limit))
    }

    public func slice(lineIndex: Int, fromAlong: Double, toAlong: Double) -> [MetroCoordinate] {
        let line = lines[lineIndex]
        let lower = min(fromAlong, toAlong)
        let upper = max(fromAlong, toAlong)
        var result: [MetroCoordinate] = [coordinate(line, at: lower)]
        var index = firstIndex(line, greaterThan: lower)
        while index < line.shapeAlong.count, line.shapeAlong[index] < upper {
            result.append(MetroCoordinate(latitude: line.shapeLatitudes[index],
                                          longitude: line.shapeLongitudes[index]))
            index += 1
        }
        result.append(coordinate(line, at: upper))
        return fromAlong <= toAlong ? result : result.reversed()
    }

    private func firstIndex(_ line: Line, greaterThan value: Double) -> Int {
        var low = 0
        var high = line.shapeAlong.count
        while low < high {
            let mid = (low + high) / 2
            if line.shapeAlong[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func coordinate(_ line: Line, at along: Double) -> MetroCoordinate {
        let next = firstIndex(line, greaterThan: along)
        if next <= 0 {
            return MetroCoordinate(latitude: line.shapeLatitudes[0], longitude: line.shapeLongitudes[0])
        }
        if next >= line.shapeAlong.count {
            let last = line.shapeAlong.count - 1
            return MetroCoordinate(latitude: line.shapeLatitudes[last], longitude: line.shapeLongitudes[last])
        }
        let previous = next - 1
        let span = line.shapeAlong[next] - line.shapeAlong[previous]
        let fraction = span > 0 ? (along - line.shapeAlong[previous]) / span : 0
        return MetroCoordinate(
            latitude: line.shapeLatitudes[previous]
                + (line.shapeLatitudes[next] - line.shapeLatitudes[previous]) * fraction,
            longitude: line.shapeLongitudes[previous]
                + (line.shapeLongitudes[next] - line.shapeLongitudes[previous]) * fraction)
    }
}
