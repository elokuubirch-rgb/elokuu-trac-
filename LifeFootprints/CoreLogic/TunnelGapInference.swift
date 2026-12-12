import Foundation

public struct GapFix: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let accuracy: Double
    public let time: TimeInterval

    public init(latitude: Double, longitude: Double, accuracy: Double = 0, time: TimeInterval) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.time = time
    }
}

public enum GapTravelMode: String, Equatable, Sendable {
    case walking, cycling, automotive, unknown

    public var maximumSpeed: Double {
        switch self {
        case .walking: return 3.5
        case .cycling: return 12
        case .automotive, .unknown: return 42
        }
    }

    public init(_ kind: MotionActivityKind) {
        switch kind {
        case .walking, .running: self = .walking
        case .cycling: self = .cycling
        case .automotive: self = .automotive
        case .stationary, .unknown: self = .unknown
        }
    }
}

public struct Tunnel: Sendable {
    public let name: String
    public let isRoad: Bool
    public let oneway: Bool
    public let meters: Double
    public let coordinates: [MetroCoordinate]
    let minLatitude: Double
    let maxLatitude: Double
    let minLongitude: Double
    let maxLongitude: Double
}

public struct TunnelNetwork: Sendable {
    public let tunnels: [Tunnel]

    private struct RawTunnel: Decodable {
        let n: String
        let k: String
        let o: Bool
        let m: Double
        let c: [Double]
    }

    private struct Raw: Decodable { let tunnels: [RawTunnel] }

    public init?(data: Data) {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        var built: [Tunnel] = []
        for item in raw.tunnels where item.c.count >= 4 {
            var coordinates: [MetroCoordinate] = []
            var index = 0
            while index + 1 < item.c.count {
                if GeoMath.isValid(latitude: item.c[index], longitude: item.c[index + 1]) {
                    coordinates.append(MetroCoordinate(latitude: item.c[index], longitude: item.c[index + 1]))
                }
                index += 2
            }
            guard coordinates.count >= 2 else { continue }
            built.append(Tunnel(
                name: item.n, isRoad: item.k == "road", oneway: item.o, meters: item.m, coordinates: coordinates,
                minLatitude: coordinates.map(\.latitude).min() ?? 0, maxLatitude: coordinates.map(\.latitude).max() ?? 0,
                minLongitude: coordinates.map(\.longitude).min() ?? 0, maxLongitude: coordinates.map(\.longitude).max() ?? 0))
        }
        guard !built.isEmpty else { return nil }
        tunnels = built
    }
}

public struct TunnelCrossing: Equatable, Sendable {
    public let name: String
    public let meters: Double
    public let coordinates: [MetroCoordinate]
}

public enum TunnelGapInference {
    public static let minimumGap: TimeInterval = 8
    public static let maximumGap: TimeInterval = 20 * 60
    public static let minimumRadius = 120.0
    public static let accuracyFactor = 1.5
    public static let minimumSpeed = 0.3
    public static let detourRatio = 2.5
    public static let detourAllowance = 300.0
    public static let minimumStraightDistance = 40.0
    public static let minimumTunnelPortion = 30.0
    public static let vehicleSpeed = 8.0

    public static func radius(for accuracy: Double) -> Double {
        max(minimumRadius, (accuracy.isFinite && accuracy > 0 ? accuracy : 0) * accuracyFactor)
    }

    public static func infer(network: TunnelNetwork, from: GapFix, to: GapFix,
                             mode: GapTravelMode = .unknown) -> TunnelCrossing? {
        guard GeoMath.isValid(latitude: from.latitude, longitude: from.longitude),
              GeoMath.isValid(latitude: to.latitude, longitude: to.longitude) else { return nil }
        let duration = to.time - from.time
        guard duration >= minimumGap, duration <= maximumGap else { return nil }
        let straight = GeoMath.distanceMeters(from: (from.latitude, from.longitude), to: (to.latitude, to.longitude))
        guard straight >= minimumStraightDistance else { return nil }
        let radiusA = radius(for: from.accuracy)
        let radiusB = radius(for: to.accuracy)
        let origin = from.latitude
        let frame = Frame(latitude: origin)
        let pointA = frame.point(latitude: from.latitude, longitude: from.longitude)
        let pointB = frame.point(latitude: to.latitude, longitude: to.longitude)
        let degreesLatitude = max(radiusA, radiusB) / 110_540
        let degreesLongitude = max(radiusA, radiusB) / (111_320 * max(0.2, cos(origin * .pi / 180)))
        let vehicle = mode == .automotive || straight / duration > vehicleSpeed
        var best: (cost: Double, crossing: TunnelCrossing)?
        for tunnel in network.tunnels {
            guard tunnel.isRoad || !vehicle, near(tunnel, from, degreesLatitude, degreesLongitude),
                  near(tunnel, to, degreesLatitude, degreesLongitude) else { continue }
            var orientations = [tunnel.coordinates]
            if !tunnel.oneway { orientations.append(tunnel.coordinates.reversed()) }
            for coordinates in orientations {
                guard let candidate = evaluate(coordinates, name: tunnel.name, frame: frame, pointA: pointA, pointB: pointB,
                                               from: from, to: to, radiusA: radiusA, radiusB: radiusB,
                                               straight: straight, duration: duration, mode: mode) else { continue }
                if best == nil || candidate.cost < best!.cost { best = candidate }
            }
        }
        return best?.crossing
    }

    private static func near(_ tunnel: Tunnel, _ fix: GapFix, _ dLat: Double, _ dLon: Double) -> Bool {
        fix.latitude >= tunnel.minLatitude - dLat && fix.latitude <= tunnel.maxLatitude + dLat
            && fix.longitude >= tunnel.minLongitude - dLon && fix.longitude <= tunnel.maxLongitude + dLon
    }

    private struct Frame {
        let latitude: Double
        let metersPerDegreeLongitude: Double

        init(latitude: Double) {
            self.latitude = latitude
            metersPerDegreeLongitude = 111_320 * cos(latitude * .pi / 180)
        }

        func point(latitude lat: Double, longitude lon: Double) -> (x: Double, y: Double) {
            ((lon) * metersPerDegreeLongitude, (lat - latitude) * 110_540)
        }
    }

    private struct Projection {
        let distance: Double
        let along: Double
        let segment: Int
        let fraction: Double
    }

    private static func project(_ point: (x: Double, y: Double), onto path: [(x: Double, y: Double)],
                                cumulative: [Double]) -> Projection {
        var best = Projection(distance: .infinity, along: 0, segment: 0, fraction: 0)
        for index in 0..<(path.count - 1) {
            let a = path[index]
            let b = path[index + 1]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            let fraction = lengthSquared > 0
                ? min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared)) : 0
            let distance = hypot(point.x - (a.x + dx * fraction), point.y - (a.y + dy * fraction))
            if distance < best.distance {
                best = Projection(distance: distance, along: cumulative[index] + sqrt(lengthSquared) * fraction,
                                  segment: index, fraction: fraction)
            }
        }
        return best
    }

    private static func evaluate(_ coordinates: [MetroCoordinate], name: String, frame: Frame,
                                 pointA: (x: Double, y: Double), pointB: (x: Double, y: Double),
                                 from: GapFix, to: GapFix, radiusA: Double, radiusB: Double,
                                 straight: Double, duration: TimeInterval, mode: GapTravelMode)
        -> (cost: Double, crossing: TunnelCrossing)? {
        let path = coordinates.map { frame.point(latitude: $0.latitude, longitude: $0.longitude) }
        var cumulative = [0.0]
        for index in 1..<path.count {
            cumulative.append(cumulative[index - 1] + hypot(path[index].x - path[index - 1].x,
                                                           path[index].y - path[index - 1].y))
        }
        let length = cumulative[cumulative.count - 1]
        let a = project(pointA, onto: path, cumulative: cumulative)
        let b = project(pointB, onto: path, cumulative: cumulative)
        guard a.distance <= radiusA, b.distance <= radiusB, a.along <= radiusA, length - b.along <= radiusB,
              b.along - a.along >= minimumTunnelPortion else { return nil }
        let pathLength = a.distance + (b.along - a.along) + b.distance
        let speed = pathLength / duration
        guard speed >= minimumSpeed, speed <= mode.maximumSpeed,
              pathLength <= detourRatio * straight + detourAllowance else { return nil }
        func coordinate(_ projection: Projection) -> MetroCoordinate {
            let start = coordinates[projection.segment]
            let end = coordinates[projection.segment + 1]
            return MetroCoordinate(
                latitude: start.latitude + (end.latitude - start.latitude) * projection.fraction,
                longitude: start.longitude + (end.longitude - start.longitude) * projection.fraction)
        }
        var line = [MetroCoordinate(latitude: from.latitude, longitude: from.longitude), coordinate(a)]
        for index in 0..<coordinates.count where cumulative[index] > a.along && cumulative[index] < b.along {
            line.append(coordinates[index])
        }
        line.append(coordinate(b))
        line.append(MetroCoordinate(latitude: to.latitude, longitude: to.longitude))
        let cost = a.distance + b.distance + a.along + (length - b.along)
        return (cost, TunnelCrossing(name: name, meters: pathLength, coordinates: line))
    }
}
