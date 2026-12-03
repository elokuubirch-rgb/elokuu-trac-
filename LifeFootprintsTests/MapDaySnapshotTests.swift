import XCTest
import SwiftData
@testable import LifeFootprints

@MainActor final class MapDaySnapshotTests: XCTestCase {
    func testIsolatedEventCannotSplitDatabaseOrCachedDayRoute() throws {
        let (container, cache, _, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(container)
        let base = start.addingTimeInterval(3600)
        let rows = [
            FootprintDraft(latitude: 31, longitude: 121, timestamp: base, source: "gps",
                trajectoryID: "measured", sessionID: "walking", segmentID: "walking:0", horizontalAccuracy: 5),
            FootprintDraft(latitude: 31, longitude: 121, timestamp: base.addingTimeInterval(0.1), source: "gps",
                trajectoryID: "event:wakeup", sessionID: "event:wakeup", segmentID: "event:wakeup:isolated", horizontalAccuracy: 5),
            FootprintDraft(latitude: 31, longitude: 121.00001, timestamp: base.addingTimeInterval(1), source: "gps",
                trajectoryID: "measured", sessionID: "walking", segmentID: "walking:0", horizontalAccuracy: 5)]
        for row in rows { context.insert(FootprintPoint(draft: row)) }
        try context.save()
        let interval = calendar.dateInterval(of: .day, for: start)!
        let fresh = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        let revision = DataRevisionSnapshot(trajectory: 1, photo: 0, place: 1, stats: 1)
        XCTAssertTrue(cache.save(fresh, revision: revision, safety: 0, inputs: 0,
            cursor: nil, now: base, calendar: calendar))
        let cached = try XCTUnwrap(cache.load(interval: interval, revision: revision,
            safety: 0, inputs: 0, journal: nil, now: base.addingTimeInterval(1), calendar: calendar))
        for points in [fresh.points, cached.points] {
            XCTAssertEqual(points.count, 3)
            let routes = MapScreen.makeRoutes(from: points, workout: false,
                presentationSystem: .wgs84, usesPersistentLODCache: false,
                matchedSegments: [:], includes: { _ in true }).routes
            XCTAssertEqual(routes.count, 1)
            XCTAssertEqual(routes.first?.renderGeometry.rawPoints.count, 2)
            XCTAssertEqual(points.filter { MapLayerSemantics.isIsolatedRecordingEvent($0) }.count, 1)
        }
    }

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    private var start: Date { calendar.date(from: .init(year: 2026, month: 10, day: 18))! }
    private func environment() throws -> (ModelContainer, MapDaySnapshotStore, LocationJournal, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let container = try ModelContainer(for: FootprintPoint.self, WorkoutRecord.self, WorkoutRouteRecord.self,
            WorkoutRoutePoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return (container, MapDaySnapshotStore(url: root.appendingPathComponent("day.plist")),
            try LocationJournal(url: root.appendingPathComponent("journal.sqlite")), root)
    }
    private func draft(_ index: Int, epoch: UUID) -> FootprintDraft {
        var d = FootprintDraft(latitude: 31, longitude: 121 + Double(index) * 0.0001,
            timestamp: start.addingTimeInterval(3600 + Double(index) * 5), source: "gps",
            sessionID: "walking", segmentID: "walking:segment:0", horizontalAccuracy: 5, speed: 2)
        d.recordingReceiptKey = "\(epoch.uuidString)/\(UUID().uuidString)/v2"
        return d
    }
    private func append(_ drafts: [FootprintDraft], journal: LocationJournal, acknowledged: Bool = true) throws {
        let checkpoint = RecordingCheckpoint(epoch: try journal.state().epoch)
        try journal.checkpoint(checkpoint, drafts: drafts, decisions: [:])
        if acknowledged { try journal.acknowledge(drafts.compactMap(\.recordingReceiptKey)) }
    }
    func testDayCacheReplaysBackgroundGPSWithSameResolutionAsDatabase() throws {
        let (container, cache, journal, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(container), epoch = try journal.state().epoch
        let old = [draft(0, epoch: epoch), draft(1, epoch: epoch)]
        for d in old { context.insert(FootprintPoint(draft: d)) }
        try context.save(); try append(old, journal: journal)
        let interval = calendar.dateInterval(of: .day, for: start)!
        let baseline = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        let cursor = try journal.mapCursor()
        XCTAssertTrue(cache.save(baseline, revision: .init(trajectory: 1, photo: 0, place: 1, stats: 1),
            safety: 0, inputs: 0, cursor: cursor, now: start.addingTimeInterval(4000), calendar: calendar))
        let added = [draft(2, epoch: epoch), draft(3, epoch: epoch)]
        for d in added { context.insert(FootprintPoint(draft: d)) }
        try context.save(); try append(added, journal: journal)
        let actual = try XCTUnwrap(cache.load(interval: interval,
            revision: .init(trajectory: 2, photo: 0, place: 2, stats: 2), safety: 0, inputs: 0,
            journal: journal, now: start.addingTimeInterval(5000), calendar: calendar))
        let expected = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        XCTAssertEqual(actual.points, expected.points)
        XCTAssertEqual(actual.points.count, 4)
        XCTAssertTrue(actual.points.allSatisfy { $0.t >= interval.start && $0.t < interval.end })
    }
    func testDayCacheRejectsYesterdayTimezoneDestructiveAndUnknownSourceChanges() throws {
        let (container, cache, _, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let interval = calendar.dateInterval(of: .day, for: start)!
        let result = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        let revision = DataRevisionSnapshot(trajectory: 1, photo: 0, place: 1, stats: 0)
        XCTAssertTrue(cache.save(result, revision: revision, safety: 0, inputs: 0, cursor: nil,
            now: start, calendar: calendar))
        XCTAssertNil(try cache.load(interval: .init(start: start.addingTimeInterval(-86400), duration: 86400),
            revision: revision, safety: 0, inputs: 0, journal: nil, now: start, calendar: calendar))
        XCTAssertNil(try cache.load(interval: interval, revision: revision, safety: 1, inputs: 0,
            journal: nil, now: start, calendar: calendar))
        XCTAssertNil(try cache.load(interval: interval, revision: revision, safety: 0, inputs: 1,
            journal: nil, now: start, calendar: calendar))
        var other = calendar; other.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertNil(try cache.load(interval: interval, revision: revision, safety: 0, inputs: 0,
            journal: nil, now: start, calendar: other))
    }
    func testPreviouslyPendingDraftIsRecoveredAndInFlightWriteIsRejected() throws {
        let (container, cache, journal, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = try journal.state().epoch, d = draft(1, epoch: epoch)
        try append([d], journal: journal, acknowledged: false)
        let cursor = try journal.mapCursor(), interval = calendar.dateInterval(of: .day, for: start)!
        let empty = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        XCTAssertTrue(cache.save(empty, revision: .init(trajectory: 0, photo: 0, place: 0, stats: 0),
            safety: 0, inputs: 0, cursor: cursor, now: start, calendar: calendar))
        XCTAssertThrowsError(try cache.load(interval: interval,
            revision: .init(trajectory: 1, photo: 0, place: 1, stats: 1), safety: 0, inputs: 0,
            journal: journal, now: start, calendar: calendar))
        try journal.acknowledge([d.recordingReceiptKey!])
        let loaded = try cache.load(interval: interval, revision: .init(trajectory: 1, photo: 0, place: 1, stats: 1),
            safety: 0, inputs: 0, journal: journal, now: start, calendar: calendar)
        XCTAssertEqual(loaded?.points.count, 1)
    }
    func testOnlyJournalBackedGPSAppendsKeepDayInputRevision() throws {
        let name = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        _ = DataRevisionStore.commit([.trajectory, .place], reason: "GPS", invalidatesDisplay: false,
            changedGPSSessions: ["walking"], journalBackedGPSAppend: true, defaults: defaults, publish: false)
        XCTAssertEqual(DataRevisionStore.mapDayInputRevision(defaults: defaults), 0)
        _ = DataRevisionStore.commit([.trajectory, .place], reason: "legacy GPS", invalidatesDisplay: false,
            changedGPSSessions: ["walking"], defaults: defaults, publish: false)
        XCTAssertEqual(DataRevisionStore.mapDayInputRevision(defaults: defaults), 1)
        _ = DataRevisionStore.commit(.trajectory, reason: "Health", invalidatesDisplay: false,
            workoutTrajectoriesOnly: true, defaults: defaults, publish: false)
        XCTAssertEqual(DataRevisionStore.mapDayInputRevision(defaults: defaults), 2)
    }

    func testJournalPruningAndRowIDReuseRejectTheOldCursor() throws {
        let (_, _, journal, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = try journal.state().epoch
        try append([draft(0, epoch: epoch)], journal: journal)
        let cursor = try journal.mapCursor()
        try journal.prune(before: Date.distantFuture)
        try append([draft(1, epoch: epoch)], journal: journal)
        XCTAssertEqual(try journal.mapCursor().rowID, cursor.rowID)
        XCTAssertThrowsError(try journal.mapDrafts(after: cursor))
    }

    func testCacheOverlayKeepsHealthSourceConflictResolutionIdentical() throws {
        let (container, cache, journal, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = ModelContext(container), epoch = try journal.state().epoch
        let samples = (0..<8).map { draft($0, epoch: epoch) }
        for (index, d) in samples.enumerated() {
            context.insert(WorkoutRoutePoint(workoutID: "walk", latitude: d.latitude, longitude: d.longitude,
                altitude: 1, timestamp: d.timestamp, routeID: "walk-route", pointIndex: index,
                horizontalAccuracy: 5, speed: 2))
        }
        for d in samples.prefix(2) { context.insert(FootprintPoint(draft: d)) }
        try context.save(); try append(Array(samples.prefix(2)), journal: journal)
        let interval = calendar.dateInterval(of: .day, for: start)!
        let baseline = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        XCTAssertTrue(cache.save(baseline, revision: .init(trajectory: 1, photo: 0, place: 1, stats: 0),
            safety: 0, inputs: 0, cursor: try journal.mapCursor(), now: start, calendar: calendar))
        for d in samples.dropFirst(2) { context.insert(FootprintPoint(draft: d)) }
        try context.save(); try append(Array(samples.dropFirst(2)), journal: journal)
        let actual = try XCTUnwrap(cache.load(interval: interval,
            revision: .init(trajectory: 2, photo: 0, place: 2, stats: 0), safety: 0, inputs: 0,
            journal: journal, now: start, calendar: calendar))
        let expected = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        let ordered: ([FootprintSnapshot]) -> [FootprintSnapshot] = { $0.sorted {
            $0.t == $1.t ? $0.source < $1.source : $0.t < $1.t
        } }
        XCTAssertEqual(ordered(actual.points), ordered(expected.points))
        XCTAssertTrue(actual.points.contains { $0.source == "health" })
    }

    func testExpiredCorruptCacheAndMissingReadOnlyJournalFallBack() throws {
        let (container, cache, _, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing/journal.sqlite")
        XCTAssertThrowsError(try LocationJournal(url: missing, readOnly: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.deletingLastPathComponent().path))
        let interval = calendar.dateInterval(of: .day, for: start)!
        let revision = DataRevisionSnapshot(trajectory: 0, photo: 0, place: 0, stats: 0)
        XCTAssertTrue(cache.save(try MapBootstrapSnapshotLoader.load(container: container, interval: interval),
            revision: revision, safety: 0, inputs: 0, cursor: nil, now: start, calendar: calendar))
        XCTAssertNil(try cache.load(interval: interval, revision: revision, safety: 0, inputs: 0,
            journal: nil, now: start.addingTimeInterval(2 * 86400), calendar: calendar))
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("day.plist"))
        XCTAssertNil(try cache.load(interval: interval, revision: revision, safety: 0, inputs: 0,
            journal: nil, now: start, calendar: calendar))
    }

    func testPendingNewSessionAcrossMidnightKeepsContextButDisplaysOnlyToday() throws {
        let (container, cache, journal, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = try journal.state().epoch, context = ModelContext(container)
        let samples = (0..<8).map { index -> FootprintDraft in
            var d = draft(index, epoch: epoch)
            d.timestamp = start.addingTimeInterval(Double(index * 10 - 30))
            return d
        }
        try append(Array(samples.prefix(3)), journal: journal, acknowledged: false)
        let interval = calendar.dateInterval(of: .day, for: start)!
        let empty = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        XCTAssertTrue(cache.save(empty, revision: .init(trajectory: 0, photo: 0, place: 0, stats: 0),
            safety: 0, inputs: 0, cursor: try journal.mapCursor(), now: start, calendar: calendar))
        for d in samples { context.insert(FootprintPoint(draft: d)) }
        try context.save()
        try journal.acknowledge(samples.prefix(3).compactMap(\.recordingReceiptKey))
        try append(Array(samples.dropFirst(3)), journal: journal)
        let actual = try XCTUnwrap(cache.load(interval: interval,
            revision: .init(trajectory: 1, photo: 0, place: 1, stats: 0), safety: 0, inputs: 0,
            journal: journal, now: start, calendar: calendar))
        let expected = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
        XCTAssertEqual(actual.roadMatchTrajectories, expected.roadMatchTrajectories)
        XCTAssertEqual(actual.points, expected.points)
        XCTAssertEqual(actual.points.count, 5)
        XCTAssertTrue(actual.points.allSatisfy { $0.t >= interval.start && $0.t < interval.end })
    }
}
