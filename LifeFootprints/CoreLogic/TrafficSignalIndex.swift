import Foundation

public struct TrafficSignalIndex: Sendable {
    public static let cellDegrees = 0.002
    public static let searchRadius = 200.0

    private struct Cell: Hashable, Sendable {
        let row: Int
        let column: Int
    }

    private let cells: [Cell: [(Double, Double)]]
    public let count: Int

    public init(coordinates: [Double]) {
        var built: [Cell: [(Double, Double)]] = [:]
        var total = 0
        var index = 0
        while index + 1 < coordinates.count {
            let latitude = coordinates[index]
            let longitude = coordinates[index + 1]
            index += 2
            guard GeoMath.isValid(latitude: latitude, longitude: longitude) else { continue }
            built[Self.cell(latitude, longitude), default: []].append((latitude, longitude))
            total += 1
        }
        cells = built
        count = total
    }

    public init?(data: Data) {
        struct Raw: Decodable { let signals: [Double] }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data), raw.signals.count >= 2 else { return nil }
        self.init(coordinates: raw.signals)
    }

    private static func cell(_ latitude: Double, _ longitude: Double) -> Cell {
        Cell(row: Int((latitude / cellDegrees).rounded(.down)),
             column: Int((longitude / cellDegrees).rounded(.down)))
    }

    public func nearestDistance(lat: Double, lon: Double) -> Double? {
        guard GeoMath.isValid(latitude: lat, longitude: lon) else { return nil }
        let center = Self.cell(lat, lon)
        var nearest = Double.infinity
        for row in (center.row - 1)...(center.row + 1) {
            for column in (center.column - 1)...(center.column + 1) {
                guard let signals = cells[Cell(row: row, column: column)] else { continue }
                for signal in signals {
                    nearest = min(nearest, GeoMath.distanceMeters(from: (lat, lon), to: signal))
                }
            }
        }
        return nearest <= Self.searchRadius ? nearest : nil
    }
}
