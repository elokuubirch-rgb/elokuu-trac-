import MapKit
import SwiftUI

#if DEBUG && targetEnvironment(simulator)
@MainActor
enum LiveTrackFixtureMetrics {
    static weak var presentation: LiveTrackMapPresentation?
    static var overlayCreations = 0

    static func report() -> String {
        guard let presentation else { return "{}" }
        func p95(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return 0 }
            return sorted[Int(Double(sorted.count - 1) * 0.95)]
        }
        let frames = presentation.animator.frameIntervals
        let updates = presentation.updateDurations
        let draws = presentation.renderer.drawDurations
        let data: [String: Double] = [
            "frameSamples": Double(frames.count), "frameP95MS": p95(frames),
            "frameMaxMS": frames.max() ?? 0,
            "updateSamples": Double(updates.count), "updateP95MS": p95(updates),
            "drawSamples": Double(draws.count), "drawP95MS": p95(draws),
            "overlayCount": Double(presentation.liveOverlayCount),
            "overlayCreations": Double(overlayCreations),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: data, options: .sortedKeys),
              let text = String(data: json, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// Drives the production GPS pipeline and map with deterministic measurements.
/// Isolated memory only; no fixture points enter the user's recording stores.
struct LiveTrackFixtureView: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var pipeline = CoreLocationPipeline()
    @State private var snapshot = LiveTrackSnapshot.empty
    @State private var received = 0
    @State private var timeOffset: Double = 0
    @State private var finalized: [LiveTrackPoint] = []
    @State private var committed: [LiveTrackPoint] = []
    @State private var historyVersion = 0
    @State private var camera = MapCameraCommand.region(MKCoordinateRegion(
        center: .init(latitude: 22.6824, longitude: 113.9949),
        latitudinalMeters: 120, longitudinalMeters: 120), animated: false)
    @State private var following = false
    @State private var close = true
    @State private var reducedMotion = false
    @State private var replayTask: Task<Void, Never>?
    @State private var replaying = false

    private var color: Color { AppTheme.crimson.color }
    private var routes: [RouteLine] {
        let groups = Dictionary(grouping: committed, by: \.segment)
        return groups.keys.sorted().compactMap { segment in
            guard let points = groups[segment], points.count > 1 else { return nil }
            let displayed = points.map { MapCoordinatePresentation.display(.init(
                latitude: $0.measurement.coordinate.latitude,
                longitude: $0.measurement.coordinate.longitude), targetSystem: .gcj02) }
            return RouteLine(coords: displayed.map { .init(latitude: $0.latitude, longitude: $0.longitude) },
                freq: 1, isWorkout: false, stableID: "live-fixture-\(segment)", usesPersistentLODCache: false)
        }
    }
    private var historyCoordinates: [LiveTrackMeasurementKey: CoordinateValue] {
        Dictionary(uniqueKeysWithValues: committed.map { ($0.key, .init(
            latitude: $0.measurement.coordinate.latitude, longitude: $0.measurement.coordinate.longitude)) })
    }

    var body: some View {
        FootprintMapView(dots: committed.enumerated().map { index, point in
            let displayed = MapCoordinatePresentation.display(.init(
                latitude: point.measurement.coordinate.latitude,
                longitude: point.measurement.coordinate.longitude), targetSystem: .gcj02)
            return FootprintDot(id: index, lat: displayed.latitude, lon: displayed.longitude, freq: 1)
        }, routes: routes, workoutRoutes: [], markers: [], highlightedPhoto: nil,
            stableLocation: snapshot.points.last?.measurement.coordinate,
            liveTrack: snapshot, liveHistoryCoordinates: historyCoordinates,
            reduceMotion: reducedMotion || systemReduceMotion, showPhotos: false,
            showDots: true, showLines: true, showWorkouts: false, themeColor: UIColor(color),
            contentToken: historyVersion, markerToken: 0, mapType: "quiet", globeMode: false,
            customSource: nil, camera: camera,
            onCameraMoved: { _ in following = false; camera = .none }, onRegionChanged: { _ in },
            onTap: { _ in }, onMarkerTap: { _ in }, onHighlightedPhotoTap: { _ in }, onDoubleTap: {})
        .ignoresSafeArea()
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 6) {
                Text("实时记录").font(.headline)
                RecordingStatusLabel(state: snapshot.points.isEmpty ? .waiting : .recording, color: color)
                Text("measured=\(snapshot.points.count) raw=\(received) segments=\(Set(snapshot.points.map(\.segment)).count) committed=\(committed.count)")
                    .font(.caption2.monospaced())
                    .accessibilityIdentifier("live-track-counts")
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(LiveTrackFixtureMetrics.report())
                        .font(.system(size: 9, design: .monospaced))
                        .accessibilityIdentifier("live-track-metrics")
                        .frame(maxWidth: 340, alignment: .leading)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16).padding(.top, 12)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                HStack {
                    control("新增点", id: "live-track-step") { step() }
                    control(replaying ? "停止" : "回放", id: "live-track-replay") { replay() }
                    control("提交历史", id: "live-track-commit") { commit() }
                }
                HStack {
                    control(close ? "缩小" : "放大", id: "live-track-zoom") { zoom() }
                    control(following ? "跟随中" : "跟随", id: "live-track-follow") { following = true; center() }
                    control("断点", id: "live-track-gap") { timeOffset += 3_601; step() }
                    control(reducedMotion ? "减少动态" : "动画", id: "live-track-motion") { reducedMotion.toggle() }
                }
            }
            .font(.caption.weight(.semibold))
            .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 12).padding(.bottom, 20)
        }
        .onDisappear { replayTask?.cancel() }
        .preferredColorScheme(.dark)
    }

    private func control(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.bordered).frame(minHeight: 44).accessibilityIdentifier(id)
    }

    private func step() {
        let index = received
        // A measured corner, a straight return leg and later a deliberate revisit.
        let north = index < 22 ? Double(index) * 3 : 63
        let east = index < 22 ? 0 : Double(min(index - 21, 22)) * 3
        let returnNorth = index < 44 ? north : max(0, 63 - Double(index - 43) * 3)
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * 1.5 + timeOffset)
        let raw = RawLocationSample(latitude: 22.682 + returnNorth / 111_000,
            longitude: 113.9945 + east / (111_000 * cos(22.682 * .pi / 180)),
            timestamp: timestamp, speed: 2, horizontalAccuracy: 5, source: .standard)
        let result = pipeline.process(raw, now: timestamp, wantsDisplay: true, wantsTrack: true)
        snapshot = pipeline.liveTrackSnapshot
        for point in result.finalizedTrackPoints {
            if let live = snapshot.points.first(where: { $0.id == point.candidateID }),
               !finalized.contains(where: { $0.id == live.id }) { finalized.append(live) }
        }
        received += 1
        if following { center() }
    }

    private func replay() {
        if replaying { replayTask?.cancel(); replaying = false; return }
        replaying = true
        replayTask = Task { @MainActor in
            for _ in 0..<48 {
                guard !Task.isCancelled else { return }
                step()
                try? await Task.sleep(for: .milliseconds(250))
            }
            replaying = false
        }
    }

    private func commit() {
        let points = pipeline.flushTrack()
        snapshot = pipeline.liveTrackSnapshot
        for point in points {
            if let live = snapshot.points.first(where: { $0.id == point.candidateID }),
               !finalized.contains(where: { $0.id == live.id }) { finalized.append(live) }
        }
        committed = finalized
        historyVersion += 1
    }

    private func center() {
        guard let coordinate = snapshot.points.last?.measurement.coordinate else { return }
        camera = .center(coordinate, animated: !reducedMotion && !systemReduceMotion)
    }

    private func zoom() {
        close.toggle()
        camera = .region(MKCoordinateRegion(center: .init(latitude: 22.6824, longitude: 113.9949),
            latitudinalMeters: close ? 120 : 1_200,
            longitudinalMeters: close ? 120 : 1_200), animated: !reducedMotion && !systemReduceMotion)
    }
}
#endif
