import Foundation

struct TraceBackupManifest: Codable, Equatable {
    static let currentFormatVersion = 1
    static let currentSchemaVersion = 4
    static let readableSchemaVersions = 1...currentSchemaVersion

    struct Section: Codable, Equatable {
        let name: String
        let byteCount: UInt64
        let recordCount: Int
        let sha256: String
    }

    let formatVersion: Int
    let schemaVersion: Int
    let createdAt: Date
    let sections: [Section]
    let includesOriginalPhotos: Bool
}

struct BackupObservation: Codable {
    let sample: RawLocationSample
    init(_ observation: LocationObservation) throws {
        guard let sample = observation.sample,
              sample.observationID.uuidString == observation.observationID,
              sample.timestamp == observation.timestamp else { throw TraceBackupValidation.Failure.invalidRecord }
        self.sample = sample
    }
}

struct BackupProcessingDecision: Codable, Equatable, Sendable {
    let observationID: String
    let timestamp: Date
    let dispositionRaw: String
    let reason: String
    let segmentBreakReasonRaw: String?
    let algorithmVersion: String
    let configurationFingerprint: String
    let processedAt: Date
    let confidence: Double?

    init(observationID: String, timestamp: Date, dispositionRaw: String, reason: String,
         segmentBreakReasonRaw: String?, algorithmVersion: String,
         configurationFingerprint: String, processedAt: Date, confidence: Double?) {
        self.observationID = observationID; self.timestamp = timestamp
        self.dispositionRaw = dispositionRaw; self.reason = reason
        self.segmentBreakReasonRaw = segmentBreakReasonRaw; self.algorithmVersion = algorithmVersion
        self.configurationFingerprint = configurationFingerprint
        self.processedAt = processedAt; self.confidence = confidence
    }

    init(_ decision: LocationProcessingDecision) {
        observationID = decision.observationID; timestamp = decision.timestamp
        dispositionRaw = decision.dispositionRaw; reason = decision.reason
        segmentBreakReasonRaw = decision.segmentBreakReasonRaw
        algorithmVersion = decision.algorithmVersion
        configurationFingerprint = decision.configurationFingerprint
        processedAt = decision.processedAt; confidence = decision.confidence
    }
    func model() -> LocationProcessingDecision {
        let decision = LocationProcessingDecision(observationID: observationID, timestamp: timestamp,
                                                   configurationFingerprint: configurationFingerprint)
        decision.dispositionRaw = dispositionRaw; decision.reason = reason
        decision.segmentBreakReasonRaw = segmentBreakReasonRaw
        decision.algorithmVersion = algorithmVersion; decision.processedAt = processedAt
        decision.confidence = confidence
        return decision
    }
}

struct BackupFootprint: Codable {
    let receivedAt: Date?
    let captureChannelRaw: String?
    let observedSpeed: Double?
    let verticalAccuracy: Double?
    let processingVersion: String?
    let processingConfidence: Double?
    let captureID: String?
    let latitude: Double
    let longitude: Double
    let timestamp: Date
    let sourceRaw: String
    let trajectoryID: String?
    let sessionID: String?
    let segmentID: String?
    let altitude: Double?
    let horizontalAccuracy: Double?
    let speed: Double?
    let course: Double?
    let rawLatitude: Double?
    let rawLongitude: Double?
    let sourceCoordinateSystemRaw: String?
    let coordinateTransformVersion: Int?

    init(_ point: FootprintPoint) {
        captureID = point.captureID
        receivedAt = point.receivedAt
        captureChannelRaw = point.captureChannelRaw
        observedSpeed = point.observedSpeed
        verticalAccuracy = point.verticalAccuracy
        processingVersion = point.processingVersion
        processingConfidence = point.processingConfidence
        latitude = point.latitude
        longitude = point.longitude
        timestamp = point.timestamp
        sourceRaw = point.sourceRaw
        trajectoryID = point.trajectoryID
        sessionID = point.sessionID
        segmentID = point.segmentID
        altitude = point.altitude
        horizontalAccuracy = point.horizontalAccuracy
        speed = point.speed
        course = point.course
        rawLatitude = point.rawLatitude
        rawLongitude = point.rawLongitude
        sourceCoordinateSystemRaw = point.sourceCoordinateSystemRaw
        coordinateTransformVersion = point.coordinateTransformVersion
    }
}

struct BackupPhoto: Codable {
    let localIdentifier: String
    let latitude: Double
    let longitude: Double
    let timestamp: Date
    let altitude: Double
    let hasLocation: Bool

    init(_ photo: PhotoRecord) {
        localIdentifier = photo.localIdentifier
        latitude = photo.latitude
        longitude = photo.longitude
        timestamp = photo.timestamp
        altitude = photo.altitude
        hasLocation = photo.hasLocation
    }
}

struct BackupWorkout: Codable {
    let healthKitUUID: String
    let workoutType: String
    let startDate: Date
    let endDate: Date
    let duration: Double
    let distanceMeters: Double
    let caloriesKCal: Double
    let elevationGain: Double
    let routeAvailable: Bool

    init(_ workout: WorkoutRecord) {
        healthKitUUID = workout.healthKitUUID
        workoutType = workout.workoutType
        startDate = workout.startDate
        endDate = workout.endDate
        duration = workout.duration
        distanceMeters = workout.distanceMeters
        caloriesKCal = workout.caloriesKCal
        elevationGain = workout.elevationGain
        routeAvailable = workout.routeAvailable
    }
}

struct BackupWorkoutRoute: Codable {
    let routeID: String
    let workoutID: String
    let sourceIdentifier: String?
    let sourceName: String?
    let deviceIdentifier: String?
    let createdAt: Date

    init(_ route: WorkoutRouteRecord) {
        routeID = route.routeID
        workoutID = route.workoutID
        sourceIdentifier = route.sourceIdentifier
        sourceName = route.sourceName
        deviceIdentifier = route.deviceIdentifier
        createdAt = route.createdAt
    }
}

struct BackupWorkoutPoint: Codable {
    let workoutID: String
    let routeID: String?
    let segmentIndex: Int?
    let pointIndex: Int?
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let timestamp: Date
    let horizontalAccuracy: Double?
    let verticalAccuracy: Double?
    let speed: Double?
    let course: Double?
    let sourceIdentifier: String?

    init(_ point: WorkoutRoutePoint) {
        workoutID = point.workoutID
        routeID = point.routeID
        segmentIndex = point.segmentIndex
        pointIndex = point.pointIndex
        latitude = point.latitude
        longitude = point.longitude
        altitude = point.altitude
        timestamp = point.timestamp
        horizontalAccuracy = point.horizontalAccuracy
        verticalAccuracy = point.verticalAccuracy
        speed = point.speed
        course = point.course
        sourceIdentifier = point.sourceIdentifier
    }

    init(workoutID: String, routeID: String, point: RoutePointValue, sourceIdentifier: String?) {
        self.workoutID = workoutID
        self.routeID = routeID
        segmentIndex = point.segmentIndex
        pointIndex = point.pointIndex
        latitude = point.latitude
        longitude = point.longitude
        altitude = point.altitude
        timestamp = point.timestamp
        horizontalAccuracy = point.horizontalAccuracy
        verticalAccuracy = point.verticalAccuracy
        speed = point.speed
        course = point.course
        self.sourceIdentifier = sourceIdentifier
    }
}

struct TraceBackupPreferences: Codable {
    let theme: String?
    let appLanguage: String?
    let reviewGroupSize: Int?
    let reviewRecentDedupEnabled: Bool?
    let mapType: String?
    let customMapSources: Data?
    let reviewSessionGroups: Data?
    let reviewSessionCurrentIndex: Int?
    let dayReviewSession: Data?

    init(defaults: UserDefaults) {
        theme = defaults.string(forKey: "theme")
        appLanguage = defaults.string(forKey: "appLanguage")
        reviewGroupSize = defaults.object(forKey: "reviewGroupSize") as? Int
        reviewRecentDedupEnabled = defaults.object(forKey: "reviewRecentDedupEnabled") as? Bool
        mapType = defaults.string(forKey: "mapType")
        customMapSources = defaults.data(forKey: "customMapSources.v1")
        reviewSessionGroups = defaults.data(forKey: "reviewSessionGroupsV2")
        reviewSessionCurrentIndex = defaults.object(forKey: "reviewSessionCurrentIndexV2") as? Int
        dayReviewSession = defaults.data(forKey: "dayReviewSession.v1")
    }
}

struct BackupHiddenPhoto: Codable {
    let localIdentifier: String
}

struct BackupReviewHistory: Codable {
    let localIdentifier: String
    let lastReviewedAt: TimeInterval?
    let reviewCount: Int

    init(localIdentifier: String, entry: ReviewHistoryEntry) {
        self.localIdentifier = localIdentifier
        lastReviewedAt = entry.lastReviewedAt
        reviewCount = entry.reviewCount
    }

    var entry: ReviewHistoryEntry {
        ReviewHistoryEntry(lastReviewedAt: lastReviewedAt, reviewCount: reviewCount)
    }
}
