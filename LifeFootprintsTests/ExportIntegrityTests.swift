import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class ExportIntegrityTests: XCTestCase {
    func testExportReadsPersistedFootprintsAndWorkoutRoutesWithoutMapSnapshot() throws {
        let container = try ModelContainer(
            for: FootprintPoint.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let takenAt = Date(timeIntervalSince1970: 1_700_000_000)
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 31.2, longitude: 121.4, timestamp: takenAt,
            source: "gps", trajectoryID: "track-1", sessionID: "session-1",
            segmentID: "segment-1", horizontalAccuracy: 4)))
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 31.2, longitude: 121.4, timestamp: takenAt,
            source: "gps", trajectoryID: "track-1", sessionID: "session-1",
            segmentID: "segment-1", horizontalAccuracy: 4)))
        context.insert(WorkoutRoutePoint(
            workoutID: "workout-1", latitude: 31.3, longitude: 121.5,
            altitude: 10, timestamp: takenAt.addingTimeInterval(60),
            routeID: "route-1", segmentIndex: 0, pointIndex: 4))
        try context.save()

        let url = try FootprintExportService.exportCSV(from: container)
        defer { try? FileManager.default.removeItem(at: url) }
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines.filter { $0.hasPrefix("footprint,") }.count, 2,
                       "Repeated measurements are facts and must remain separate")
        XCTAssertEqual(lines.filter { $0.hasPrefix("workout_route,") }.count, 1)
        XCTAssertTrue(lines[0].contains("coordinate_system"))
        XCTAssertTrue(lines[0].contains("segment_index,point_index"))
        XCTAssertTrue(text.contains("track-1,session-1,segment-1"))
        XCTAssertTrue(text.contains("workout-1,route-1,0,4"))
        XCTAssertTrue(text.contains("2023-11-14T22:13:20.000Z"))
    }

    func testExportedCSVCanBeImportedAgain() throws {
        let container = try ModelContainer(
            for: FootprintPoint.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let takenAt = Date(timeIntervalSince1970: 1_700_000_000.123)
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 31.2, longitude: 121.4, timestamp: takenAt, source: "gps")))
        try context.save()

        let url = try FootprintExportService.exportCSV(from: container)
        defer { try? FileManager.default.removeItem(at: url) }
        let parsed = CSVParser.parse(try String(contentsOf: url, encoding: .utf8))
        let mapped = parsed.validatedPoints(CSVParser.smartMapping(parsed))
        XCTAssertTrue(mapped.issues.isEmpty)
        XCTAssertEqual(mapped.points.count, 1)
        XCTAssertEqual(mapped.points[0].timestamp.timeIntervalSince1970, 1_700_000_000.123, accuracy: 0.01)
    }

    func testExportEscapesTextFieldsAndDoesNotPublishAfterCancellation() async throws {
        let container = try ModelContainer(
            for: FootprintPoint.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        context.insert(FootprintPoint(draft: FootprintDraft(
            latitude: 1, longitude: 2, timestamp: Date(timeIntervalSince1970: 1),
            source: "import,\"test\"")))
        try context.save()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = try FootprintExportService.exportCSV(from: container, directory: folder)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8)
            .contains("\"import,\"\"test\"\"\""))

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FootprintExportService.exportCSV(from: container, directory: folder)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled export must not publish a file")
        } catch is CancellationError {
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testExportPagesBeyondFirstBatchWithoutDroppingMeasurements() throws {
        let container = try ModelContainer(
            for: FootprintPoint.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        for index in 0..<(FootprintExportService.pageSize + 3) {
            context.insert(FootprintPoint(draft: FootprintDraft(
                latitude: 30 + Double(index) / 100_000,
                longitude: 120, timestamp: Date(timeIntervalSince1970: Double(index)),
                source: "gps")))
        }
        try context.save()

        let url = try FootprintExportService.exportCSV(from: container)
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, FootprintExportService.pageSize + 4)
        XCTAssertTrue(lines.last?.contains("30.02002") == true)
    }

    func testExportFailsClearlyWhenDestinationIsNotDirectory() throws {
        let container = try ModelContainer(
            for: FootprintPoint.self, WorkoutRoutePoint.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try FootprintExportService.exportCSV(from: container, directory: file))
    }
}
