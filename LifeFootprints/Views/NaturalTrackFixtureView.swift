import SwiftUI
import MapKit

#if DEBUG && targetEnvironment(simulator)
/// Deterministic visual acceptance fixture. Never compiled into device builds.
struct NaturalTrackFixtureView: View {
    @State private var close = false
    private let anchors: [CLLocationCoordinate2D] = {
        let base = MKMapPoint(CLLocationCoordinate2D(latitude: 22.68, longitude: 113.99))
        let units = MKMapPointsPerMeterAtLatitude(22.68)
        var offsets: [(Double, Double)] = []
        for x in stride(from: -180.0, through: 80.0, by: 20) { offsets.append((x, 100)) }
        for angle in stride(from: 90.0, through: 0.0, by: -15) {
            let radians = angle * .pi / 180
            offsets.append((80 + 30 * cos(radians), 70 + 30 * sin(radians)))
        }
        for y in stride(from: 50.0, through: -170.0, by: -20) { offsets.append((110, y)) }
        offsets += [(100, -180), (85, -173), (100, -165), (120, -180), (105, -185)]
        for y in stride(from: -160.0, through: 80.0, by: 20) { offsets.append((120, y)) }
        offsets += [(110, 100), (90, 110)]
        for x in stride(from: 70.0, through: -190.0, by: -20) { offsets.append((x, 110)) }
        return offsets.map { MKMapPoint(x: base.x + $0.0 * units, y: base.y + $0.1 * units).coordinate }
    }()

    var body: some View {
        let displayed = anchors.map {
            MapCoordinatePresentation.display(CoordinateValue(latitude: $0.latitude, longitude: $0.longitude), targetSystem: .gcj02)
        }.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let center = close ? anchors[25] : CLLocationCoordinate2D(latitude: 22.68, longitude: 113.99)
        FootprintMapView(dots: displayed.enumerated().map {
            FootprintDot(id: $0.offset, lat: $0.element.latitude, lon: $0.element.longitude, freq: 1)
        }, routes: [RouteLine(coords: displayed, freq: 1, isWorkout: false,
            stableID: "natural-fixture", usesPersistentLODCache: false)], workoutRoutes: [], markers: [],
            highlightedPhoto: nil, stableLocation: nil, showPhotos: false,
            showDots: true, showLines: true, showWorkouts: false, themeColor: .systemOrange,
            contentToken: 1, markerToken: 1, mapType: "standard", globeMode: false,
            customSource: nil, camera: .region(MKCoordinateRegion(
                center: center,
                latitudinalMeters: close ? 150 : 1200, longitudinalMeters: close ? 150 : 600), animated: false),
            onCameraMoved: { _ in }, onRegionChanged: { _ in }, onTap: { _ in },
            onMarkerTap: { _ in }, onHighlightedPhotoTap: { _ in }, onDoubleTap: {})
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            Button(close ? "Zoom out: lines only" : "Zoom in: points and lines") { close.toggle() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("natural-track-zoom")
                .padding(.top, 60)
        }
    }
}
#endif
