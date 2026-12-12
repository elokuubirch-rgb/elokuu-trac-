import Foundation

public struct MapTileKey: Hashable, Sendable {
    public let layer: String
    public let z: Int
    public let x: Int
    public let y: Int

    public init(layer: String, z: Int, x: Int, y: Int) {
        self.layer = layer
        self.z = z
        self.x = x
        self.y = y
    }

    public var cacheKey: String { "\(MapTileLayerID.sanitized(layer))/\(z)/\(x)/\(y)" }

    public func ancestor(levels: Int) -> MapTileKey? {
        guard levels >= 1, levels <= z else { return nil }
        return MapTileKey(layer: layer, z: z - levels, x: x >> levels, y: y >> levels)
    }

    public var unitOrigin: (x: Double, y: Double) {
        let n = Double(1 << z)
        return (Double(x) / n, Double(y) / n)
    }

    public var unitSize: Double { 1.0 / Double(1 << z) }
}

public enum MapTileLayerID {
    public static func sanitized(_ layer: String) -> String {
        String(layer.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    public static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    public static func custom(id: UUID, template: String) -> String {
        "custom-\(id.uuidString.lowercased())-\(stableHash(template))"
    }

    public static func mapTiler(_ mapID: String) -> String { "mt-\(mapID)" }
}

public struct MapTilerStyle: Hashable, Sendable {
    public let mapType: String
    public let mapID: String
    public let title: String

    public static let outdoorMapType = "topographic"
    public static let prefix = "maptiler:"

    public static let extras: [MapTilerStyle] = [
        MapTilerStyle(mapType: prefix + "topo-v2", mapID: "topo-v2", title: "地形"),
        MapTilerStyle(mapType: prefix + "winter-v2", mapID: "winter-v2", title: "冬季"),
        MapTilerStyle(mapType: prefix + "landscape-v4", mapID: "landscape-v4", title: "自然"),
        MapTilerStyle(mapType: prefix + "backdrop-v4", mapID: "backdrop-v4", title: "素底"),
        MapTilerStyle(mapType: prefix + "dataviz-v4", mapID: "dataviz-v4", title: "数据"),
    ]

    public static func extra(forMapType mapType: String) -> MapTilerStyle? {
        extras.first { $0.mapType == mapType }
    }

    public static func isTiled(_ mapType: String) -> Bool {
        mapType == outdoorMapType || extra(forMapType: mapType) != nil
    }

    public static func usesAppleBase(_ mapType: String) -> Bool {
        mapType == "standard" || mapType == "satellite"
    }
}

public enum MapTileZoom {
    public static func level(worldWidth: Double, zoomScale: Double, tilePoints: Double = 256,
                             minimum: Int, maximum: Int) -> Int {
        guard worldWidth > 0, zoomScale > 0, tilePoints > 0 else { return minimum }
        let raw = (log2(worldWidth * zoomScale / tilePoints)).rounded()
        return min(max(Int(raw), minimum), maximum)
    }
}

public enum MapTileGrid {
    public struct Cell: Hashable, Sendable {
        public let x: Int
        public let y: Int

        public init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }

    public static func cells(minX: Double, minY: Double, maxX: Double, maxY: Double,
                             z: Int, ring: Int, limit: Int) -> [Cell] {
        guard z >= 0, z <= 24, limit > 0, maxX >= minX, maxY >= minY else { return [] }
        let n = 1 << z
        let nd = Double(n)
        let x0 = Int((minX * nd).rounded(.down)) - ring
        let x1 = Int((maxX * nd).rounded(.down)) + ring
        let y0 = max(Int((minY * nd).rounded(.down)) - ring, 0)
        let y1 = min(Int((maxY * nd).rounded(.down)) + ring, n - 1)
        guard y0 <= y1, x1 - x0 < n * 2 else { return [] }
        let cx = (minX + maxX) / 2 * nd
        let cy = (minY + maxY) / 2 * nd
        var seen = Set<Cell>()
        var result: [(Cell, Double)] = []
        for y in y0...y1 {
            for x in x0...x1 {
                let wrapped = ((x % n) + n) % n
                let cell = Cell(x: wrapped, y: y)
                guard seen.insert(cell).inserted else { continue }
                let dx = Double(x) + 0.5 - cx
                let dy = Double(y) + 0.5 - cy
                result.append((cell, dx * dx + dy * dy))
            }
        }
        return result.sorted { $0.1 < $1.1 }.prefix(limit).map { $0.0 }
    }
}

public struct MapTileCacheFile: Equatable, Sendable {
    public let path: String
    public let bytes: Int64
    public let modified: Date

    public init(path: String, bytes: Int64, modified: Date) {
        self.path = path
        self.bytes = bytes
        self.modified = modified
    }
}

public enum MapTileCachePolicy {
    public static let capBytes: Int64 = 300 * 1_024 * 1_024

    public static func evictions(files: [MapTileCacheFile], capBytes: Int64 = capBytes,
                                 keepFraction: Double = 0.8) -> [String] {
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        guard total > capBytes else { return [] }
        let target = Int64(Double(capBytes) * keepFraction)
        var remaining = total
        var victims: [String] = []
        for file in files.sorted(by: { $0.modified < $1.modified }) {
            if remaining <= target { break }
            victims.append(file.path)
            remaining -= file.bytes
        }
        return victims
    }
}
