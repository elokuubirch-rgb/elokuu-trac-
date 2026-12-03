import CryptoKit
import Foundation

enum TraceBackupValidation {
    static let maximumArchiveBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    static let maximumManifestBytes = 64 * 1_024
    static let maximumRecordBytes = 1 * 1_024 * 1_024

    enum Failure: LocalizedError, Equatable {
        case invalidHeader
        case unsupportedVersion
        case truncated
        case oversized
        case invalidSection
        case invalidRecord
        case duplicateIdentifier
        case brokenRelationship
        case checksumMismatch
        case recordCountMismatch

        var errorDescription: String? {
            switch self {
            case .invalidHeader: String(localized: "不是 Trace 备份文件。")
            case .unsupportedVersion: String(localized: "此备份版本尚不受支持。")
            case .truncated: String(localized: "备份文件不完整。")
            case .oversized: String(localized: "备份文件或其中的记录超出安全大小限制。")
            case .invalidSection: String(localized: "备份文件的分段结构无效。")
            case .invalidRecord: String(localized: "备份包含无效记录。")
            case .duplicateIdentifier: String(localized: "备份包含重复的唯一标识。")
            case .brokenRelationship: String(localized: "备份中的运动与路线关系不完整。")
            case .checksumMismatch: String(localized: "备份文件校验失败。")
            case .recordCountMismatch: String(localized: "备份记录数量不一致。")
            }
        }
    }

    static func validate(
        _ url: URL,
        onRecord: ((TraceBackupService.SectionID, Data) throws -> Void)? = nil
    ) throws -> TraceBackupManifest {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        guard let size else { throw Failure.truncated }
        let total = size.uint64Value
        guard total <= maximumArchiveBytes else { throw Failure.oversized }
        guard total >= 24 else { throw Failure.truncated }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try readExact(TraceBackupService.header.count, from: handle)
            == TraceBackupService.header else { throw Failure.invalidHeader }

        let trailerOffset = total - 16
        try handle.seek(toOffset: trailerOffset)
        let manifestLength = try decodeLength(readExact(8, from: handle))
        guard try readExact(8, from: handle) == TraceBackupService.footer else {
            throw Failure.truncated
        }
        guard manifestLength <= maximumManifestBytes,
              manifestLength <= trailerOffset - 8 else { throw Failure.oversized }
        let manifestOffset = trailerOffset - manifestLength
        try handle.seek(toOffset: manifestOffset)
        let manifestData = try readExact(Int(manifestLength), from: handle)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let manifest: TraceBackupManifest
        do { manifest = try decoder.decode(TraceBackupManifest.self, from: manifestData) }
        catch { throw Failure.invalidSection }
        guard manifest.formatVersion == TraceBackupManifest.currentFormatVersion,
              TraceBackupManifest.readableSchemaVersions.contains(manifest.schemaVersion),
              manifest.includesOriginalPhotos == false else { throw Failure.unsupportedVersion }
        let ids = TraceBackupService.SectionID.forSchema(manifest.schemaVersion)
        guard manifest.sections.count == ids.count,
              zip(manifest.sections, ids).allSatisfy({ $0.0.name == $0.1.name }) else {
            throw Failure.invalidSection
        }

        var seenWorkouts = Set<String>()
        var seenPhotos = Set<String>()
        var seenCaptures = Set<String>()
        var seenHiddenPhotos = Set<String>()
        var seenReviewHistory = Set<String>()
        var routeOwners: [String: String] = [:]
        var observations: [String: Date] = [:]
        var decisions = Set<String>()
        var dayRecordIDs = Set<String>()
        try handle.seek(toOffset: UInt64(TraceBackupService.header.count))
        for (section, id) in zip(manifest.sections, ids) {
            try Task.checkCancellation()
            guard try readExact(1, from: handle).first == id.rawValue else {
                throw Failure.invalidSection
            }
            let byteCount = try decodeLength(readExact(8, from: handle))
            let sectionStart = try handle.offset()
            guard byteCount == section.byteCount,
                  sectionStart <= manifestOffset,
                  byteCount <= manifestOffset - sectionStart else {
                throw Failure.invalidSection
            }
            let summary = try inspectSection(
                id, byteCount: byteCount, handle: handle, decoder: decoder,
                workouts: &seenWorkouts, photos: &seenPhotos, captures: &seenCaptures, routes: &routeOwners,
                hiddenPhotos: &seenHiddenPhotos, reviewHistory: &seenReviewHistory,
                observations: &observations, decisions: &decisions, dayRecordIDs: &dayRecordIDs,
                onRecord: onRecord)
            guard summary.count == section.recordCount else { throw Failure.recordCountMismatch }
            guard id != .preferences || summary.count == 1 else { throw Failure.recordCountMismatch }
            guard summary.sha256 == section.sha256 else { throw Failure.checksumMismatch }
        }
        guard try handle.offset() == manifestOffset else { throw Failure.invalidSection }
        guard decisions == Set(observations.keys) else { throw Failure.brokenRelationship }
        return manifest
    }

    private static func inspectSection(
        _ id: TraceBackupService.SectionID,
        byteCount: UInt64,
        handle: FileHandle,
        decoder: JSONDecoder,
        workouts: inout Set<String>,
        photos: inout Set<String>,
        captures: inout Set<String>,
        routes: inout [String: String],
        hiddenPhotos: inout Set<String>,
        reviewHistory: inout Set<String>,
        observations: inout [String: Date],
        decisions: inout Set<String>,
        dayRecordIDs: inout Set<String>,
        onRecord: ((TraceBackupService.SectionID, Data) throws -> Void)?
    ) throws -> (count: Int, sha256: String) {
        var remaining = byteCount
        var pending = Data()
        var hash = SHA256()
        var count = 0
        while remaining > 0 {
            try Task.checkCancellation()
            let amount = Int(min(remaining, 64 * 1_024))
            let chunk = try readExact(amount, from: handle)
            hash.update(data: chunk)
            remaining -= UInt64(chunk.count)
            pending.append(chunk)
            while let end = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<end])
                pending.removeSubrange(...end)
                guard !line.isEmpty, line.count <= maximumRecordBytes else {
                    throw Failure.invalidRecord
                }
                try inspectRecord(id, line: line, decoder: decoder,
                                  workouts: &workouts, photos: &photos, captures: &captures, routes: &routes,
                                  hiddenPhotos: &hiddenPhotos, reviewHistory: &reviewHistory)
                // Evidence relationships are validated before handing records to restore.
                try inspectEvidence(id, line: line, decoder: decoder,
                                    observations: &observations, decisions: &decisions)
                if id == .dayRecords {
                    let record: DayRecordValue
                    do { record = try decoder.decode(DayRecordValue.self, from: line) }
                    catch { throw Failure.invalidRecord }
                    guard record.isValid else { throw Failure.invalidRecord }
                    guard dayRecordIDs.insert(record.id).inserted else { throw Failure.duplicateIdentifier }
                }
                try onRecord?(id, line)
                count += 1
            }
            guard pending.count <= maximumRecordBytes else { throw Failure.oversized }
        }
        guard pending.isEmpty else { throw Failure.truncated }
        let sha256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return (count, sha256)
    }

    private static func inspectRecord(
        _ id: TraceBackupService.SectionID,
        line: Data,
        decoder: JSONDecoder,
        workouts: inout Set<String>,
        photos: inout Set<String>,
        captures: inout Set<String>,
        routes: inout [String: String],
        hiddenPhotos: inout Set<String>,
        reviewHistory: inout Set<String>
    ) throws {
        do {
            switch id {
            case .footprints:
                let item = try decoder.decode(BackupFootprint.self, from: line)
                guard validCoordinate(item.latitude, item.longitude),
                      item.timestamp.timeIntervalSince1970.isFinite else { throw Failure.invalidRecord }
                if let id = item.captureID {
                    guard UUID(uuidString: id) != nil else { throw Failure.invalidRecord }
                    guard captures.insert(id).inserted else { throw Failure.duplicateIdentifier }
                }
                if let value = item.receivedAt {
                    guard value.timeIntervalSince1970.isFinite else { throw Failure.invalidRecord }
                }
                if let channel = item.captureChannelRaw {
                    guard LocationSampleSource(rawValue: channel) != nil else { throw Failure.invalidRecord }
                }
                for value in [item.observedSpeed, item.verticalAccuracy] {
                    if let value {
                        guard value.isFinite && value >= 0 else { throw Failure.invalidRecord }
                    }
                }
                if let confidence = item.processingConfidence {
                    guard confidence.isFinite && (0...1).contains(confidence) else { throw Failure.invalidRecord }
                }
                if let version = item.processingVersion {
                    guard !version.isEmpty && version.utf8.count <= 128 else { throw Failure.invalidRecord }
                }
            case .photos:
                let item = try decoder.decode(BackupPhoto.self, from: line)
                guard !item.localIdentifier.isEmpty,
                      item.timestamp.timeIntervalSince1970.isFinite,
                      (!item.hasLocation || validCoordinate(item.latitude, item.longitude)) else {
                    throw Failure.invalidRecord
                }
                guard photos.insert(item.localIdentifier).inserted else { throw Failure.duplicateIdentifier }
            case .workouts:
                let item = try decoder.decode(BackupWorkout.self, from: line)
                guard !item.healthKitUUID.isEmpty,
                      item.startDate <= item.endDate else { throw Failure.invalidRecord }
                guard workouts.insert(item.healthKitUUID).inserted else { throw Failure.duplicateIdentifier }
            case .workoutRoutes:
                let item = try decoder.decode(BackupWorkoutRoute.self, from: line)
                guard !item.routeID.isEmpty, workouts.contains(item.workoutID) else {
                    throw Failure.brokenRelationship
                }
                guard routes.updateValue(item.workoutID, forKey: item.routeID) == nil else {
                    throw Failure.duplicateIdentifier
                }
            case .workoutPoints:
                let item = try decoder.decode(BackupWorkoutPoint.self, from: line)
                guard validCoordinate(item.latitude, item.longitude),
                      workouts.contains(item.workoutID),
                      item.routeID == nil || routes[item.routeID!] == item.workoutID else {
                    throw Failure.brokenRelationship
                }
            case .hiddenPhotos:
                let item = try decoder.decode(BackupHiddenPhoto.self, from: line)
                guard !item.localIdentifier.isEmpty else { throw Failure.invalidRecord }
                guard hiddenPhotos.insert(item.localIdentifier).inserted else {
                    throw Failure.duplicateIdentifier
                }
            case .reviewHistory:
                let item = try decoder.decode(BackupReviewHistory.self, from: line)
                guard !item.localIdentifier.isEmpty,
                      item.reviewCount >= 0,
                      item.lastReviewedAt?.isFinite ?? true else { throw Failure.invalidRecord }
                guard reviewHistory.insert(item.localIdentifier).inserted else {
                    throw Failure.duplicateIdentifier
                }
            case .preferences:
                _ = try decoder.decode(TraceBackupPreferences.self, from: line)
            case .observations, .processingDecisions, .dayRecords:
                break // Validated by inspectEvidence, with its own stable-identity namespace.
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.invalidRecord
        }
    }

    private static func inspectEvidence(_ id: TraceBackupService.SectionID, line: Data,
                                        decoder: JSONDecoder, observations: inout [String: Date],
                                        decisions: inout Set<String>) throws {
        do {
            switch id {
            case .observations:
                let item = try decoder.decode(BackupObservation.self, from: line).sample
                guard ObservationEvidenceStore.isPersistable(item) else { throw Failure.invalidRecord }
                guard observations.updateValue(item.timestamp, forKey: item.observationID.uuidString) == nil
                else { throw Failure.duplicateIdentifier }
            case .processingDecisions:
                let item = try decoder.decode(BackupProcessingDecision.self, from: line)
                guard observations[item.observationID] == item.timestamp else { throw Failure.brokenRelationship }
                guard ObservationDisposition(rawValue: item.dispositionRaw) != nil,
                      !item.reason.isEmpty, item.reason.utf8.count <= 128,
                      !item.algorithmVersion.isEmpty, item.algorithmVersion.utf8.count <= 128,
                      item.configurationFingerprint.count == 64,
                      item.configurationFingerprint.allSatisfy({ $0.isHexDigit }),
                      item.processedAt.timeIntervalSince1970.isFinite,
                      item.segmentBreakReasonRaw.map({ TrackSegmentBreakReason(rawValue: $0) != nil }) ?? true,
                      item.confidence.map({ $0.isFinite && (0...1).contains($0) }) ?? true
                else { throw Failure.invalidRecord }
                guard decisions.insert(item.observationID).inserted else { throw Failure.duplicateIdentifier }
            default: break
            }
        } catch let error as Failure { throw error }
        catch { throw Failure.invalidRecord }
    }

    private static func validCoordinate(_ latitude: Double, _ longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
    }

    private static func readExact(_ count: Int, from handle: FileHandle) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw Failure.truncated
            }
            result.append(chunk)
        }
        return result
    }

    private static func decodeLength(_ data: Data) throws -> UInt64 {
        guard data.count == 8 else { throw Failure.truncated }
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}
