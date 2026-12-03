import Foundation

public struct FootprintDraft: Equatable, Codable, Sendable {
    public var recordingReceiptKey: String? = nil
    public var recordingSegmentBreakReasonRaw: String? = nil
    public var recordingQualityRaw: String? = nil
    public var recordingConfidence: Double? = nil
    public var systemSpeed: Double? = nil
    public var locationSourceRaw: String? = nil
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
    public var rawLatitude: Double
    public var rawLongitude: Double
    public var sourceCoordinateSystem: CoordinateReferenceSystem
    public var coordinateTransformVersion: Int?
    public var captureID: String?
    public var receivedAt: Date?
    public var captureChannelRaw: String?
    public var observedSpeed: Double?
    public var verticalAccuracy: Double?
    public var processingVersion: String?
    public var processingConfidence: Double?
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

public enum FootprintSource: String {
    case photo
    case csv
    case manual
    case gps
    case health
}
