import Foundation
import SwiftData

@Model
final class FootprintPoint {
    @Relationship(deleteRule: .cascade)
    var recordingReceipt: RecordingCommitReceipt? = nil
    var recordingQualityRaw: String?
    var recordingConfidence: Double?
    var systemSpeed: Double?
    var locationSourceRaw: String?
    var latitude: Double
    var longitude: Double
    var timestamp: Date
    var sourceRaw: String
    var trajectoryID: String?
    var sessionID: String?
    var segmentID: String?
    var altitude: Double?
    var horizontalAccuracy: Double?
    var speed: Double?
    var course: Double?
    var rawLatitude: Double?
    var rawLongitude: Double?
    var sourceCoordinateSystemRaw: String?
    var coordinateTransformVersion: Int?
    var captureID: String?
    var receivedAt: Date?
    var captureChannelRaw: String?
    var observedSpeed: Double?
    var verticalAccuracy: Double?
    var processingVersion: String?
    var processingConfidence: Double?

    init(draft: FootprintDraft) {
        if let key = draft.recordingReceiptKey {
            self.recordingReceipt = RecordingCommitReceipt(key: key)
        }
        self.recordingQualityRaw = draft.recordingQualityRaw
        self.recordingConfidence = draft.recordingConfidence
        self.systemSpeed = draft.systemSpeed
        self.locationSourceRaw = draft.locationSourceRaw
        self.latitude = draft.latitude
        self.longitude = draft.longitude
        self.timestamp = draft.timestamp
        self.sourceRaw = draft.source
        self.trajectoryID = draft.trajectoryID
        self.sessionID = draft.sessionID
        self.segmentID = draft.segmentID
        self.altitude = draft.altitude
        self.horizontalAccuracy = draft.horizontalAccuracy
        self.speed = draft.speed
        self.course = draft.course
        self.rawLatitude = draft.wasCoordinateTransformed ? draft.rawLatitude : nil
        self.rawLongitude = draft.wasCoordinateTransformed ? draft.rawLongitude : nil
        self.sourceCoordinateSystemRaw = draft.sourceCoordinateSystem.rawValue
        self.coordinateTransformVersion = draft.coordinateTransformVersion
        self.captureID = draft.captureID
        self.receivedAt = draft.receivedAt
        self.captureChannelRaw = draft.captureChannelRaw
        self.observedSpeed = draft.observedSpeed
        self.verticalAccuracy = draft.verticalAccuracy
        self.processingVersion = draft.processingVersion
        self.processingConfidence = draft.processingConfidence
    }

    var source: FootprintSource {
        FootprintSource(rawValue: sourceRaw) ?? .manual
    }

    var sourceCoordinateSystem: CoordinateReferenceSystem {
        sourceCoordinateSystemRaw.flatMap(CoordinateReferenceSystem.init(rawValue:)) ?? .unknown
    }

    var originalLatitude: Double { rawLatitude ?? latitude }
    var originalLongitude: Double { rawLongitude ?? longitude }
}
