import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class TraceBackupTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func makeDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testBackupContainsAllFactSectionsAndSelectedUserState() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let now = Date(timeIntervalSince1970: 1_700_000_000.123)
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 31.2, longitude: 121.4, timestamp: now, source: "gps",
            trajectoryID: "trajectory", sessionID: "session", segmentID: "segment")))
        context.insert(PhotoRecord(
            localIdentifier: "photo-no-gps", latitude: 0, longitude: 0,
            timestamp: now, thumbnailPath: "/device-only/thumb.jpg", hasLocation: false))
        context.insert(WorkoutRecord(
            healthKitUUID: "workout", workoutType: "running", startDate: now,
            endDate: now.addingTimeInterval(60), duration: 60, distanceMeters: 100,
            caloriesKCal: 10, elevationGain: 2, routeAvailable: true))
        context.insert(WorkoutRouteRecord(routeID: "route", workoutID: "workout"))
        context.insert(WorkoutRoutePoint(
            workoutID: "workout", latitude: 31.2, longitude: 121.4,
            altitude: 10, timestamp: now, routeID: "route", segmentIndex: 1, pointIndex: 2))
        try context.save()
        let suiteName = "backup-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("fr", forKey: "appLanguage")
        defaults.set(["hidden-photo"], forKey: "hiddenPhotoLocalIdentifiers")
        defaults.set(Data("{\"photo-no-gps\":{\"reviewCount\":1}}".utf8),
                     forKey: "reviewPhotoHistoryV1")
        defaults.set(Data("device-only-anchor".utf8), forKey: "healthKitAnchor")
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = try TraceBackupService.create(
            from: container, defaults: defaults, directory: directory)
        XCTAssertEqual(url.pathExtension, "tracebackup")
        let manifest = try TraceBackupValidation.validate(url)
        XCTAssertEqual(manifest.formatVersion, 1)
        XCTAssertEqual(manifest.schemaVersion, 2)
        XCTAssertFalse(manifest.includesOriginalPhotos)
        XCTAssertEqual(manifest.sections.map(\.recordCount), [1, 1, 1, 1, 1, 1, 1, 1])
        XCTAssertTrue(manifest.sections.allSatisfy { $0.sha256.count == 64 })
        let bytes = try Data(contentsOf: url)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.contains("photo-no-gps"))
        XCTAssertTrue(text.contains("hidden-photo"))
        XCTAssertFalse(text.contains("/device-only/thumb.jpg"))
        XCTAssertFalse(text.contains("device-only-anchor"))
        let prepared = try TraceRestorePreparation.prepare(url, in: directory)
        XCTAssertEqual(prepared.hiddenPhotoIDs, ["hidden-photo"])
        XCTAssertEqual(prepared.reviewHistory["photo-no-gps"]?.reviewCount, 1)
    }

    func testCorruptionAndTruncationAreRejected() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 10, longitude: 20, timestamp: Date(), source: "csv")))
        try context.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TraceBackupService.create(from: container, directory: directory)
        var bytes = try Data(contentsOf: url)
        let corrupt = directory.appendingPathComponent("corrupt.tracebackup")
        bytes[18] ^= 0x01
        try bytes.write(to: corrupt)
        XCTAssertThrowsError(try TraceBackupValidation.validate(corrupt))

        let truncated = directory.appendingPathComponent("truncated.tracebackup")
        try Data(bytes.prefix(bytes.count / 2)).write(to: truncated)
        XCTAssertThrowsError(try TraceBackupValidation.validate(truncated))
    }

    func testBrokenRouteRelationshipNeverPublishesBackup() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        context.insert(WorkoutRouteRecord(routeID: "orphan", workoutID: "missing"))
        try context.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertThrowsError(try TraceBackupService.create(from: container, directory: directory))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testCancellationRemovesStagingFile() async throws {
        let container = try makeContainer()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TraceBackupService.create(from: container, directory: directory)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled backup must not publish a file")
        } catch is CancellationError {
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testSourceChangeDuringBackupRejectsStagingFile() throws {
        let container = try makeContainer()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "dataRevision.trajectory.v1"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        XCTAssertThrowsError(try TraceBackupService.create(
            from: container, directory: directory, beforePublish: {
                DataRevisionStore.commit([.trajectory], reason: "backup-test", invalidatesDisplay: false)
            })) { error in
                XCTAssertTrue(error is TraceBackupService.Failure)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testRecordingCommitDuringBackupDoesNotFailIt() throws {
        let container = try makeContainer()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "dataRevision.trajectory.v1"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let file = try TraceBackupService.create(
            from: container, directory: directory, beforePublish: {
                DataRevisionStore.commit([.trajectory, .place, .stats], reason: "FootprintStore.trackBatch",
                                         invalidatesDisplay: false)
            })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testFutureFormatVersionIsRejected() throws {
        let container = try makeContainer()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try TraceBackupService.create(from: container, directory: directory)
        let manifest = try TraceBackupValidation.validate(url)
        let original = try Data(contentsOf: url)
        let oldManifestLength = original.suffix(16).prefix(8).reduce(UInt64(0)) {
            ($0 << 8) | UInt64($1)
        }
        let prefixLength = original.count - 16 - Int(oldManifestLength)
        let future = TraceBackupManifest(
            formatVersion: 999, schemaVersion: manifest.schemaVersion,
            createdAt: manifest.createdAt, sections: manifest.sections,
            includesOriginalPhotos: false)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let replacement = try encoder.encode(future)
        var bytes = Data(original.prefix(prefixLength))
        bytes.append(replacement)
        bytes.append(TraceBackupService.encodeLength(UInt64(replacement.count)))
        bytes.append(TraceBackupService.footer)
        let futureURL = directory.appendingPathComponent("future.tracebackup")
        try bytes.write(to: futureURL)
        XCTAssertThrowsError(try TraceBackupValidation.validate(futureURL)) { error in
            XCTAssertEqual(error as? TraceBackupValidation.Failure, .unsupportedVersion)
        }
    }

    func testDuplicatePhotoReferenceIsRejected() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(PhotoRecord(localIdentifier: "duplicate", latitude: 0,
                                   longitude: 0, timestamp: date, hasLocation: false))
        context.insert(PhotoRecord(localIdentifier: "duplicate", latitude: 0,
                                   longitude: 0, timestamp: date, hasLocation: false))
        try context.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try TraceBackupService.create(from: container, directory: directory))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testValidatedRestorePreparationKeepsLiveStoreUntouched() throws {
        let source = try makeContainer()
        let sourceContext = ModelContext(source)
        let date = Date(timeIntervalSince1970: 1_700_000_000.125)
        for _ in 0..<2 {
            sourceContext.insert(FootprintPoint(draft: FootprintDraft(
                latitude: 31.2, longitude: 121.4, timestamp: date,
                source: "gps", trajectoryID: "same-visit")))
        }
        sourceContext.insert(PhotoRecord(
            localIdentifier: "screenshot", latitude: 0, longitude: 0,
            timestamp: date, hasLocation: false))
        try sourceContext.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = try TraceBackupService.create(from: source, directory: directory)

        let prepared = try TraceRestorePreparation.prepare(backup, in: directory)
        let restoredContext = ModelContext(prepared.container)
        let points = try restoredContext.fetch(FetchDescriptor<FootprintPoint>())
        let photos = try restoredContext.fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(points.count, 2, "Repeated facts must not be collapsed")
        XCTAssertEqual(points.map(\.trajectoryID), ["same-visit", "same-visit"])
        XCTAssertEqual(points[0].timestamp, date)
        XCTAssertEqual(photos.count, 1)
        XCTAssertFalse(photos[0].hasLocation)
        XCTAssertNil(photos[0].thumbnailPath)
        XCTAssertEqual(try sourceContext.fetchCount(FetchDescriptor<FootprintPoint>()), 2)
        XCTAssertEqual(try sourceContext.fetchCount(FetchDescriptor<PhotoRecord>()), 1)
        XCTAssertTrue(prepared.directory.path.hasPrefix(directory.path))
    }

    func testInvalidBackupDoesNotLeavePreparedDatabase() throws {
        let source = try makeContainer()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = try TraceBackupService.create(from: source, directory: directory)
        var bytes = try Data(contentsOf: backup)
        bytes.removeLast()
        let broken = directory.appendingPathComponent("broken.tracebackup")
        try bytes.write(to: broken)
        XCTAssertThrowsError(try TraceRestorePreparation.prepare(broken, in: directory))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(names), Set([backup.lastPathComponent, broken.lastPathComponent]))
    }

    func testBackupAndPreparedRestoreCrossPaginationBoundary() throws {
        let source = try makeContainer()
        let context = ModelContext(source)
        for index in 0..<(TraceBackupService.pageSize + 3) {
            context.insert(FootprintPoint(draft: FootprintDraft(
                latitude: 30 + Double(index) / 100_000,
                longitude: 120, timestamp: Date(timeIntervalSince1970: Double(index)),
                source: index.isMultiple(of: 2) ? "gps" : "csv")))
        }
        try context.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = try TraceBackupService.create(from: source, directory: directory)
        let manifest = try TraceBackupValidation.validate(backup)
        XCTAssertEqual(manifest.sections.first?.recordCount, TraceBackupService.pageSize + 3)
        let prepared = try TraceRestorePreparation.prepare(backup, in: directory)
        let audit = ModelContext(prepared.container)
        XCTAssertEqual(try audit.fetchCount(FetchDescriptor<FootprintPoint>()),
                       TraceBackupService.pageSize + 3)
    }

    func testPreparedRestorePreservesPhotoWorkoutAndRouteFields() throws {
        let source = try makeContainer()
        let context = ModelContext(source)
        let date = Date(timeIntervalSince1970: 1_700_000_321.25)
        context.insert(PhotoRecord(
            localIdentifier: "located-photo", latitude: 35.7, longitude: 139.7,
            timestamp: date, altitude: 42, hasLocation: true))
        context.insert(WorkoutRecord(
            healthKitUUID: "workout-fields", workoutType: "cycling", startDate: date,
            endDate: date.addingTimeInterval(90), duration: 90, distanceMeters: 450,
            caloriesKCal: 12, elevationGain: 8, routeAvailable: true))
        context.insert(WorkoutRouteRecord(
            routeID: "route-fields", workoutID: "workout-fields",
            sourceIdentifier: "source-id", sourceName: "source-name",
            deviceIdentifier: "device-id", createdAt: date))
        try context.save()
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let backup = try TraceBackupService.create(from: source, directory: directory)
        let prepared = try TraceRestorePreparation.prepare(backup, in: directory)
        let restored = ModelContext(prepared.container)
        let photo = try XCTUnwrap(restored.fetch(FetchDescriptor<PhotoRecord>()).first)
        XCTAssertEqual(photo.localIdentifier, "located-photo")
        XCTAssertEqual(photo.latitude, 35.7)
        XCTAssertEqual(photo.longitude, 139.7)
        XCTAssertEqual(photo.altitude, 42)
        XCTAssertTrue(photo.hasLocation)
        let workout = try XCTUnwrap(restored.fetch(FetchDescriptor<WorkoutRecord>()).first)
        XCTAssertEqual(workout.healthKitUUID, "workout-fields")
        XCTAssertEqual(workout.workoutType, "cycling")
        XCTAssertEqual(workout.distanceMeters, 450)
        XCTAssertEqual(workout.caloriesKCal, 12)
        let route = try XCTUnwrap(restored.fetch(FetchDescriptor<WorkoutRouteRecord>()).first)
        XCTAssertEqual(route.routeID, "route-fields")
        XCTAssertEqual(route.workoutID, "workout-fields")
        XCTAssertEqual(route.sourceIdentifier, "source-id")
        XCTAssertEqual(route.sourceName, "source-name")
        XCTAssertEqual(route.deviceIdentifier, "device-id")
    }
}
