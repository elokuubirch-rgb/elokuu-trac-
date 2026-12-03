import CryptoKit
import Foundation
import SwiftData

/// A validated restore candidate in its own database. Never mutates the live container or defaults.
struct PreparedTraceRestore {
    let directory: URL
    let container: ModelContainer
    let manifest: TraceBackupManifest
    let preferences: TraceBackupPreferences
    let hiddenPhotoIDs: Set<String>
    let reviewHistory: [String: ReviewHistoryEntry]
}

enum TraceRestorePreparation {
    enum Failure: LocalizedError {
        case missingPreferences
        case countMismatch
        case contentMismatch

        var errorDescription: String? {
            switch self {
            case .missingPreferences: String(localized: "备份缺少偏好与回顾状态。")
            case .countMismatch: String(localized: "恢复预检的数据库记录数量不一致。")
            case .contentMismatch: String(localized: "恢复预检的数据库内容与备份不一致。")
            }
        }
    }

    static func prepare(_ backupURL: URL,
                        in parentDirectory: URL = FileManager.default.temporaryDirectory)
        throws -> PreparedTraceRestore {
        let directory = parentDirectory.appendingPathComponent(
            "Trace-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let databaseURL = directory.appendingPathComponent("prepared.store")
            let configuration = ModelConfiguration(url: databaseURL)
            let container = try TraceModelContainer.make(configuration: configuration)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            var context = ModelContext(container)
            context.autosaveEnabled = false
            var pending = 0
            var pendingBytes = 0
            var preferences: TraceBackupPreferences?
            var hiddenPhotoIDs = Set<String>()
            var reviewHistory: [String: ReviewHistoryEntry] = [:]
            let canonicalEncoder = JSONEncoder()
            canonicalEncoder.dateEncodingStrategy = .secondsSince1970
            canonicalEncoder.outputFormatting = [.sortedKeys]
            var photoHash = SHA256()
            var workoutHash = SHA256()
            var routeHash = SHA256()
            var dayRecordHash = SHA256()
            var observationHash = SHA256()
            var decisionHash = SHA256()
            var observationCount = 0
            var observationPayloadBytes = 0

            let manifest = try TraceBackupValidation.validate(backupURL) { id, line in
                try Task.checkCancellation()
                switch id {
                case .dayRecords:
                    let value = try decoder.decode(DayRecordValue.self, from: line)
                    dayRecordHash.update(data: try canonicalEncoder.encode(value))
                    context.insert(try DayUserRecord(value))
                case .footprints:
                    let record = try decoder.decode(BackupFootprint.self, from: line)
                    let system = record.sourceCoordinateSystemRaw
                        .flatMap(CoordinateReferenceSystem.init(rawValue:)) ?? .unknown
                    let draft = FootprintDraft(
                        latitude: record.latitude, longitude: record.longitude,
                        timestamp: record.timestamp, source: record.sourceRaw,
                        trajectoryID: record.trajectoryID, sessionID: record.sessionID,
                        segmentID: record.segmentID, altitude: record.altitude,
                        horizontalAccuracy: record.horizontalAccuracy, speed: record.speed,
                        course: record.course, rawLatitude: record.rawLatitude,
                        rawLongitude: record.rawLongitude, sourceCoordinateSystem: system,
                        coordinateTransformVersion: record.coordinateTransformVersion,
                        captureID: record.captureID,
                        receivedAt: record.receivedAt,
                        captureChannelRaw: record.captureChannelRaw,
                        observedSpeed: record.observedSpeed,
                        verticalAccuracy: record.verticalAccuracy,
                        processingVersion: record.processingVersion,
                        processingConfidence: record.processingConfidence)
                    let point = FootprintPoint(draft: draft)
                    // Preserve legacy optional provenance exactly, including nil.
                    point.rawLatitude = record.rawLatitude
                    point.rawLongitude = record.rawLongitude
                    point.sourceCoordinateSystemRaw = record.sourceCoordinateSystemRaw
                    context.insert(point)
                case .photos:
                    let record = try decoder.decode(BackupPhoto.self, from: line)
                    photoHash.update(data: try canonicalEncoder.encode(record))
                    context.insert(PhotoRecord(
                        localIdentifier: record.localIdentifier,
                        latitude: record.latitude, longitude: record.longitude,
                        timestamp: record.timestamp, altitude: record.altitude,
                        hasLocation: record.hasLocation))
                case .workouts:
                    let record = try decoder.decode(BackupWorkout.self, from: line)
                    workoutHash.update(data: try canonicalEncoder.encode(record))
                    context.insert(WorkoutRecord(
                        healthKitUUID: record.healthKitUUID, workoutType: record.workoutType,
                        startDate: record.startDate, endDate: record.endDate,
                        duration: record.duration, distanceMeters: record.distanceMeters,
                        caloriesKCal: record.caloriesKCal, elevationGain: record.elevationGain,
                        routeAvailable: record.routeAvailable))
                case .workoutRoutes:
                    let record = try decoder.decode(BackupWorkoutRoute.self, from: line)
                    routeHash.update(data: try canonicalEncoder.encode(record))
                    context.insert(WorkoutRouteRecord(
                        routeID: record.routeID, workoutID: record.workoutID,
                        sourceIdentifier: record.sourceIdentifier,
                        sourceName: record.sourceName,
                        deviceIdentifier: record.deviceIdentifier,
                        createdAt: record.createdAt))
                case .workoutPoints:
                    let record = try decoder.decode(BackupWorkoutPoint.self, from: line)
                    context.insert(WorkoutRoutePoint(
                        workoutID: record.workoutID, latitude: record.latitude,
                        longitude: record.longitude, altitude: record.altitude,
                        timestamp: record.timestamp, routeID: record.routeID,
                        segmentIndex: record.segmentIndex, pointIndex: record.pointIndex,
                        horizontalAccuracy: record.horizontalAccuracy,
                        verticalAccuracy: record.verticalAccuracy, speed: record.speed,
                        course: record.course, sourceIdentifier: record.sourceIdentifier))
                case .hiddenPhotos:
                    let record = try decoder.decode(BackupHiddenPhoto.self, from: line)
                    hiddenPhotoIDs.insert(record.localIdentifier)
                    return
                case .reviewHistory:
                    let record = try decoder.decode(BackupReviewHistory.self, from: line)
                    reviewHistory[record.localIdentifier] = record.entry
                    return
                case .preferences:
                    preferences = try decoder.decode(TraceBackupPreferences.self, from: line)
                    return
                case .observations:
                    let record = try decoder.decode(BackupObservation.self, from: line)
                    observationHash.update(data: try canonicalEncoder.encode(record))
                    let observation = try LocationObservation(sample: record.sample)
                    observationCount += 1
                    observationPayloadBytes += observation.payload.count
                    context.insert(observation)
                case .processingDecisions:
                    let record = try decoder.decode(BackupProcessingDecision.self, from: line)
                    decisionHash.update(data: try canonicalEncoder.encode(record))
                    context.insert(record.model())
                }
                pending += 1
                pendingBytes += line.count
                if pending >= 2_000 || pendingBytes >= 8 * 1_024 * 1_024 {
                    try context.save()
                    context = ModelContext(container)
                    context.autosaveEnabled = false
                    pending = 0
                    pendingBytes = 0
                }
            }
            // The sealed candidate owns history and its migration marker together.
            // Applying the compatibility defaults journal later must not reimport it.
            try ReviewHistoryPersistence.replace(reviewHistory, in: context)
            context.insert(ObservationCapacityLedger(recordCount: observationCount,
                                                      payloadBytes: observationPayloadBytes))
            try context.save()
            guard let preferences else { throw Failure.missingPreferences }

            let audit = ModelContext(container)
            let expected = Dictionary(uniqueKeysWithValues: manifest.sections.map {
                ($0.name, $0.recordCount)
            })
            guard try audit.fetchCount(FetchDescriptor<FootprintPoint>()) == expected["footprints.jsonl"],
                  try audit.fetchCount(FetchDescriptor<PhotoRecord>()) == expected["photos.jsonl"],
                  try audit.fetchCount(FetchDescriptor<WorkoutRecord>()) == expected["workouts.jsonl"],
                  try audit.fetchCount(FetchDescriptor<WorkoutRouteRecord>()) == expected["workout-routes.jsonl"],
                  try audit.fetchCount(FetchDescriptor<WorkoutRoutePoint>()) == expected["workout-points.jsonl"],
                  try audit.fetchCount(FetchDescriptor<ReviewHistoryRecord>()) == expected["review-history.jsonl"],
                  try audit.fetchCount(FetchDescriptor<LocationObservation>()) == (expected["observations.jsonl"] ?? 0),
                  try audit.fetchCount(FetchDescriptor<LocationProcessingDecision>()) == (expected["processing-decisions.jsonl"] ?? 0) else {
                throw Failure.countMismatch
            }
            guard try audit.fetchCount(FetchDescriptor<DayUserRecord>()) == (expected["day-records.jsonl"] ?? 0),
                  try storedHash(from: container, sortBy: [SortDescriptor(\DayUserRecord.recordID)],
                                 encoder: canonicalEncoder, transform: { try $0.value() }) == dayRecordHash.finalize() else {
                throw Failure.contentMismatch
            }
            let storedHistory = try audit.fetch(FetchDescriptor<ReviewHistoryRecord>())
            guard Dictionary(uniqueKeysWithValues: storedHistory.map { record in
                (record.localIdentifier, ReviewHistoryEntry(
                    lastReviewedAt: record.lastReviewedAt, reviewCount: record.reviewCount))
            }) == reviewHistory,
                  try audit.fetchCount(FetchDescriptor<ReviewHistoryMigrationCheckpoint>()) == 1 else {
                throw Failure.contentMismatch
            }
            guard try storedHash(from: container,
                                 sortBy: [SortDescriptor(\PhotoRecord.localIdentifier)],
                                 encoder: canonicalEncoder, transform: BackupPhoto.init)
                    == photoHash.finalize(),
                  try storedHash(from: container,
                                 sortBy: [SortDescriptor(\WorkoutRecord.healthKitUUID)],
                                 encoder: canonicalEncoder, transform: BackupWorkout.init)
                    == workoutHash.finalize(),
                  try storedHash(from: container,
                                 sortBy: [SortDescriptor(\WorkoutRouteRecord.routeID)],
                                 encoder: canonicalEncoder, transform: BackupWorkoutRoute.init)
                    == routeHash.finalize() else {
                throw Failure.contentMismatch
            }
            guard try storedHash(from: container,
                                 sortBy: [SortDescriptor(\LocationObservation.observationID)],
                                 encoder: canonicalEncoder, transform: BackupObservation.init) == observationHash.finalize(),
                  try storedHash(from: container,
                                 sortBy: [SortDescriptor(\LocationProcessingDecision.observationID)],
                                 encoder: canonicalEncoder, transform: BackupProcessingDecision.init) == decisionHash.finalize()
            else { throw Failure.contentMismatch }
            return PreparedTraceRestore(
                directory: directory, container: container,
                manifest: manifest, preferences: preferences,
                hiddenPhotoIDs: hiddenPhotoIDs, reviewHistory: reviewHistory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func storedHash<Model: PersistentModel, Record: Encodable>(
        from container: ModelContainer,
        sortBy: [SortDescriptor<Model>],
        encoder: JSONEncoder,
        transform: (Model) throws -> Record
    ) throws -> SHA256.Digest {
        var hash = SHA256()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try context.enumerate(FetchDescriptor<Model>(sortBy: sortBy),
                              batchSize: TraceBackupService.pageSize) { model in
            try Task.checkCancellation()
            try autoreleasepool { hash.update(data: try encoder.encode(transform(model))) }
        }
        return hash.finalize()
    }
}
