import Foundation

/// 未入库的足迹点（纯值类型，可被解析器 / 扫描器生成，与 UI 无关）
public struct FootprintDraft: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var timestamp: Date
    public var source: String
    public var city: String?
    public var trajectoryID: String?
    public var sessionID: String?
    public var segmentID: String?
    public var altitude: Double?
    public var horizontalAccuracy: Double?
    public var speed: Double?
    public var course: Double?
    /// Coordinate values exactly as supplied by the source before normalization.
    public var rawLatitude: Double
    public var rawLongitude: Double
    public var sourceCoordinateSystem: CoordinateReferenceSystem
    public var coordinateTransformVersion: Int?
    public var captureID: String?
    public var receivedAt: Date?
    public var captureChannelRaw: String?
    /// System measurement, distinct from the processed/derived `speed`.
    public var observedSpeed: Double?
    public var verticalAccuracy: Double?
    public var processingVersion: String?
    public var processingConfidence: Double?
    /// Compatibility hint for a v1 spool whose already-committed rows had no stable identity.
    public var legacyJournalReplay: Bool?

    public init(latitude: Double, longitude: Double, timestamp: Date, source: String,
                city: String? = nil, trajectoryID: String? = nil,
                sessionID: String? = nil, segmentID: String? = nil,
                altitude: Double? = nil, horizontalAccuracy: Double? = nil,
                speed: Double? = nil, course: Double? = nil,
                rawLatitude: Double? = nil, rawLongitude: Double? = nil,
                sourceCoordinateSystem: CoordinateReferenceSystem = .unknown,
                coordinateTransformVersion: Int? = nil, captureID: String? = nil,
                receivedAt: Date? = nil, captureChannelRaw: String? = nil,
                observedSpeed: Double? = nil, verticalAccuracy: Double? = nil,
                processingVersion: String? = nil, processingConfidence: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
        self.source = source
        self.city = city
        self.trajectoryID = trajectoryID
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.course = course
        self.rawLatitude = rawLatitude ?? latitude
        self.rawLongitude = rawLongitude ?? longitude
        self.sourceCoordinateSystem = sourceCoordinateSystem
        self.coordinateTransformVersion = coordinateTransformVersion
        self.captureID = captureID
        self.receivedAt = receivedAt
        self.captureChannelRaw = captureChannelRaw
        self.observedSpeed = observedSpeed
        self.verticalAccuracy = verticalAccuracy
        self.processingVersion = processingVersion
        self.processingConfidence = processingConfidence
        self.legacyJournalReplay = nil
    }

    public var wasCoordinateTransformed: Bool { coordinateTransformVersion != nil }
}

/// 数据来源标识（rawValue 作为持久化字符串）
public enum FootprintSource: String {
    case photo
    case csv
    case manual
    case gps
    case health
}
