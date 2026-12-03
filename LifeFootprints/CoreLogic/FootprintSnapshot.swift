import Foundation

final class FootprintSnapshotMetadata: Sendable {
    let source: String
    let trajectoryID: String?
    let sessionID: String?
    let segmentID: String?
    let isSuppressedDuplicate: Bool
    let suppressedBySource: String?

    init(source: String, trajectoryID: String?, sessionID: String?, segmentID: String?,
         isSuppressedDuplicate: Bool, suppressedBySource: String?) {
        self.source = source
        self.trajectoryID = trajectoryID
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.isSuppressedDuplicate = isSuppressedDuplicate
        self.suppressedBySource = suppressedBySource
    }

    static let photo = simple(FootprintSource.photo.rawValue)
    static let csv = simple(FootprintSource.csv.rawValue)
    static let manual = simple(FootprintSource.manual.rawValue)
    static let gps = simple(FootprintSource.gps.rawValue)
    static let health = simple(FootprintSource.health.rawValue)

    private static func simple(_ source: String) -> FootprintSnapshotMetadata {
        FootprintSnapshotMetadata(
            source: source, trajectoryID: nil, sessionID: nil, segmentID: nil,
            isSuppressedDuplicate: false, suppressedBySource: nil)
    }

    static func standardIfAvailable(
        source: String, trajectoryID: String?, sessionID: String?, segmentID: String?,
        isSuppressedDuplicate: Bool, suppressedBySource: String?
    ) -> FootprintSnapshotMetadata? {
        guard trajectoryID == nil, sessionID == nil, segmentID == nil,
              !isSuppressedDuplicate, suppressedBySource == nil else { return nil }
        switch source {
        case FootprintSource.photo.rawValue: return .photo
        case FootprintSource.csv.rawValue: return .csv
        case FootprintSource.manual.rawValue: return .manual
        case FootprintSource.gps.rawValue: return .gps
        case FootprintSource.health.rawValue: return .health
        default: return nil
        }
    }
}

struct FootprintSnapshotMetadataKey: Hashable, Sendable {
    let source: String
    let trajectoryID: String?
    let sessionID: String?
    let segmentID: String?
    let isSuppressedDuplicate: Bool
    let suppressedBySource: String?
}

struct FootprintSnapshotMetadataPool {
    private var values: [FootprintSnapshotMetadataKey: FootprintSnapshotMetadata] = [:]

    var count: Int { values.count }

    mutating func metadata(
        source: String, trajectoryID: String?, sessionID: String?, segmentID: String?,
        isSuppressedDuplicate: Bool, suppressedBySource: String?
    ) -> FootprintSnapshotMetadata {
        if let standard = FootprintSnapshotMetadata.standardIfAvailable(
            source: source, trajectoryID: trajectoryID, sessionID: sessionID,
            segmentID: segmentID, isSuppressedDuplicate: isSuppressedDuplicate,
            suppressedBySource: suppressedBySource) {
            return standard
        }
        let key = FootprintSnapshotMetadataKey(
            source: source, trajectoryID: trajectoryID, sessionID: sessionID,
            segmentID: segmentID, isSuppressedDuplicate: isSuppressedDuplicate,
            suppressedBySource: suppressedBySource)
        if let existing = values[key] { return existing }
        let value = FootprintSnapshotMetadata(
            source: source, trajectoryID: trajectoryID, sessionID: sessionID,
            segmentID: segmentID, isSuppressedDuplicate: isSuppressedDuplicate,
            suppressedBySource: suppressedBySource)
        values[key] = value
        return value
    }
}

public struct FootprintSnapshot: Equatable, Sendable {
    public let lat: Double
    public let lon: Double
    public let t: Date
    private let metadata: FootprintSnapshotMetadata

    public var source: String { metadata.source }
    public var trajectoryID: String? { metadata.trajectoryID }
    public var sessionID: String? { metadata.sessionID }
    public var segmentID: String? { metadata.segmentID }
    public var isSuppressedDuplicate: Bool { metadata.isSuppressedDuplicate }
    public var suppressedBySource: String? { metadata.suppressedBySource }

    public init(lat: Double, lon: Double, t: Date, source: String = "csv",
                trajectoryID: String? = nil, sessionID: String? = nil,
                segmentID: String? = nil, isSuppressedDuplicate: Bool = false,
                suppressedBySource: String? = nil) {
        self.lat = lat
        self.lon = lon
        self.t = t
        self.metadata = FootprintSnapshotMetadata.standardIfAvailable(
            source: source, trajectoryID: trajectoryID, sessionID: sessionID,
            segmentID: segmentID, isSuppressedDuplicate: isSuppressedDuplicate,
            suppressedBySource: suppressedBySource) ?? FootprintSnapshotMetadata(
                source: source, trajectoryID: trajectoryID, sessionID: sessionID,
                segmentID: segmentID, isSuppressedDuplicate: isSuppressedDuplicate,
                suppressedBySource: suppressedBySource)
    }

    init(lat: Double, lon: Double, t: Date, metadata: FootprintSnapshotMetadata) {
        self.lat = lat
        self.lon = lon
        self.t = t
        self.metadata = metadata
    }

    public static func == (lhs: FootprintSnapshot, rhs: FootprintSnapshot) -> Bool {
        if lhs.lat != rhs.lat || lhs.lon != rhs.lon || lhs.t != rhs.t { return false }
        if lhs.metadata === rhs.metadata { return true }
        return lhs.source == rhs.source
            && lhs.trajectoryID == rhs.trajectoryID
            && lhs.sessionID == rhs.sessionID
            && lhs.segmentID == rhs.segmentID
            && lhs.isSuppressedDuplicate == rhs.isSuppressedDuplicate
            && lhs.suppressedBySource == rhs.suppressedBySource
    }
}

public func snapshotStats(_ snaps: [FootprintSnapshot]) -> (count: Int, distanceKM: Double, activeDays: Int, first: Date?, last: Date?) {
    let sorted = snaps.sorted { $0.t < $1.t }
    var days = Set<Int>()
    var distance = 0.0
    let avgMonthSec = 2_629_800.0
    _ = avgMonthSec
    var prev: (lat: Double, lon: Double, t: Double)?
    for s in sorted {
        let t = s.t.timeIntervalSince1970
        days.insert(Int(t / 86_400))
        if let p = prev, t - p.t < 43_200 {
            distance += GeoMath.distanceMeters(from: (p.lat, p.lon), to: (s.lat, s.lon)) / 1000
        }
        prev = (lat: s.lat, lon: s.lon, t: t)
    }
    return (sorted.count, distance, days.count, sorted.first?.t, sorted.last?.t)
}
