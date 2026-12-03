import XCTest
import MapKit
@testable import LifeFootprints

final class NaturalTrackPresentationTests: XCTestCase {
    func testZoomedInShowsDotsAndZoomedOutHidesDotsWithHysteresis() {
        XCTAssertTrue(FootprintDotsRenderer.shouldShowDots(metersPerScreenPoint: 0.3, previouslyVisible: false))
        XCTAssertFalse(FootprintDotsRenderer.shouldShowDots(metersPerScreenPoint: 1, previouslyVisible: true))
        XCTAssertFalse(FootprintDotsRenderer.shouldShowDots(metersPerScreenPoint: 0.7, previouslyVisible: false))
        XCTAssertTrue(FootprintDotsRenderer.shouldShowDots(metersPerScreenPoint: 0.7, previouslyVisible: true))
        XCTAssertFalse(FootprintDotsRenderer.shouldShowDots(metersPerScreenPoint: .nan, previouslyVisible: true))
    }
    func testDisplayedTrackUsesCurvesThroughMeasuredAnchors() throws {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 22.68, longitude: 113.99),
            CLLocationCoordinate2D(latitude: 22.68, longitude: 113.991),
            CLLocationCoordinate2D(latitude: 22.681, longitude: 113.991)
        ]
        let geometry = ZoomAwareRouteGeometry(coordinates: coordinates)
        let renderer = ProfessionalPolylineRenderer(routeOverlay: ZoomAwareRouteOverlay(geometry: geometry),
            style: .make(alpha: 0.35, width: 1.6, tag: 0), themeColor: .systemOrange,
            renderActivity: MapRenderActivity())
        renderer.createPath()
        let path = try XCTUnwrap(renderer.path)
        var curveCount = 0
        path.applyWithBlock { element in
            if element.pointee.type == .addCurveToPoint { curveCount += 1 }
        }
        XCTAssertGreaterThan(curveCount, 0, "The actual renderer must not remain an angular polyline")
        XCTAssertEqual(geometry.rawPoints.map(\.x), coordinates.map { MKMapPoint($0).x })
        XCTAssertEqual(geometry.rawPoints.map(\.y), coordinates.map { MKMapPoint($0).y })
    }

    func testPersonalTrackIsTranslucentWithoutDarkCasing() {
        let style = ProfessionalLineStyle.make(alpha: 0.35, width: 1.6, tag: 0)
        XCTAssertEqual(style.casing.alpha, 0)
        XCTAssertEqual(style.glow.alpha, 0)
        XCTAssertLessThanOrEqual(style.core.alpha, 0.7)
        XCTAssertLessThanOrEqual(style.core.width, 2.4)
    }

    func testCurvePassesEveryAnchorAndControlsStayInBoundedCorridor() throws {
        let anchors = [MKMapPoint(x: 1000, y: 1000), MKMapPoint(x: 1200, y: 1000),
                       MKMapPoint(x: 1200, y: 1200), MKMapPoint(x: 1100, y: 1200)]
        let path = try XCTUnwrap(NaturalRoutePath.make(points: anchors, curved: true,
            convert: { CGPoint(x: $0.x, y: $0.y) }))
        var endpoints: [CGPoint] = []
        var controls: [[CGPoint]] = []
        path.applyWithBlock { element in
            let value = element.pointee
            if value.type == .addCurveToPoint {
                endpoints.append(value.points[2])
                controls.append([value.points[0], value.points[1]])
            }
        }
        XCTAssertEqual(endpoints, anchors.dropFirst().map { CGPoint(x: $0.x, y: $0.y) })
        for index in controls.indices {
            let a = anchors[index], b = anchors[index + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let limit = 2 * MKMapPointsPerMeterAtLatitude(a.coordinate.latitude)
            for control in controls[index] {
                let projection = ((control.x - a.x) * dx + (control.y - a.y) * dy) / (dx * dx + dy * dy)
                let lateral = abs((control.x - a.x) * dy - (control.y - a.y) * dx) / hypot(dx, dy)
                XCTAssertGreaterThanOrEqual(projection, -0.000001)
                XCTAssertLessThanOrEqual(projection, 1.000001)
                XCTAssertLessThanOrEqual(lateral, limit + 0.000001)
            }
        }
    }

    func testReversalRetainsReturnLegWithoutSyntheticLoop() throws {
        let anchors = [MKMapPoint(x: 1000, y: 1000), MKMapPoint(x: 1200, y: 1000),
                       MKMapPoint(x: 1000, y: 1000)]
        let path = try XCTUnwrap(NaturalRoutePath.make(points: anchors, curved: true,
            convert: { CGPoint(x: $0.x, y: $0.y) }))
        XCTAssertEqual(path.boundingBoxOfPath, CGRect(x: 1000, y: 1000, width: 200, height: 0))
    }

    func testStaleExplicitSegmentCannotConnectAcrossLongRecordingGap() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshots = [
            FootprintSnapshot(lat: 22.68, lon: 113.99, t: start, source: "gps",
                trajectoryID: "trip", sessionID: "session", segmentID: "auto:segment-v2:0"),
            FootprintSnapshot(lat: 22.68, lon: 113.991, t: start.addingTimeInterval(3600), source: "gps",
                trajectoryID: "trip", sessionID: "session", segmentID: "auto:segment-v2:0")
        ]
        let result = MapScreen.makeRoutes(from: snapshots, workout: false,
            presentationSystem: .wgs84, usesPersistentLODCache: false, matchedSegments: [:], includes: { _ in true })
        XCTAssertTrue(result.routes.isEmpty, "A stale segment ID is not evidence of continuous recording")
    }

    func testRouteGeometryPrecomputesBoundsAndClusterContentComparison() {
        let geometry = ZoomAwareRouteGeometry(coordinates: [
            CLLocationCoordinate2D(latitude: 22.68, longitude: 113.99),
            CLLocationCoordinate2D(latitude: 22.69, longitude: 114.00)
        ])
        XCTAssertFalse(geometry.boundingMapRect.isNull)
        XCTAssertTrue(geometry.boundingMapRect.contains(geometry.rawPoints[0]))
        XCTAssertTrue(ZoomAwareRouteGeometry(coordinates: []).boundingMapRect.isNull)
        let a = PhotoCluster(id: "1|a", level: .spot, name: "a", count: 2, visits: 1, lat: 1, lon: 2,
                             isCountryLevel: false, thumbPath: nil, sampleIds: nil)
        let b = PhotoCluster(id: "1|a", level: .spot, name: "a", count: 3, visits: 1, lat: 1, lon: 2,
                             isCountryLevel: false, thumbPath: nil, sampleIds: nil)
        XCTAssertTrue(a.hasSameContent(as: a))
        XCTAssertFalse(a.hasSameContent(as: b))
    }
}
