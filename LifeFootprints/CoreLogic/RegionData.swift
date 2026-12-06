import Foundation

public struct RegionCity: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let nameEn: String
    public let bbox: [Double]
    public let files: [String: String]
    public let sha256: [String: String]
    public let bytes: [String: Int]

    public var totalBytes: Int { bytes.values.reduce(0, +) }

    public init(id: String, name: String, nameEn: String, bbox: [Double], files: [String: String],
                sha256: [String: String], bytes: [String: Int]) {
        self.id = id
        self.name = name
        self.nameEn = nameEn
        self.bbox = bbox
        self.files = files
        self.sha256 = sha256
        self.bytes = bytes
    }
}

public struct RegionIndex: Codable, Equatable, Sendable {
    public let version: Int
    public let updated: String
    public let cities: [RegionCity]

    public static let supportedVersion = 1
    public static let fileKinds = ["metro", "tunnels", "signals"]

    public static func decode(_ data: Data) -> RegionIndex? {
        guard let raw = try? JSONDecoder().decode(RegionIndex.self, from: data),
              raw.version == supportedVersion else { return nil }
        let valid = raw.cities.filter(isValid)
        guard !valid.isEmpty else { return nil }
        return RegionIndex(version: raw.version, updated: raw.updated, cities: valid)
    }

    static func isValid(_ city: RegionCity) -> Bool {
        guard isSafeID(city.id), city.bbox.count == 4, city.bbox.allSatisfy(\.isFinite),
              city.bbox[0] < city.bbox[2], city.bbox[1] < city.bbox[3],
              GeoMath.isValid(latitude: city.bbox[0], longitude: city.bbox[1]),
              GeoMath.isValid(latitude: city.bbox[2], longitude: city.bbox[3]),
              !city.files.isEmpty else { return false }
        for (kind, path) in city.files {
            guard fileKinds.contains(kind), path == "cities/\(city.id)/\(kind).json",
                  let hash = city.sha256[kind], hash.count == 64,
                  hash.allSatisfy({ $0.isHexDigit }) else { return false }
        }
        return true
    }

    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 40 && id.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

public struct RegionLocalCity: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let nameEn: String
    public let bbox: [Double]
    public var updated: TimeInterval
    public var sha256: [String: String]
    public var bytes: [String: Int]

    public var totalBytes: Int { bytes.values.reduce(0, +) }

    public init(id: String, name: String, nameEn: String, bbox: [Double], updated: TimeInterval,
                sha256: [String: String], bytes: [String: Int]) {
        self.id = id
        self.name = name
        self.nameEn = nameEn
        self.bbox = bbox
        self.updated = updated
        self.sha256 = sha256
        self.bytes = bytes
    }
}

public struct RegionLocalState: Codable, Equatable, Sendable {
    public var indexFetchedAt: TimeInterval?
    public var cities: [String: RegionLocalCity] = [:]

    public init(indexFetchedAt: TimeInterval? = nil, cities: [String: RegionLocalCity] = [:]) {
        self.indexFetchedAt = indexFetchedAt
        self.cities = cities
    }
}

public enum RegionPicker {
    public static func contains(_ bbox: [Double], latitude: Double, longitude: Double) -> Bool {
        bbox.count == 4 && latitude >= bbox[0] && latitude <= bbox[2]
            && longitude >= bbox[1] && longitude <= bbox[3]
    }

    public static func pick(latitude: Double, longitude: Double, boxes: [(id: String, bbox: [Double])]) -> String? {
        guard GeoMath.isValid(latitude: latitude, longitude: longitude) else { return nil }
        var best: (id: String, distance: Double)?
        for box in boxes where contains(box.bbox, latitude: latitude, longitude: longitude) {
            let center = ((box.bbox[0] + box.bbox[2]) / 2, (box.bbox[1] + box.bbox[3]) / 2)
            let distance = GeoMath.distanceMeters(from: (latitude, longitude), to: center)
            if best == nil || distance < best!.distance || (distance == best!.distance && box.id < best!.id) {
                best = (box.id, distance)
            }
        }
        return best?.id
    }

    public static func pick(latitude: Double, longitude: Double, in index: RegionIndex) -> RegionCity? {
        guard let id = pick(latitude: latitude, longitude: longitude,
                            boxes: index.cities.map { ($0.id, $0.bbox) }) else { return nil }
        return index.cities.first { $0.id == id }
    }
}

public enum RegionSync {
    public static func pendingKinds(for city: RegionCity, local: RegionLocalCity?,
                                    fileExists: (String) -> Bool) -> [String] {
        city.files.keys.sorted().filter { kind in
            guard let expected = city.sha256[kind] else { return false }
            guard let stored = local?.sha256[kind], fileExists(kind) else { return true }
            return !matches(expected: expected, actual: stored)
        }
    }

    public static func matches(expected: String, actual: String) -> Bool {
        expected.lowercased() == actual.lowercased()
    }
}

public enum RegionSchedule {
    public static let indexLifetime: TimeInterval = 7 * 24 * 3600
    public static let minimumAttemptSpacing: TimeInterval = 10 * 60

    public static func indexIsStale(fetchedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let fetchedAt, now >= fetchedAt else { return true }
        return now - fetchedAt >= indexLifetime
    }

    public static func mayAttempt(lastAttempt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let lastAttempt, now >= lastAttempt else { return true }
        return now - lastAttempt >= minimumAttemptSpacing
    }
}

public enum RegionMirrors {
    public static let repository = "elokuubirch-rgb/trace-map-data"
    public static let branch = "data"

    public static func urls(path: String) -> [URL] {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return [
            "https://cdn.jsdelivr.net/gh/\(repository)@\(branch)/\(trimmed)",
            "https://raw.githubusercontent.com/\(repository)/\(branch)/\(trimmed)"
        ].compactMap(URL.init(string:))
    }
}
