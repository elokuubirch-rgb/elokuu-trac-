import XCTest
import SwiftUI
import MapKit
import SwiftData
@testable import LifeFootprints

/// Controlled replay of both native map frames. These tests verify routing into
/// the real representable; physical basemap alignment requires device evidence.
@MainActor final class MapCoordinateAlignmentTests: XCTestCase {
    private let coordinate = CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737)

    private func content(mapType: String, camera: MapCameraCommand,
                         nativeSystem: CoordinateReferenceSystem = .wgs84) -> FootprintMapView {
        FootprintMapView(dots: [], routes: [], workoutRoutes: [], markers: [],
            highlightedPhoto: nil, stableLocation: coordinate, track: [],
            showPhotos: false, showDots: false, showLines: false, showWorkouts: false,
            themeColor: .red, contentToken: 1, markerToken: 1, mapType: mapType,
            globeMode: false, customSource: nil, camera: camera,
            onCameraMoved: { _ in }, onRegionChanged: { _ in }, onTap: { _ in },
            onMarkerTap: { _ in }, onHighlightedPhotoTap: { _ in }, onDoubleTap: {},
            nativeSystem: nativeSystem)
    }

    private func nativeMap(in view: UIView) -> MKMapView? {
        if let map = view as? MKMapView { return map }
        return view.subviews.lazy.compactMap { self.nativeMap(in: $0) }.first
    }

    func testRecreatedMapScreenKeepsPreviouslyCalibratedRouteWithoutANewFix() async throws {
        let defaults = UserDefaults.standard
        let keys = ["nativeMapConfirmedCoordinateSystem", "nativeMapCoordinateCalibrationAt", "nativeMapPresentationEvidenceV1", "mapType"]
        let original = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, original) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            SnapshotCache.reset()
        }
        for key in keys { defaults.removeObject(forKey: key) }
        let navigation = AppNavigationCoordinator()
        // The previous coordinator can commit evidence just before its queued
        // publication disappears with the map. Existing navigation must recover it.
        defaults.set("gcj02", forKey: "nativeMapConfirmedCoordinateSystem")
        defaults.set(Date().timeIntervalSince1970, forKey: "nativeMapCoordinateCalibrationAt")
        defaults.set("standard", forKey: "mapType")
        let container = try ModelContainer(for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
            WorkoutRouteRecord.self, WorkoutRoutePoint.self, RecordingCommitReceipt.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let now = Date()
        for index in 0..<4 {
            container.mainContext.insert(FootprintPoint(draft: FootprintDraft(
                latitude: coordinate.latitude + Double(index) * 0.0001,
                longitude: coordinate.longitude, timestamp: now.addingTimeInterval(Double(index) * 3),
                source: "gps", sessionID: "reopened-map", segmentID: "reopened-map:0", horizontalAccuracy: 5)))
        }
        try container.mainContext.save()
        // Root identity is replaced just as MainTabView releases the map in the
        // background. No standard/native callback is injected during either load.
        for index in 0..<3 {
            SnapshotCache.reset()
            let root = MapScreen(chromeHidden: .constant(false), navigation: index == 2 ? AppNavigationCoordinator() : navigation)
                .modelContainer(container).environment(\.scenePhase, .active)
            let controller = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
            window.rootViewController = controller; window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            var group: MKOverlay?
            while ContinuousClock.now < deadline {
                group = nativeMap(in: controller.view)?.overlays.first {
                    String(describing: type(of: $0)).contains("GroupedRouteOverlay")
                }
                if group != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            _ = try XCTUnwrap(group)
            let map = try XCTUnwrap(nativeMap(in: controller.view))
            let coordinator = try XCTUnwrap(map.delegate as? MapCoordinator)
            // The page may first publish an existing launch preview, then exact
            // data. Both must use the confirmed frame; their point sets differ.
            XCTAssertFalse(coordinator.parent.routes.isEmpty)
            XCTAssertEqual(coordinator.parent.nativeSystem, .gcj02,
                "Recreating MapScreen must not return calibrated historical routes to WGS-84")
            window.isHidden = true; window.rootViewController = nil
        }
    }

    private func verify(mapType: String, command: MapCameraCommand,
                        nativeSystem: CoordinateReferenceSystem = .wgs84,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        let controller = UIHostingController(rootView: content(mapType: mapType, camera: command, nativeSystem: nativeSystem))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while nativeMap(in: controller.view) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let map = try XCTUnwrap(nativeMap(in: controller.view), file: file, line: line)
        let pin = try XCTUnwrap(map.annotations.first { !($0 is MKUserLocation) }, file: file, line: line)
        let expected = MapCoordinatePresentation.display(.init(latitude: coordinate.latitude,
            longitude: coordinate.longitude), targetSystem: nativeSystem)
        let centerError = CLLocation(latitude: expected.latitude, longitude: expected.longitude)
            .distance(from: CLLocation(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude))
        let markerError = CLLocation(latitude: expected.latitude, longitude: expected.longitude)
            .distance(from: CLLocation(latitude: pin.coordinate.latitude, longitude: pin.coordinate.longitude))
        XCTAssertLessThan(centerError, 2, "Builtin \(mapType): recenter must use the supplied location without an extra offset", file: file, line: line)
        XCTAssertLessThan(markerError, 2, "Builtin \(mapType): custom current-position marker must share native MapKit's coordinate", file: file, line: line)
    }

    func testConfirmedGCJNativeMapUsesOneConversionForCameraAndMarker() async throws {
        for type in ["standard", "quiet", "satellite"] {
            try await verify(mapType: type, command: .follow(coordinate, animated: false), nativeSystem: .gcj02)
        }
        try await verify(mapType: "standard", command: .center(coordinate, animated: false), nativeSystem: .gcj02)
        try await verify(mapType: "standard", command: .region(.init(center: coordinate,
            span: .init(latitudeDelta: 0.01, longitudeDelta: 0.01)), animated: false), nativeSystem: .gcj02)
    }

    func testConfirmedGCJRouteAndPhotoShareOnePresentationFrame() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshots = (0..<4).map { index in
            FootprintSnapshot(lat: coordinate.latitude + Double(index) * 0.0001,
                lon: coordinate.longitude, t: base.addingTimeInterval(Double(index) * 5),
                source: "gps", sessionID: "alignment", segmentID: "alignment:0")
        }
        let result = MapScreen.makeRoutes(from: snapshots, workout: false,
            presentationSystem: .gcj02, usesPersistentLODCache: false,
            matchedSegments: [:], includes: { _ in true })
        let route = try XCTUnwrap(result.routes.first)
        let cluster = PhotoCluster(id: "alignment-photo", level: .single, name: "Photo",
            count: 1, visits: 1, lat: coordinate.latitude, lon: coordinate.longitude,
            isCountryLevel: false, thumbPath: nil, sampleIds: nil)
        let annotation = PhotoClusterAnnotation(cluster: cluster, displaySystem: .gcj02)
        XCTAssertEqual(annotation.coordinate.latitude, route.renderGeometry.rawPoints[0].coordinate.latitude, accuracy: 0.0000001)
        XCTAssertEqual(annotation.coordinate.longitude, route.renderGeometry.rawPoints[0].coordinate.longitude, accuracy: 0.0000001)
        for (actual, raw) in zip(route.renderGeometry.rawPoints.map(\.coordinate), snapshots) {
            let expected = CoordinateTransform.wgs84ToGcj02(latitude: raw.lat, longitude: raw.lon)
            XCTAssertEqual(actual.latitude, expected.latitude, accuracy: 0.0000001)
            XCTAssertEqual(actual.longitude, expected.longitude, accuracy: 0.0000001)
        }
        XCTAssertEqual(snapshots[0].lat, coordinate.latitude, "Rendering must not rewrite canonical storage")
    }

    func testBuiltinMapRecenterAndCurrentPositionKeepTheNativeCoordinate() async throws {
        for type in ["standard", "quiet", "satellite"] {
            try await verify(mapType: type, command: .follow(coordinate, animated: false))
        }
    }

    func testCachedNativeFixRebuildsVisibleRouteAndMarkerInTheSameFrame() async throws {
        let now = Date()
        let snapshots = (0..<4).map { index in
            FootprintSnapshot(lat: coordinate.latitude + Double(index) * 0.0001,
                lon: coordinate.longitude, t: now.addingTimeInterval(Double(index) * 5),
                source: "gps", sessionID: "frame-transition", segmentID: "frame-transition:0")
        }
        var frame = CoordinateReferenceSystem.wgs84
        func makeContent() -> FootprintMapView {
            var result = content(mapType: "standard", camera: .center(coordinate, animated: false), nativeSystem: frame)
            result.routes = MapScreen.makeRoutes(from: snapshots, workout: false,
                presentationSystem: frame, usesPersistentLODCache: true,
                matchedSegments: [:], includes: { _ in true }).routes
            result.showLines = true
            result.contentToken = frame == .gcj02 ? 2 : 1
            result.calibrationEnabled = true
            result.calibrationLocations = [.init(latitude: coordinate.latitude,
                longitude: coordinate.longitude, timestamp: now.addingTimeInterval(-25), horizontalAccuracy: 5)]
            return result
        }
        let controller = UIHostingController(rootView: makeContent())
        var initial = makeContent()
        initial.onNativeSystemChanged = { [weak controller] system in
            frame = system
            controller?.rootView = makeContent()
        }
        controller.rootView = initial
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let map = try XCTUnwrap(nativeMap(in: controller.view))
        let coordinator = try XCTUnwrap(map.delegate as? MapCoordinator)
        let native = CoordinateTransform.wgs84ToGcj02(latitude: coordinate.latitude, longitude: coordinate.longitude)
        coordinator.calibrateNativeSystem(on: map, nativeLocation: CLLocation(
            coordinate: .init(latitude: native.latitude, longitude: native.longitude),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            timestamp: now.addingTimeInterval(-24)), now: now)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            let groups = map.overlays.filter { String(describing: type(of: $0)).contains("GroupedRouteOverlay") }
            if frame == .gcj02, let group = groups.first,
               CLLocation(latitude: group.coordinate.latitude, longitude: group.coordinate.longitude)
                .distance(from: CLLocation(latitude: native.latitude, longitude: native.longitude)) < 50 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(frame, .gcj02, "A cached stationary provider pair must actually publish a frame change")
        let group = try XCTUnwrap(map.overlays.first {
            String(describing: type(of: $0)).contains("GroupedRouteOverlay")
        })
        let endpoint = MKMapPoint(x: group.boundingMapRect.minX, y: group.boundingMapRect.maxY).coordinate
        let pin = try XCTUnwrap(map.annotations.first { !($0 is MKUserLocation) })
        let nativeFix = CLLocation(latitude: native.latitude, longitude: native.longitude)
        XCTAssertLessThan(nativeFix.distance(from: CLLocation(latitude: endpoint.latitude, longitude: endpoint.longitude)), 2)
        XCTAssertLessThan(nativeFix.distance(from: CLLocation(latitude: pin.coordinate.latitude, longitude: pin.coordinate.longitude)), 2)
        XCTAssertEqual(snapshots[0].lat, coordinate.latitude)
    }

    func testBuiltinMapCenterAndRegionCommandsKeepTheNativeCoordinate() async throws {
        try await verify(mapType: "standard", command: .center(coordinate, animated: false))
        try await verify(mapType: "standard", command: .region(.init(center: coordinate,
            span: .init(latitudeDelta: 0.01, longitudeDelta: 0.01)), animated: false))
    }

    func testBuiltinRouteGeometryKeepsRecordedCoordinatesWithoutExtraOffset() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshots = (0..<4).map { index in
            FootprintSnapshot(lat: coordinate.latitude + Double(index) * 0.0001,
                lon: coordinate.longitude, t: base.addingTimeInterval(Double(index) * 5),
                source: "gps", sessionID: "alignment", segmentID: "alignment:0")
        }
        for mapType in ["standard", "quiet", "satellite"] {
            let result = MapScreen.makeRoutes(from: snapshots, workout: false,
                presentationSystem: MapCoordinatePresentation.targetSystem(mapType: mapType, customSourceSystem: nil),
                usesPersistentLODCache: false, matchedSegments: [:], includes: { _ in true })
            let route = try XCTUnwrap(result.routes.first)
            XCTAssertEqual(route.renderGeometry.rawPoints.count, snapshots.count)
            for (actual, expected) in zip(route.renderGeometry.rawPoints.map(\.coordinate), snapshots) {
                let error = CLLocation(latitude: expected.lat, longitude: expected.lon)
                    .distance(from: CLLocation(latitude: actual.latitude, longitude: actual.longitude))
                XCTAssertLessThan(error, 2, "Builtin routes must match native current-position coordinates")
            }
        }
    }
}

final class NativeMapCoordinateCalibrationTests: XCTestCase {
    private let raw = CoordinateValue(latitude: 22.68, longitude: 114.0)
    private let base = Date(timeIntervalSince1970: 1_795_000_000)

    private func pair(_ system: CoordinateReferenceSystem, seconds: Double = 0,
                      accuracy: Double = 15, nativeDelay: Double = 0)
        -> (MapLocationObservation, MapLocationObservation) {
        let native = MapCoordinatePresentation.display(raw, targetSystem: system)
        return (.init(latitude: raw.latitude, longitude: raw.longitude,
                      timestamp: base.addingTimeInterval(seconds), horizontalAccuracy: accuracy),
                .init(latitude: native.latitude, longitude: native.longitude,
                      timestamp: base.addingTimeInterval(seconds + nativeDelay), horizontalAccuracy: accuracy))
    }

    func testTwoIndependentPairsConfirmEachFrame() {
        for system in [CoordinateReferenceSystem.wgs84, .gcj02] {
            var calibration = NativeMapCoordinateCalibration()
            let first = pair(system)
            XCTAssertNil(calibration.observe(canonical: first.0, native: first.1, now: base))
            let second = pair(system, seconds: 1)
            XCTAssertEqual(calibration.observe(canonical: second.0, native: second.1,
                now: base.addingTimeInterval(1)), system)
            XCTAssertEqual(calibration.confirmedSystem, system)
        }
    }

    func testAlmostExactAccuratePairCanConfirmWithoutWaitingForMovement() {
        for system in [CoordinateReferenceSystem.wgs84, .gcj02] {
            var calibration = NativeMapCoordinateCalibration()
            let value = pair(system, accuracy: 5)
            XCTAssertEqual(calibration.observe(canonical: value.0, native: value.1, now: base), system)
        }
    }

    func testStationaryCachedPairCanCalibrateRoutesWithoutANewMovementFix() {
        var calibration = NativeMapCoordinateCalibration()
        let value = pair(.gcj02, accuracy: 5, nativeDelay: 1)
        // Both providers may initially replay the same stationary fix. Its
        // age is not a difference in coordinate frame; the residual is exact.
        XCTAssertEqual(calibration.observe(canonical: value.0, native: value.1,
            now: base.addingTimeInterval(25)), .gcj02)
    }

    func testDuplicateFixCannotCountAsIndependentEvidence() {
        var calibration = NativeMapCoordinateCalibration()
        let value = pair(.gcj02)
        for _ in 0..<5 {
            XCTAssertNil(calibration.observe(canonical: value.0, native: value.1, now: base))
        }
        XCTAssertNil(calibration.confirmedSystem)
    }

    func testStaleInaccurateAndMismatchedTimesCannotCalibrate() {
        for (accuracy, delay, age) in [(80.0, 0.0, 0.0), (5.0, 4.0, 4.0), (5.0, 0.0, 180.0)] {
            var calibration = NativeMapCoordinateCalibration()
            for index in 0..<3 {
                let value = pair(.gcj02, seconds: Double(index), accuracy: accuracy, nativeDelay: delay)
                XCTAssertNil(calibration.observe(canonical: value.0, native: value.1,
                    now: base.addingTimeInterval(Double(index) + age)))
            }
            XCTAssertNil(calibration.confirmedSystem)
        }
    }

    func testUnrelatedGPSErrorDoesNotImplyGCJ() {
        var calibration = NativeMapCoordinateCalibration()
        for index in 0..<3 {
            let t = base.addingTimeInterval(Double(index))
            let value = pair(.wgs84, seconds: Double(index))
            let jump = MapLocationObservation(latitude: raw.latitude + 0.01,
                longitude: raw.longitude - 0.01, timestamp: t, horizontalAccuracy: 5)
            XCTAssertNil(calibration.observe(canonical: value.0, native: jump, now: t))
        }
        XCTAssertNil(calibration.confirmedSystem)
    }

    func testProviderSwitchRequiresNewAgreementAndCanReturnToWGS() {
        var calibration = NativeMapCoordinateCalibration()
        for index in 0..<2 {
            let value = pair(.gcj02, seconds: Double(index))
            calibration.observe(canonical: value.0, native: value.1, now: base.addingTimeInterval(Double(index)))
        }
        let first = pair(.wgs84, seconds: 2)
        XCTAssertNil(calibration.observe(canonical: first.0, native: first.1, now: base.addingTimeInterval(2)))
        XCTAssertEqual(calibration.confirmedSystem, .gcj02)
        let second = pair(.wgs84, seconds: 3)
        XCTAssertEqual(calibration.observe(canonical: second.0, native: second.1,
            now: base.addingTimeInterval(3)), .wgs84)
    }

    func testCustomAndOutdoorTilesDoNotInheritNativeFrame() {
        XCTAssertEqual(MapCoordinatePresentation.targetSystem(mapType: "custom:wgs",
            customSourceSystem: .wgs84, nativeSystem: .gcj02), .wgs84)
        XCTAssertEqual(MapCoordinatePresentation.targetSystem(mapType: "custom:gcj",
            customSourceSystem: .gcj02, nativeSystem: .wgs84), .gcj02)
        XCTAssertEqual(MapCoordinatePresentation.targetSystem(mapType: "topographic",
            customSourceSystem: nil, nativeSystem: .gcj02), .wgs84)
    }
}
