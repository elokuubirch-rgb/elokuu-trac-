import XCTest
import MapKit
@testable import LifeFootprints

final class MapTimeScopeTests: XCTestCase {
    func testIsolatedWakeupDoesNotSplitContinuousMeasuredRoute() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let measured = (0..<2).map { index in
            FootprintSnapshot(lat: 31, lon: 121 + Double(index) * 0.00001,
                t: base.addingTimeInterval(Double(index)), source: "gps",
                trajectoryID: "recording", sessionID: "session", segmentID: "segment")
        }
        let event = FootprintSnapshot(lat: 31, lon: 121, t: base.addingTimeInterval(0.1),
            source: "gps", trajectoryID: "event:wakeup", sessionID: "event:wakeup",
            segmentID: "event:wakeup:isolated")
        let input = [measured[0], event, measured[1]]
        let routes = MapScreen.makeRoutes(from: input, workout: false,
            presentationSystem: .wgs84, usesPersistentLODCache: false,
            matchedSegments: [:], includes: { _ in true }).routes
        XCTAssertEqual(routes.count, 1, "An event must not flush an otherwise continuous measured line")
        XCTAssertEqual(routes.first?.renderGeometry.rawPoints.count, 2)
        XCTAssertEqual(MapLayerSemantics.footprintDots(input).count, 3,
            "The independent event remains available as a point")
    }

    func testEventIsolationRequiresTheDurableGPSIdentity() {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        for (source, session, segment) in [("csv", "event:x", "event:x:isolated"),
            ("gps", "normal-session", "event:x:isolated"), ("gps", "event:x", "normal-segment")] {
            let point = FootprintSnapshot(lat: 31, lon: 121, t: time, source: source,
                trajectoryID: "event:x", sessionID: session, segmentID: segment)
            XCTAssertFalse(MapLayerSemantics.isIsolatedRecordingEvent(point))
        }
    }

    func testIsolatedEventDoesNotJoinDifferentMeasuredSegments() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let input = [
            FootprintSnapshot(lat: 31, lon: 121, t: base, source: "gps",
                trajectoryID: "recording", sessionID: "session", segmentID: "before"),
            FootprintSnapshot(lat: 31, lon: 121, t: base.addingTimeInterval(1), source: "gps",
                trajectoryID: "event:visit", sessionID: "event:visit", segmentID: "event:visit:isolated"),
            FootprintSnapshot(lat: 31, lon: 121.0001, t: base.addingTimeInterval(300), source: "gps",
                trajectoryID: "recording", sessionID: "session", segmentID: "after")]
        XCTAssertTrue(MapScreen.makeRoutes(from: input, workout: false,
            presentationSystem: .wgs84, usesPersistentLODCache: false,
            matchedSegments: [:], includes: { _ in true }).routes.isEmpty)
    }

    func testComputedScopeLabelsFollowExplicitAppLanguage() {
        for (language, today, overview) in [(AppLanguage.simplifiedChinese, "今天", "总览"),
            (.traditionalChinese, "今天", "總覽"), (.english, "Today", "Overview"),
            (.french, "Aujourd’hui", "Vue d’ensemble")] {
            XCTAssertEqual(language.localizedString("今天"), today)
            XCTAssertEqual(language.localizedString("总览"), overview)
        }
    }

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    private func date(_ day: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }

    func testTodayUsesLocalMidnightAndExcludesNextMidnight() throws {
        let now = date(9, hour: 12)
        let scope = MapTimeScope.today.resolved(now: now, calendar: calendar)
        let interval = try XCTUnwrap(scope.dateInterval(calendar: calendar))
        XCTAssertEqual(interval.start, date(9))
        XCTAssertEqual(interval.end, date(10))
        XCTAssertFalse(scope.contains(date(9).addingTimeInterval(-1), calendar: calendar))
        XCTAssertTrue(scope.contains(date(9), calendar: calendar))
        XCTAssertTrue(scope.contains(date(10).addingTimeInterval(-1), calendar: calendar))
        XCTAssertFalse(scope.contains(date(10), calendar: calendar))
    }

    func testTodayResolvesAgainAfterMidnightWhileExplicitDayStaysFixed() {
        let yesterday = MapTimeScope.today.resolved(now: date(8, hour: 23), calendar: calendar)
        let today = MapTimeScope.today.resolved(now: date(9), calendar: calendar)
        XCTAssertNotEqual(yesterday, today)
        XCTAssertFalse(yesterday.contains(date(9), calendar: calendar))
        XCTAssertTrue(today.contains(date(9), calendar: calendar))
        XCTAssertEqual(yesterday.resolved(now: date(9), calendar: calendar), yesterday)
    }

    func testTodaySupportsShortAndLongDaylightSavingDays() throws {
        var ny = Calendar(identifier: .gregorian)
        ny.timeZone = TimeZone(identifier: "America/New_York")!
        for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
            let now = try XCTUnwrap(ny.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
            let interval = try XCTUnwrap(MapTimeScope.today.dateInterval(now: now, calendar: ny))
            XCTAssertEqual(interval.duration, Double(hours) * 3600)
            XCTAssertTrue(MapTimeScope.today.contains(interval.start, calendar: ny, now: now))
            XCTAssertFalse(MapTimeScope.today.contains(interval.end, calendar: ny, now: now))
        }
    }

    func testPhotosDotsLinesAndWorkoutsUseTheSameSelection() throws {
        let today = date(9, hour: 9), yesterday = date(8, hour: 9)
        var snapshots: [FootprintSnapshot] = []
        for (day, start) in [yesterday, today].enumerated() {
            for source in ["gps", "health"] {
                for index in 0..<3 {
                    let identity = "\(source)-\(day)"
                    snapshots.append(FootprintSnapshot(lat: 31, lon: 121 + Double(index) * 0.0001,
                        t: start.addingTimeInterval(Double(index) * 3), source: source,
                        trajectoryID: identity, sessionID: identity, segmentID: identity))
                }
            }
        }
        snapshots.sort { $0.t < $1.t }
        let photos = [yesterday, today].map { PhotoRecord(localIdentifier: $0.description,
            latitude: 31, longitude: 121, timestamp: $0) }
        let scope = MapTimeScope.today.resolved(now: today, calendar: calendar)
        let layers = try MapScreen.computeDerivedLayers(snapshots: snapshots, cutoff: nil, scope: scope,
            showLines: true, showWorkouts: true, presentationSystem: .wgs84,
            usesPersistentLODCache: false, matchedSegments: [:])
        XCTAssertEqual(layers.visible.count, 6)
        XCTAssertEqual(layers.dots.count, 3)
        XCTAssertEqual(layers.routes.count, 1)
        XCTAssertEqual(layers.workoutRoutes.count, 1)
        XCTAssertEqual(layers.routes.first?.renderGeometry.rawPoints.count, 3)
        XCTAssertEqual(layers.workoutRoutes.first?.renderGeometry.rawPoints.count, 3)
        XCTAssertEqual(photos.filter { scope.contains($0.timestamp, calendar: calendar) }.count, 1)
        XCTAssertTrue(layers.visible.allSatisfy { scope.contains($0.t, calendar: calendar) })
    }

    func testOverviewHasNoMonthCutoffAndIncludesNewUnsavedMonth() throws {
        let snapshots = [date(8), date(9)].enumerated().map { index, date in
            FootprintSnapshot(lat: 31, lon: 121, t: date, source: "gps", segmentID: "s-\(index)")
        }
        let layers = try MapScreen.computeDerivedLayers(snapshots: snapshots, cutoff: nil, scope: .all,
            showLines: true, showWorkouts: true, presentationSystem: .wgs84,
            usesPersistentLODCache: false, matchedSegments: [:])
        XCTAssertEqual(layers.visible.count, 2)
        XCTAssertEqual(layers.dots.count, 2)
        XCTAssertNil(MapTimeScope.all.dateInterval())
        XCTAssertTrue(MapTimeScope.all.contains(Date.distantPast))
        XCTAssertTrue(MapTimeScope.all.contains(Date.distantFuture))
    }

    func testFirstTodayMeasurementDisplaysWithoutHistoricalMonths() throws {
        let now = Date()
        let layers = try MapScreen.computeDerivedLayers(snapshots: [
            FootprintSnapshot(lat: 31, lon: 121, t: now, source: "gps")], cutoff: nil,
            scope: MapTimeScope.today.resolved(now: now), showLines: true, showWorkouts: true,
            presentationSystem: .wgs84, usesPersistentLODCache: false, matchedSegments: [:])
        XCTAssertEqual(layers.dots.count, 1)
        XCTAssertNotNil(layers.region)
    }
}
