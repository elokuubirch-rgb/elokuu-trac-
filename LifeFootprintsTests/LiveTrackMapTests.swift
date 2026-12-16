import MapKit
import XCTest
@testable import LifeFootprints

@MainActor
final class LiveTrackMapTests: XCTestCase {
    private func snapshot(_ count: Int, revision: UInt64 = 1, separated: Bool = false) -> LiveTrackSnapshot {
        .init(revision: revision, points: (0..<count).map { index in
            let candidate = TrackCandidate(coordinate: .init(
                latitude: 22.68, longitude: 113.99 + Double(index) * 0.00004),
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 3),
                horizontalAccuracy: 5, altitude: 0, systemSpeed: 1.4, derivedSpeed: 1.4,
                acceleration: nil, course: 90, source: .standard,
                motionState: .moving, realtimeConfidence: 0.9)
            return LiveTrackPoint(measurement: candidate, segment: separated ? UInt64(index) : 0,
                                  isFinalized: false)
        })
    }

    private func parent(_ snapshot: LiveTrackSnapshot, reduceMotion: Bool = false) -> FootprintMapView {
        FootprintMapView(dots: [], routes: [], workoutRoutes: [], markers: [], highlightedPhoto: nil,
            stableLocation: nil, liveTrack: snapshot, reduceMotion: reduceMotion, showPhotos: false,
            showDots: true, showLines: true, showWorkouts: false, themeColor: .systemOrange,
            contentToken: 1, markerToken: 1, mapType: "standard", globeMode: false, customSource: nil,
            camera: .none, onCameraMoved: { _ in }, onRegionChanged: { _ in }, onTap: { _ in },
            onMarkerTap: { _ in }, onHighlightedPhotoTap: { _ in }, onDoubleTap: {})
    }

    func testSwitchingTileLayersCreatesRenderersForEachOverlay() {
        let coordinator = MapCoordinator(parent(snapshot(0)))
        let map = MKMapView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let custom = CustomMapSource(name: "Offline test", urlTemplate: "https://example.invalid/{z}/{x}/{y}",
                                     attribution: "Test")
        let overlays: [SharedTileOverlay] = [
            MapTilerTileOverlay(mapID: "outdoor-v4", apiKey: "test"),
            ConfiguredTileOverlay(source: custom),
            MapTilerTileOverlay(mapID: "topo-v2", apiKey: "test")
        ]
        for overlay in overlays {
            let renderer = coordinator.mapView(map, rendererFor: overlay)
            XCTAssertTrue(renderer is SharedTileRenderer)
            XCTAssertTrue(renderer.overlay === overlay)
        }
    }

    func testNativeOverlayAndRendererIdentitySurviveNewPointsAndSameCountCorrections() throws {
        let first = snapshot(1)
        let coordinator = MapCoordinator(parent(first))
        let map = MKMapView(frame: .init(x: 0, y: 0, width: 400, height: 800))
        map.delegate = coordinator
        coordinator.updateLiveTrack(on: map)
        let presentation = try XCTUnwrap(coordinator.liveTrackPresentation)
        let identity = ObjectIdentifier(presentation.overlay)
        let originalUpdates = presentation.updateDurations.count
        var points = first.points
        points.append(snapshot(2).points[1])
        coordinator.parent.liveTrack = .init(revision: 2, points: points)
        coordinator.updateLiveTrack(on: map)
        XCTAssertTrue(presentation.animator.isRunning)
        points[1] = snapshot(3).points[2]
        coordinator.parent.liveTrack = .init(revision: 3, points: points)
        coordinator.updateLiveTrack(on: map)
        XCTAssertEqual(map.overlays.count, 1)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(map.overlays.first)), identity)
        XCTAssertEqual(coordinator.diagnosticMutationCount, 1)
        XCTAssertTrue(coordinator.mapView(map, rendererFor: presentation.overlay) === presentation.renderer)
        XCTAssertEqual(presentation.updateDurations.count, originalUpdates + 2)
        coordinator.updateLiveTrack(on: map)
        XCTAssertEqual(presentation.updateDurations.count, originalUpdates + 2,
                       "Unchanged SwiftUI inputs must not rebuild geometry")
        coordinator.stopAnimations()
    }

    func testReduceMotionAndInactiveSceneStopFrameWork() throws {
        let first = snapshot(1)
        let map = MKMapView(frame: .init(x: 0, y: 0, width: 400, height: 800))
        let coordinator = MapCoordinator(parent(first))
        coordinator.updateLiveTrack(on: map)
        let presentation = try XCTUnwrap(coordinator.liveTrackPresentation)
        coordinator.parent.liveTrack = .init(revision: 2, points: first.points + [snapshot(2).points[1]])
        coordinator.updateLiveTrack(on: map)
        XCTAssertTrue(presentation.animator.isRunning)
        coordinator.parent.reduceMotion = true
        coordinator.updateLiveTrack(on: map)
        XCTAssertFalse(presentation.animator.isRunning)
        coordinator.parent.reduceMotion = false
        coordinator.renderActivity.setActive(false)
        coordinator.parent.liveTrack = .init(revision: 3,
            points: coordinator.parent.liveTrack.points + [snapshot(3).points[2]])
        coordinator.updateLiveTrack(on: map)
        XCTAssertFalse(presentation.animator.isRunning)
    }

    func testFirstPointAfterFullHistoryHandoffStillAnimatesFromCommittedAnchor() throws {
        let map = MKMapView(frame: .init(x: 0, y: 0, width: 400, height: 800))
        var points = snapshot(2).points
        for index in points.indices { points[index].isFinalized = true }
        let coordinator = MapCoordinator(parent(.init(revision: 1, points: points)))
        coordinator.updateLiveTrack(on: map)
        coordinator.committedLiveHistoryCoordinates = Dictionary(uniqueKeysWithValues: points.map {
            ($0.key, CoordinateValue(latitude: $0.measurement.coordinate.latitude,
                                     longitude: $0.measurement.coordinate.longitude))
        })
        coordinator.updateLiveTrack(on: map)
        points.append(snapshot(3).points[2])
        coordinator.parent.liveTrack = .init(revision: 2, points: points)
        coordinator.updateLiveTrack(on: map)
        let presentation = try XCTUnwrap(coordinator.liveTrackPresentation)
        XCTAssertTrue(presentation.animator.isRunning)
        XCTAssertEqual(map.overlays.filter { $0 is LiveTrackOverlay }.count, 1)
        coordinator.stopAnimations()
    }

    func testRendererShowsFirstDotImmediatelyAndHidesDotsWhenZoomedOut() throws {
        let data = snapshot(1)
        let renderer = LiveTrackRenderer(overlay: LiveTrackOverlay(), activity: MapRenderActivity())
        _ = renderer.prepare(data, color: .systemOrange, showDots: true,
            showLines: false, animatedEdgeID: nil, convert: { $0 })
        XCTAssertGreaterThan(try renderedBytes(renderer, center: data.points[0].measurement.coordinate,
                                              metersPerPoint: 0.3), 0)
        XCTAssertEqual(try renderedBytes(renderer, center: data.points[0].measurement.coordinate,
                                         metersPerPoint: 1), 0)
        _ = renderer.prepare(data, color: .systemOrange, showDots: false,
            showLines: false, animatedEdgeID: nil, convert: { $0 })
        XCTAssertEqual(try renderedBytes(renderer, center: data.points[0].measurement.coordinate,
                                         metersPerPoint: 0.3), 0)
    }

    func testActualDrawingDoesNotConnectRecordingGaps() throws {
        let continuous = snapshot(2)
        let renderer = LiveTrackRenderer(overlay: LiveTrackOverlay(), activity: MapRenderActivity())
        _ = renderer.prepare(continuous, color: .systemOrange, showDots: false,
            showLines: true, animatedEdgeID: nil, convert: { $0 })
        let center = continuous.points[0].measurement.coordinate
        XCTAssertGreaterThan(try renderedBytes(renderer, center: center, metersPerPoint: 0.3), 0)
        _ = renderer.prepare(snapshot(2, separated: true), color: .systemOrange, showDots: false,
            showLines: true, animatedEdgeID: nil, convert: { $0 })
        XCTAssertEqual(try renderedBytes(renderer, center: center, metersPerPoint: 0.3), 0)
    }

    func testCurveAnimationEndsAtMeasuredAnchorAndNeverExtrapolates() {
        let curve = LiveTrackCurve(start: .init(x: 0, y: 0), control1: .init(x: 10, y: 0),
            control2: .init(x: 20, y: 5), end: .init(x: 30, y: 5), pending: true)
        XCTAssertEqual(curve.path(at: 0).currentPoint, curve.start)
        XCTAssertEqual(curve.path(at: 1).currentPoint, curve.end)
        XCTAssertGreaterThan(curve.path(at: 0.5).currentPoint.x, 0)
        XCTAssertLessThan(curve.path(at: 0.5).currentPoint.x, 30)
    }

    func testCameraCommandsDoNotDiscardThreeMeterMovements() {
        let first = CLLocationCoordinate2D(latitude: 31, longitude: 121)
        let next = CLLocationCoordinate2D(latitude: 31 + 3 / 111_000, longitude: 121)
        XCTAssertNotEqual(MapCameraCommand.center(first, animated: true), .center(next, animated: true))
        XCTAssertNotEqual(MapCameraCommand.follow(first, animated: true), .follow(next, animated: true))
    }

    func testBoundedTailUpdateStaysBelowOne60HzFrameBudget() {
        let map = MKMapView(frame: .init(x: 0, y: 0, width: 400, height: 800))
        let activity = MapRenderActivity()
        let presentation = LiveTrackMapPresentation(mapView: map, activity: activity)
        let points = snapshot(512).points
        for revision in 1...200 {
            presentation.update(.init(revision: UInt64(revision), points: points), system: .gcj02,
                color: .systemOrange, showDots: true, showLines: true, reduceMotion: true,
                convert: { coordinate in
                    let value = MapCoordinatePresentation.display(.init(latitude: coordinate.latitude,
                        longitude: coordinate.longitude), targetSystem: .gcj02)
                    return .init(latitude: value.latitude, longitude: value.longitude)
                })
        }
        let sorted = presentation.updateDurations.dropFirst(5).sorted()
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        print("LIVE_TAIL_UPDATE_P95_MS=\(p95) SAMPLES=\(sorted.count) POINTS=512")
        XCTAssertLessThan(p95, 16.67)
    }

    private func renderedBytes(_ renderer: LiveTrackRenderer, center: CLLocationCoordinate2D,
                               metersPerPoint: Double) throws -> Int {
        let zoom = MKMetersPerMapPointAtLatitude(center.latitude) / metersPerPoint
        let size = 96
        let location = MKMapPoint(center)
        let rect = MKMapRect(x: location.x - 48 / zoom, y: location.y - 48 / zoom,
                            width: 96 / zoom, height: 96 / zoom)
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
            bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let origin = renderer.point(for: MKMapPoint(x: rect.minX, y: rect.minY))
        context.scaleBy(x: zoom, y: zoom)
        context.translateBy(x: -origin.x, y: -origin.y)
        renderer.draw(rect, zoomScale: zoom, in: context)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return UnsafeBufferPointer(start: bytes, count: size * size * 4).filter { $0 != 0 }.count
    }
}
