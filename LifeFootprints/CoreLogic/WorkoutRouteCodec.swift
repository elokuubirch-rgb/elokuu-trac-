import Foundation

public struct RoutePointValue: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double
    public var timestamp: Date
    public var horizontalAccuracy: Double?
    public var verticalAccuracy: Double?
    public var speed: Double?
    public var course: Double?
    public var segmentIndex: Int?
    public var pointIndex: Int?

    public init(latitude: Double, longitude: Double, altitude: Double, timestamp: Date,
                horizontalAccuracy: Double? = nil, verticalAccuracy: Double? = nil,
                speed: Double? = nil, course: Double? = nil,
                segmentIndex: Int? = nil, pointIndex: Int? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.timestamp = timestamp
        self.horizontalAccuracy = horizontalAccuracy
        self.verticalAccuracy = verticalAccuracy
        self.speed = speed
        self.course = course
        self.segmentIndex = segmentIndex
        self.pointIndex = pointIndex
    }
}

public struct WorkoutRouteSummary: Equatable, Sendable {
    public let pointCount: Int
    public let startTime: Date
    public let endTime: Date
    public let minLatitude: Double
    public let maxLatitude: Double
    public let minLongitude: Double
    public let maxLongitude: Double
}

public enum WorkoutRouteCodec {
    public static let formatVersion = 1
    public static let coordinateTolerance = 1e-7
    public static let timeTolerance = 0.001

    private static let coordinateScale = 1e7
    private static let metricScale = 1e3
    private static let millisecondScale = 1e3
    private static let maximumPointCount = 5_000_000

    public static func summary(of points: [RoutePointValue]) -> WorkoutRouteSummary? {
        guard let first = points.first else { return nil }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        var start = first.timestamp, end = first.timestamp
        for point in points {
            minLat = min(minLat, point.latitude); maxLat = max(maxLat, point.latitude)
            minLon = min(minLon, point.longitude); maxLon = max(maxLon, point.longitude)
            start = min(start, point.timestamp); end = max(end, point.timestamp)
        }
        return WorkoutRouteSummary(pointCount: points.count, startTime: start, endTime: end,
                                   minLatitude: minLat, maxLatitude: maxLat,
                                   minLongitude: minLon, maxLongitude: maxLon)
    }

    public static func encode(_ points: [RoutePointValue]) -> Data? {
        guard points.count <= maximumPointCount else { return nil }
        var raw = [UInt8]()
        raw.reserveCapacity(points.count * 12 + 16)
        appendVarint(UInt64(points.count), to: &raw)
        var masks = [UInt8]()
        masks.reserveCapacity(points.count)
        for point in points {
            var mask: UInt8 = 0
            if point.horizontalAccuracy != nil { mask |= 1 }
            if point.verticalAccuracy != nil { mask |= 2 }
            if point.speed != nil { mask |= 4 }
            if point.course != nil { mask |= 8 }
            if point.segmentIndex != nil { mask |= 16 }
            if point.pointIndex != nil { mask |= 32 }
            masks.append(mask)
        }
        raw.append(contentsOf: masks)

        guard appendColumn(points.map { quantize($0.timestamp.timeIntervalSince1970, millisecondScale) },
                           to: &raw),
              appendColumn(points.map { quantize($0.latitude, coordinateScale) }, to: &raw),
              appendColumn(points.map { quantize($0.longitude, coordinateScale) }, to: &raw),
              appendColumn(points.map { quantize($0.altitude, metricScale) }, to: &raw),
              appendOptionalColumn(points.map { $0.horizontalAccuracy.map { quantize($0, metricScale) } },
                                   to: &raw),
              appendOptionalColumn(points.map { $0.verticalAccuracy.map { quantize($0, metricScale) } },
                                   to: &raw),
              appendOptionalColumn(points.map { $0.speed.map { quantize($0, metricScale) } }, to: &raw),
              appendOptionalColumn(points.map { $0.course.map { quantize($0, metricScale) } }, to: &raw),
              appendOptionalColumn(points.map { $0.segmentIndex.map { Optional(Int64($0)) } }, to: &raw),
              appendOptionalColumn(points.map { $0.pointIndex.map { Optional(Int64($0)) } }, to: &raw)
        else { return nil }

        guard let compressed = try? (Data(raw) as NSData).compressed(using: .zlib) else { return nil }
        var output = Data([UInt8(formatVersion)])
        output.append(compressed as Data)
        return output
    }

    public static func decode(_ data: Data) -> [RoutePointValue]? {
        guard data.count > 1, data[data.startIndex] == UInt8(formatVersion),
              let inflated = try? (Data(data.dropFirst()) as NSData).decompressed(using: .zlib)
        else { return nil }
        let bytes = [UInt8](inflated as Data)
        var cursor = 0
        guard let declared = readVarint(bytes, &cursor), declared <= UInt64(maximumPointCount),
              Int(declared) <= bytes.count else { return nil }
        let count = Int(declared)
        guard cursor + count <= bytes.count else { return nil }
        let masks = Array(bytes[cursor..<(cursor + count)])
        cursor += count

        guard let times = readColumn(bytes, &cursor, count: count),
              let lats = readColumn(bytes, &cursor, count: count),
              let lons = readColumn(bytes, &cursor, count: count),
              let alts = readColumn(bytes, &cursor, count: count),
              let hAcc = readOptionalColumn(bytes, &cursor, masks: masks, bit: 1),
              let vAcc = readOptionalColumn(bytes, &cursor, masks: masks, bit: 2),
              let speeds = readOptionalColumn(bytes, &cursor, masks: masks, bit: 4),
              let courses = readOptionalColumn(bytes, &cursor, masks: masks, bit: 8),
              let segments = readOptionalColumn(bytes, &cursor, masks: masks, bit: 16),
              let indexes = readOptionalColumn(bytes, &cursor, masks: masks, bit: 32),
              cursor == bytes.count else { return nil }

        var result = [RoutePointValue]()
        result.reserveCapacity(count)
        for index in 0..<count {
            result.append(RoutePointValue(
                latitude: Double(lats[index]) / coordinateScale,
                longitude: Double(lons[index]) / coordinateScale,
                altitude: Double(alts[index]) / metricScale,
                timestamp: Date(timeIntervalSince1970: Double(times[index]) / millisecondScale),
                horizontalAccuracy: hAcc[index].map { Double($0) / metricScale },
                verticalAccuracy: vAcc[index].map { Double($0) / metricScale },
                speed: speeds[index].map { Double($0) / metricScale },
                course: courses[index].map { Double($0) / metricScale },
                segmentIndex: segments[index].map { Int($0) },
                pointIndex: indexes[index].map { Int($0) }))
        }
        return result
    }

    public static func matches(_ lhs: RoutePointValue, _ rhs: RoutePointValue) -> Bool {
        abs(lhs.latitude - rhs.latitude) <= coordinateTolerance
            && abs(lhs.longitude - rhs.longitude) <= coordinateTolerance
            && abs(lhs.timestamp.timeIntervalSince(rhs.timestamp)) <= timeTolerance
            && abs(lhs.altitude - rhs.altitude) <= 1e-3
            && optionalMatches(lhs.horizontalAccuracy, rhs.horizontalAccuracy)
            && optionalMatches(lhs.verticalAccuracy, rhs.verticalAccuracy)
            && optionalMatches(lhs.speed, rhs.speed)
            && optionalMatches(lhs.course, rhs.course)
            && lhs.segmentIndex == rhs.segmentIndex
            && lhs.pointIndex == rhs.pointIndex
    }

    private static func optionalMatches(_ lhs: Double?, _ rhs: Double?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a - b) <= 1e-3
        default: return false
        }
    }

    private static func quantize(_ value: Double, _ scale: Double) -> Int64? {
        let scaled = (value * scale).rounded()
        guard scaled.isFinite, abs(scaled) < 9e18 else { return nil }
        return Int64(scaled)
    }

    private static func appendColumn(_ values: [Int64?], to raw: inout [UInt8]) -> Bool {
        var previous: Int64 = 0
        for value in values {
            guard let value else { return false }
            let (delta, overflow) = value.subtractingReportingOverflow(previous)
            guard !overflow else { return false }
            appendVarint(zigzag(delta), to: &raw)
            previous = value
        }
        return true
    }

    private static func appendOptionalColumn(_ values: [Int64??], to raw: inout [UInt8]) -> Bool {
        var previous: Int64 = 0
        for entry in values {
            guard let outer = entry else { continue }
            guard let value = outer else { return false }
            let (delta, overflow) = value.subtractingReportingOverflow(previous)
            guard !overflow else { return false }
            appendVarint(zigzag(delta), to: &raw)
            previous = value
        }
        return true
    }

    private static func readColumn(_ bytes: [UInt8], _ cursor: inout Int, count: Int) -> [Int64]? {
        var result = [Int64]()
        result.reserveCapacity(count)
        var previous: Int64 = 0
        for _ in 0..<count {
            guard let encoded = readVarint(bytes, &cursor) else { return nil }
            let (value, overflow) = previous.addingReportingOverflow(unzigzag(encoded))
            guard !overflow else { return nil }
            result.append(value)
            previous = value
        }
        return result
    }

    private static func readOptionalColumn(_ bytes: [UInt8], _ cursor: inout Int,
                                           masks: [UInt8], bit: UInt8) -> [Int64?]? {
        var result = [Int64?]()
        result.reserveCapacity(masks.count)
        var previous: Int64 = 0
        for mask in masks {
            guard mask & bit != 0 else { result.append(nil); continue }
            guard let encoded = readVarint(bytes, &cursor) else { return nil }
            let (value, overflow) = previous.addingReportingOverflow(unzigzag(encoded))
            guard !overflow else { return nil }
            result.append(value)
            previous = value
        }
        return result
    }

    private static func zigzag(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: (value << 1) ^ (value >> 63))
    }

    private static func unzigzag(_ value: UInt64) -> Int64 {
        Int64(bitPattern: value >> 1) ^ -Int64(bitPattern: value & 1)
    }

    private static func appendVarint(_ value: UInt64, to raw: inout [UInt8]) {
        var remaining = value
        while remaining >= 0x80 {
            raw.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        raw.append(UInt8(remaining))
    }

    private static func readVarint(_ bytes: [UInt8], _ cursor: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < bytes.count {
            let byte = bytes[cursor]
            cursor += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }
}
