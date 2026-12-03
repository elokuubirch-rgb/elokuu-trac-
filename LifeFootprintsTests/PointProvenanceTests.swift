import XCTest
import SwiftData
@testable import LifeFootprints

@MainActor
final class PointProvenanceTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_800_000_000)

    private func recordedDraft() throws -> FootprintDraft {
        var pipeline = CoreLocationPipeline()
        let raw = RawLocationSample(latitude: 31, longitude: 121, timestamp: time,
            altitude: 42, speed: -1, course: 90, horizontalAccuracy: 5,
            verticalAccuracy: 8, source: .significantChange,
            receivedAt: time.addingTimeInterval(3))
        _ = pipeline.process(raw, now: time.addingTimeInterval(3),
                             wantsDisplay: false, wantsTrack: true)
        let point = try XCTUnwrap(pipeline.flushTrack().first)
        var recorder = AutomaticTrajectoryRecorder()
        let first = recorder.draft(for: point)
        let replay = recorder.draft(for: point)
        XCTAssertEqual(first.captureID, point.candidateID.uuidString)
        XCTAssertEqual(first.captureID, replay.captureID,
                       "Finalization must not create a second observation identity")
        return first
    }

    func testPipelinePreservesReceptionChannelAndUnknownSystemSpeed() throws {
        let draft = try recordedDraft()
        XCTAssertEqual(draft.receivedAt, time.addingTimeInterval(3))
        XCTAssertEqual(draft.captureChannelRaw, "significantChange")
        XCTAssertNil(draft.observedSpeed, "Unknown system speed must not be invented as zero")
        XCTAssertEqual(draft.speed, 0, "Derived speed is a separate interpretation")
        XCTAssertEqual(draft.verticalAccuracy, 8)
        XCTAssertEqual(draft.processingVersion, "location-pipeline-v3")
        XCTAssertNotNil(draft.processingConfidence)
    }

    func testProvenanceSurvivesDurableSpoolSQLiteBackupAndRestore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("point-provenance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("spool.plist")
        let draft = try recordedDraft()
        let spool = PersistentTrackSpool(url: log)
        XCTAssertNotNil(spool.enqueue(draft))
        let replay = try XCTUnwrap(PersistentTrackSpool(url: log).pending.first)
        XCTAssertEqual(replay, draft)
        let container = try ModelContainer(for: FootprintPoint.self, PhotoRecord.self,
            WorkoutRecord.self, WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("facts.store")))
        let context = ModelContext(container)
        context.insert(FootprintPoint(draft: replay))
        try context.save()
        let backup = try TraceBackupService.create(from: container, directory: directory)
        let restored = try TraceRestorePreparation.prepare(backup, in: directory)
        let point = try XCTUnwrap(ModelContext(restored.container)
            .fetch(FetchDescriptor<FootprintPoint>()).first)
        XCTAssertEqual(point.captureID, draft.captureID)
        XCTAssertEqual(point.receivedAt, draft.receivedAt)
        XCTAssertEqual(point.captureChannelRaw, draft.captureChannelRaw)
        XCTAssertNil(point.observedSpeed)
        XCTAssertEqual(point.verticalAccuracy, draft.verticalAccuracy)
        XCTAssertEqual(point.processingVersion, draft.processingVersion)
        XCTAssertEqual(point.processingConfidence, draft.processingConfidence)
        let csv = try FootprintExportService.exportCSV(from: restored.container, directory: directory)
        let text = try String(contentsOf: csv, encoding: .utf8)
        XCTAssertTrue(text.contains("capture_id,received_at_utc,capture_channel,observed_speed"))
        XCTAssertTrue(text.contains(try XCTUnwrap(draft.captureID)))
        XCTAssertTrue(text.contains("significantChange"))
        XCTAssertTrue(text.contains("location-pipeline-v3"))
        let rows = text.split(separator: "\n")
        XCTAssertEqual(rows[0].split(separator: ",", omittingEmptySubsequences: false).count,
                       rows[1].split(separator: ",", omittingEmptySubsequences: false).count)
    }

    func testLegacyDraftHasNoInventedProvenance() throws {
        let json = Data("{\"latitude\":31,\"longitude\":121,\"timestamp\":0,\"source\":\"gps\",\"rawLatitude\":31,\"rawLongitude\":121,\"sourceCoordinateSystem\":\"unknown\"}".utf8)
        let draft = try JSONDecoder().decode(FootprintDraft.self, from: json)
        let point = FootprintPoint(draft: draft)
        XCTAssertNil(point.captureChannelRaw)
        XCTAssertNil(point.receivedAt)
        XCTAssertNil(point.processingVersion)
        XCTAssertNil(point.processingConfidence)
        XCTAssertNil(point.observedSpeed)
    }

    func testLegacyBackupRemainsReadableAndFutureSchemaIsRejected() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("point-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A legacy fixture really has the pre-evidence five models/eight sections.
        let source = try ModelContainer(for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(source)
        context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31, longitude: 121,
            timestamp: time, source: "gps")))
        try context.save()
        let backup = try TraceBackupService.create(from: source, directory: directory)
        let manifest = try TraceBackupValidation.validate(backup)
        XCTAssertEqual(manifest.schemaVersion, 2)
        let original = try Data(contentsOf: backup)
        let length = original.suffix(16).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        for version in [1, 2, TraceBackupManifest.currentSchemaVersion + 1] {
            let replacement = TraceBackupManifest(formatVersion: 1, schemaVersion: version,
                createdAt: manifest.createdAt, sections: manifest.sections, includesOriginalPhotos: false)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            var bytes = Data(original.prefix(original.count - 16 - Int(length)))
            let data = try encoder.encode(replacement)
            bytes.append(data)
            bytes.append(TraceBackupService.encodeLength(UInt64(data.count)))
            bytes.append(TraceBackupService.footer)
            let url = directory.appendingPathComponent("version-\(version).tracebackup")
            try bytes.write(to: url)
            if version <= 2 {
                let candidate = try TraceRestoreRequest.prepare(url, in: directory)
                let live = directory.appendingPathComponent("old-backup-\(version).store")
                try TraceRestoreRequest.schedule(candidate, for: live)
                let suite = "point-schema-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let restored = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live), defaults: defaults)
                let point = try XCTUnwrap(ModelContext(restored).fetch(FetchDescriptor<FootprintPoint>()).first)
                XCTAssertNil(point.captureChannelRaw)
                XCTAssertNil(point.receivedAt)
            } else {
                XCTAssertThrowsError(try TraceBackupValidation.validate(url)) {
                    XCTAssertEqual($0 as? TraceBackupValidation.Failure, .unsupportedVersion)
                }
            }
        }
    }
}
