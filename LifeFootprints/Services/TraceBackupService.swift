import CryptoKit
import Foundation
import SwiftData

enum TraceBackupService {
    static let pageSize = 2_000
    static let header = Data("TRCBK001".utf8)
    static let footer = Data("TRCEND01".utf8)

    enum Failure: LocalizedError {
        case resetInProgress
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .resetInProgress: String(localized: "正在清理本地数据，请稍后重试备份。")
            case .sourceChanged: String(localized: "备份期间数据发生变化，请重试。")
            }
        }
    }

    private static let recordingReasons: Set<String> = [
        "FootprintStore.trackBatch", "FootprintStore.backgroundDraft"
    ]

    private final class SourceWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var changed = false
        private var token: NSObjectProtocol?

        init() {
            token = NotificationCenter.default.addObserver(
                forName: .dataRevisionChanged, object: nil, queue: nil) { [weak self] note in
                guard let change = note.object as? DataRevisionChange,
                      !TraceBackupService.recordingReasons.contains(change.reason) else { return }
                self?.markChanged()
            }
        }

        deinit { if let token { NotificationCenter.default.removeObserver(token) } }

        private func markChanged() { lock.withLock { changed = true } }

        func hasChanged() -> Bool {
            if !Thread.isMainThread { DispatchQueue.main.sync {} }
            return lock.withLock { changed }
        }
    }

    enum SectionID: UInt8, CaseIterable {
        case footprints = 1
        case photos
        case workouts
        case workoutRoutes
        case workoutPoints
        case hiddenPhotos
        case reviewHistory
        case preferences
        case observations
        case processingDecisions
        case dayRecords

        static func forSchema(_ version: Int) -> [SectionID] {
            version <= 2 ? Array(allCases.prefix(8)) : (version == 3 ? Array(allCases.prefix(10)) : allCases)
        }

        var name: String {
            switch self {
            case .footprints: "footprints.jsonl"
            case .photos: "photos.jsonl"
            case .workouts: "workouts.jsonl"
            case .workoutRoutes: "workout-routes.jsonl"
            case .workoutPoints: "workout-points.jsonl"
            case .hiddenPhotos: "hidden-photos.jsonl"
            case .reviewHistory: "review-history.jsonl"
            case .preferences: "preferences.jsonl"
            case .observations: "observations.jsonl"
            case .processingDecisions: "processing-decisions.jsonl"
            case .dayRecords: "day-records.jsonl"
            }
        }
    }

    static func create(from container: ModelContainer,
                       defaults: UserDefaults = .standard,
                       directory: URL = FileManager.default.temporaryDirectory,
                       beforePublish: (() -> Void)? = nil) throws -> URL {
        guard let importToken = LocalImportCoordinator.shared.capture() else {
            throw Failure.resetInProgress
        }
        let startingRevision = DataRevisionStore.snapshot()
        let includesDayRecords = container.schema.entities.contains { $0.name == "DayUserRecord" }
        let includesEvidence = container.schema.entities.contains { $0.name == "LocationObservation" }
        let reviewHistory = try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults)
        let watch = SourceWatch()
        func sourceIsCurrent() throws -> Bool {
            let revision = DataRevisionStore.snapshot()
            guard LocalImportCoordinator.shared.isCurrent(importToken),
                  revision.photo == startingRevision.photo,
                  revision.evidence == startingRevision.evidence,
                  !watch.hasChanged() else { return false }
            return try ReviewHistoryPersistence.snapshot(in: container, defaults: defaults) == reviewHistory
        }
        let basename = "Trace-\(UUID().uuidString)"
        let staging = directory.appendingPathComponent("\(basename).partial")
        let finished = directory.appendingPathComponent("\(basename).tracebackup")
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: staging)
            defer { try? handle.close() }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = [.sortedKeys]
            try handle.write(contentsOf: header)

            var sections: [TraceBackupManifest.Section] = []
            try writeSection(.footprints, to: handle, encoder: encoder, sections: &sections) { writer in
                try writePages(from: container, sortBy: [
                    SortDescriptor(\FootprintPoint.timestamp),
                    SortDescriptor(\FootprintPoint.latitude),
                    SortDescriptor(\FootprintPoint.longitude)
                ]) { point in try writer.append(BackupFootprint(point)) }
            }
            try writeSection(.photos, to: handle, encoder: encoder, sections: &sections) { writer in
                try writePages(from: container, sortBy: [
                    SortDescriptor(\PhotoRecord.localIdentifier)
                ]) { photo in try writer.append(BackupPhoto(photo)) }
            }
            try writeSection(.workouts, to: handle, encoder: encoder, sections: &sections) { writer in
                try writePages(from: container, sortBy: [
                    SortDescriptor(\WorkoutRecord.healthKitUUID)
                ]) { workout in try writer.append(BackupWorkout(workout)) }
            }
            try writeSection(.workoutRoutes, to: handle, encoder: encoder, sections: &sections) { writer in
                try writePages(from: container, sortBy: [
                    SortDescriptor(\WorkoutRouteRecord.routeID)
                ]) { route in try writer.append(BackupWorkoutRoute(route)) }
            }
            try writeSection(.workoutPoints, to: handle, encoder: encoder, sections: &sections) { writer in
                try DatabaseHeavyWorkGate.withExclusiveAccess("TraceBackup.workoutPoints") {
                    let trackedRoutes = Set(WorkoutRouteStore.trackInfos(in: ModelContext(container)).map(\.routeID))
                    try writePages(from: container, sortBy: [
                        SortDescriptor(\WorkoutRoutePoint.workoutID),
                        SortDescriptor(\WorkoutRoutePoint.timestamp),
                        SortDescriptor(\WorkoutRoutePoint.pointIndex)
                    ]) { point in
                        if let routeID = point.routeID, trackedRoutes.contains(routeID) { return }
                        try writer.append(BackupWorkoutPoint(point))
                    }
                    try WorkoutRouteStore.backupPoints(container: container) { try writer.append($0) }
                }
            }
            try writeSection(.hiddenPhotos, to: handle, encoder: encoder, sections: &sections) { writer in
                for id in Set(defaults.stringArray(forKey: "hiddenPhotoLocalIdentifiers") ?? []).sorted() {
                    try writer.append(BackupHiddenPhoto(localIdentifier: id))
                }
            }
            try writeSection(.reviewHistory, to: handle, encoder: encoder, sections: &sections) { writer in
                for id in reviewHistory.keys.sorted() {
                    if let entry = reviewHistory[id] {
                        try writer.append(BackupReviewHistory(localIdentifier: id, entry: entry))
                    }
                }
            }
            try writeSection(.preferences, to: handle, encoder: encoder, sections: &sections) { writer in
                try writer.append(TraceBackupPreferences(defaults: defaults))
            }
            if includesEvidence {
                try writeSection(.observations, to: handle, encoder: encoder, sections: &sections) { writer in
                    try writePages(from: container, sortBy: [SortDescriptor(\LocationObservation.observationID)]) {
                        try writer.append(BackupObservation($0))
                    }
                }
                try writeSection(.processingDecisions, to: handle, encoder: encoder, sections: &sections) { writer in
                    try writePages(from: container, sortBy: [SortDescriptor(\LocationProcessingDecision.observationID)]) {
                        try writer.append(BackupProcessingDecision($0))
                    }
                }
            }

            if includesDayRecords {
                try writeSection(.dayRecords, to: handle, encoder: encoder, sections: &sections) { writer in
                    try writePages(from: container, sortBy: [SortDescriptor(\DayUserRecord.recordID)], batchSize: 32) {
                        try writer.append($0.value())
                    }
                }
            }

            let manifest = TraceBackupManifest(
                formatVersion: TraceBackupManifest.currentFormatVersion,
                schemaVersion: includesDayRecords ? 4 : (includesEvidence ? 3 : 2),
                createdAt: Date(), sections: sections, includesOriginalPhotos: false)
            let manifestData = try encoder.encode(manifest)
            try handle.write(contentsOf: manifestData)
            try handle.write(contentsOf: encodeLength(UInt64(manifestData.count)))
            try handle.write(contentsOf: footer)
            try handle.synchronize()
            try handle.close()
            beforePublish?()
            guard try sourceIsCurrent() else {
                throw Failure.sourceChanged
            }
            _ = try TraceBackupValidation.validate(staging)
            guard try sourceIsCurrent() else {
                throw Failure.sourceChanged
            }
            try FileManager.default.moveItem(at: staging, to: finished)
            guard try sourceIsCurrent() else {
                try? FileManager.default.removeItem(at: finished)
                throw Failure.sourceChanged
            }
            return finished
        } catch {
            try? FileManager.default.removeItem(at: staging)
            try? FileManager.default.removeItem(at: finished)
            throw error
        }
    }

    private static func writePages<Model: PersistentModel>(
        from container: ModelContainer,
        sortBy: [SortDescriptor<Model>],
        batchSize: Int = 2_000,
        _ write: (Model) throws -> Void
    ) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try context.enumerate(FetchDescriptor<Model>(sortBy: sortBy), batchSize: batchSize) { model in
            try Task.checkCancellation()
            try autoreleasepool { try write(model) }
        }
    }

    private static func writeSection(
        _ id: SectionID,
        to handle: FileHandle,
        encoder: JSONEncoder,
        sections: inout [TraceBackupManifest.Section],
        _ content: (SectionWriter) throws -> Void
    ) throws {
        try Task.checkCancellation()
        try handle.write(contentsOf: Data([id.rawValue]))
        let lengthPosition = try handle.offset()
        try handle.write(contentsOf: encodeLength(0))
        let writer = SectionWriter(handle: handle, encoder: encoder)
        try content(writer)
        let endPosition = try handle.offset()
        try handle.seek(toOffset: lengthPosition)
        try handle.write(contentsOf: encodeLength(writer.byteCount))
        try handle.seek(toOffset: endPosition)
        sections.append(.init(name: id.name, byteCount: writer.byteCount,
                              recordCount: writer.recordCount, sha256: writer.sha256))
    }

    static func encodeLength(_ value: UInt64) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    final class SectionWriter {
        private let handle: FileHandle
        private let encoder: JSONEncoder
        private var hash = SHA256()
        private(set) var byteCount: UInt64 = 0
        private(set) var recordCount = 0

        init(handle: FileHandle, encoder: JSONEncoder) {
            self.handle = handle
            self.encoder = encoder
        }

        func append<Record: Encodable>(_ record: Record) throws {
            try Task.checkCancellation()
            var line = try encoder.encode(record)
            line.append(0x0A)
            try handle.write(contentsOf: line)
            hash.update(data: line)
            byteCount += UInt64(line.count)
            recordCount += 1
        }

        var sha256: String {
            let digest = hash.finalize()
            return digest.map { String(format: "%02x", $0) }.joined()
        }
    }
}
