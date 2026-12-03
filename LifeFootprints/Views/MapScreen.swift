import SwiftUI
import MapKit
import SwiftData
import UIKit

struct RouteLine: Identifiable {
    let id: String
    let freq: Int
    let isWorkout: Bool
    let renderGeometry: ZoomAwareRouteGeometry

    let contentFingerprint: UInt64

    init(coords: [CLLocationCoordinate2D], freq: Int, isWorkout: Bool,
         stableID: String? = nil, usesPersistentLODCache: Bool = true) {
        self.freq = freq
        self.isWorkout = isWorkout
        let resolvedID = stableID ?? Self.fallbackID(coords: coords, isWorkout: isWorkout)
        let fingerprint = Self.fingerprint(
            coords: coords, freq: freq, isWorkout: isWorkout)
        self.id = resolvedID
        self.contentFingerprint = fingerprint
        #if DEBUG
        self.renderGeometry = PerformanceDiagnostics.measure(
            "RenderGeometry.LOD.build", metadata: "points=\(coords.count)") {
                if usesPersistentLODCache {
                    return ZoomAwareRouteGeometry.cached(
                        coordinates: coords, stableID: resolvedID,
                        contentFingerprint: fingerprint)
                }
                return ZoomAwareRouteGeometry(coordinates: coords)
            }
        let lodPointCount = renderGeometry.levels.reduce(0) { $0 + $1.points.count }
        PerformanceDiagnostics.count("Dataset.lodPoints", by: lodPointCount)
        PerformanceDiagnostics.event(
            "RenderGeometry.LOD.summary",
            metadata: "raw=\(renderGeometry.rawPoints.count) lod=\(lodPointCount) levels=\(renderGeometry.levels.count)")
        #else
        self.renderGeometry = usesPersistentLODCache
            ? ZoomAwareRouteGeometry.cached(
                coordinates: coords, stableID: resolvedID,
                contentFingerprint: fingerprint)
            : ZoomAwareRouteGeometry(coordinates: coords)
        #endif
    }

    private static func fallbackID(coords: [CLLocationCoordinate2D],
                                   isWorkout: Bool) -> String {
        guard let first = coords.first else { return "\(isWorkout ? "workout" : "auto"):empty" }
        return "\(isWorkout ? "workout" : "auto"):\(first.latitude.bitPattern):\(first.longitude.bitPattern)"
    }

    private static func fingerprint(coords: [CLLocationCoordinate2D], freq: Int,
                                    isWorkout: Bool) -> UInt64 {
        var value: UInt64 = 14_695_981_039_346_656_037
        func mix(_ component: UInt64) {
            value ^= component
            value &*= 1_099_511_628_211
        }
        mix(UInt64(freq))
        mix(isWorkout ? 1 : 0)
        mix(UInt64(coords.count))
        for coordinate in coords {
            mix(coordinate.latitude.bitPattern)
            mix(coordinate.longitude.bitPattern)
        }
        return value
    }
}

struct FootprintDot: Identifiable {
    let id: Int
    let lat: Double
    let lon: Double
    let freq: Int
}

struct FootprintSourceCounts: Equatable, Sendable {
    var photo = 0
    var csv = 0
    var manual = 0
    var gps = 0
    var health = 0

    mutating func add(source: String) {
        switch source {
        case FootprintSource.photo.rawValue: photo += 1
        case FootprintSource.csv.rawValue: csv += 1
        case FootprintSource.manual.rawValue: manual += 1
        case FootprintSource.gps.rawValue: gps += 1
        case FootprintSource.health.rawValue: health += 1
        default: break
        }
    }
}

enum SnapshotCache {
    static var pointSnapshots: [FootprintSnapshot] = []
    static var sourceCounts = FootprintSourceCounts()
    static var pointSnapshotGeneration = 0
    static var clusterIndex: ClusterIndex?
    static var monthStarts: [Date] = []
    static var stats: FootprintStats = FootprintStats()
    static var dataRegion: MKCoordinateRegion?
    static var pointRevision: MapPointLayerRevision?

    static func reset() {
        pointRevision = nil
        pointSnapshots.removeAll(keepingCapacity: false)
        sourceCounts = FootprintSourceCounts()
        pointSnapshotGeneration += 1
        clusterIndex = nil
        monthStarts.removeAll(keepingCapacity: false)
        stats = FootprintStats()
        dataRegion = nil
    }
}

struct MapPointLayerRevision: Equatable, Sendable {
    let trajectory: Int
    let place: Int
    let safety: Int
}

final class TrajectoryResolutionHandoff: @unchecked Sendable {
    private var value: TrajectoryResolution?
    init(_ value: TrajectoryResolution?) { self.value = value }
    func take() -> TrajectoryResolution? {
        defer { value = nil }
        return value
    }
}

struct MapScreen: View {
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("theme") private var themeRaw = AppTheme.crimson.rawValue
    @Environment(\.modelContext) private var context

    @State private var monthIndex: Double = 0
    @State private var minMonthIndex: Double = 0
    @State private var maxMonthIndex: Double = 0
    @State private var showDots = true
    @State private var showLines = true
    @State private var showWorkouts = true
    @State private var showPhotos = true
    @State private var timeScope: MapTimeScope = .all
    @State private var cameraCommand: MapCameraCommand = .none
    @State private var followsUser = false
    @State private var tapToast: String?
    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)
    @State private var reloadVersion = 0
    @State private var hasPositioned = false
    @State private var dataRegion: MKCoordinateRegion?
    @State private var lastClusterCenter: CLLocationCoordinate2D?
    @State private var clusterViewportGeneration = 0
    @State private var navigationFocusPending = false
    @Binding var chromeHidden: Bool
    @Bindable var navigation: AppNavigationCoordinator
    @AppStorage("mapType") private var mapTypeRaw = "standard"
    @State private var customMapSources: [CustomMapSource] = []
    @State private var cameraPitch: Double = 0
    @State private var headingFollowEnabled = false
    @State private var mapIsRotated = false
    @State private var highlightedReviewPhoto: MapPhotoHighlight?
    @State private var globeMode = false
    @State private var locationDetailsVisible = false
    @State private var locationDetailsTask: Task<Void, Never>?
    @State private var layerMenuVisible = false
    #if DEBUG
    @State private var bodyDiag = MapBodyDiag()
    #endif

    @State private var pointSnapshots: [FootprintSnapshot] = []
    @State private var clusterIndex: ClusterIndex?
    @State private var clusterMarkers: [PhotoCluster] = []
    @State private var clusterLevel: PhotoCluster.Level = .province
    @State private var markerToken = 0
    @State private var monthStarts: [Date] = []
    @State private var statsCache = FootprintStats()
    @State private var ready = false
    @State private var isLoading = false
    @State private var pendingReload = false
    @State private var photoLoadGeneration = 0
    @State private var usesLaunchPreview = false
    @State private var displayedSafetyRevision: Int?
    @State private var displayedTrajectoryRevision: Int?
    @State private var displayedPlaceRevision: Int?
    @State private var reloadTask: Task<Void, Never>?
    @State private var reloadDeadline: Date?
    @State private var lastFootprintLoadAt: Date?
    @State private var nonLiveChangePending = false
    private static let liveReloadInterval: TimeInterval = 300
    @State private var roadMatchTask: Task<Void, Never>?
    @State private var roadMatchedSegments: [String: RoadMatchedSegment] = [:]
    @State private var activityRoadBridges: [ActivityRoadBridge] = []
    @State private var roadMatchVersion = 0

    init(chromeHidden: Binding<Bool>, navigation: AppNavigationCoordinator) {
        #if DEBUG
        PerformanceDiagnostics.event("MapScreen.init")
        #endif
        _chromeHidden = chromeHidden
        _navigation = Bindable(wrappedValue: navigation)
    }

    private var theme: AppTheme { AppTheme(rawValue: themeRaw) ?? .crimson }
    private var activeCustomSource: CustomMapSource? {
        guard mapTypeRaw.hasPrefix("custom:"),
              let id = UUID(uuidString: String(mapTypeRaw.dropFirst("custom:".count))) else { return nil }
        return customMapSources.first(where: { $0.id == id })
    }

    private var mapPresentationSystem: CoordinateReferenceSystem {
        MapCoordinatePresentation.targetSystem(
            mapType: mapTypeRaw,
            customSourceSystem: activeCustomSource?.coordinateReferenceSystem)
    }

    private var months: [Date] { monthStarts }

    private var cutoffDate: Date? {
        guard !months.isEmpty else { return nil }
        let idx = min(Int(monthIndex.rounded()), months.count - 1)
        return Calendar.current.date(byAdding: .month, value: 1, to: months[idx])
    }

    private var visibleLiveTrack: LiveTrackSnapshot {
        let includesPresent = months.isEmpty || Int(monthIndex.rounded()) >= months.count - 1
        let cutoff = includesPresent ? nil : cutoffDate
        return LocationService.shared.liveTrackSnapshot.selecting { timestamp in
            (cutoff.map { timestamp < $0 } ?? true) && timeScope.contains(timestamp)
        }
    }

    private struct DerivedKey: Equatable {
        var reloadVersion: Int
        var monthIndex: Int
        var monthCount: Int
        var scope: MapTimeScope
        var snapshotCount: Int
        var showLines: Bool
        var showWorkouts: Bool
        var presentationSystem: CoordinateReferenceSystem
        var roadMatchVersion: Int
    }

    private struct DerivedLayers {
        var visible: [FootprintSnapshot] = []
        var routes: [RouteLine] = []
        var workoutRoutes: [RouteLine] = []
        var dots: [FootprintDot] = []
        var liveHistoryCoordinates: [LiveTrackMeasurementKey: CoordinateValue] = [:]
    }

    struct RouteBuildResult {
        var routes: [RouteLine] = []
        var roadAttachedPointIDs: Set<String> = []
    }

    @State private var derivedLayers = DerivedLayers()
    @State private var derivedVersion = 0
    @State private var derivedKey = DerivedKey(reloadVersion: -1, monthIndex: -1,
                                               monthCount: -1, scope: .all, snapshotCount: -1,
                                               showLines: true, showWorkouts: true,
                                               presentationSystem: .wgs84,
                                               roadMatchVersion: -1)
    @State private var derivedGeneration = 0
    @State private var derivedTask: Task<Void, Never>?

    private var currentDerivedKey: DerivedKey {
        DerivedKey(reloadVersion: reloadVersion,
                   monthIndex: Int(monthIndex.rounded()),
                   monthCount: monthStarts.count,
                   scope: timeScope,
                   snapshotCount: pointSnapshots.count,
                   showLines: showLines, showWorkouts: showWorkouts,
                   presentationSystem: mapPresentationSystem,
                   roadMatchVersion: roadMatchVersion)
    }

    private func scheduleDerivedRebuild(_ key: DerivedKey) {
        guard ready else { return }
        guard key != derivedKey else { return }
        derivedKey = key
        derivedGeneration += 1
        let generation = derivedGeneration
        let snapshots = pointSnapshots
        let cutoff = cutoffDate
        let scope = timeScope
        let showLines = key.showLines
        let showWorkouts = key.showWorkouts
        let presentationSystem = key.presentationSystem
        let matchedSegments = roadMatchedSegments
        let activityRoadBridges = activityRoadBridges
        let usesPersistentLODCache = !usesLaunchPreview
        #if DEBUG
        let startedAt = CACurrentMediaTime()
        #endif
        derivedTask?.cancel()
        derivedTask = Task.detached(priority: .userInitiated) {
            #if DEBUG
            let layers = PerformanceDiagnostics.measure(
                "CanonicalTrajectory.generation",
                metadata: "snapshots=\(snapshots.count)") {
                    Self.computeDerivedLayers(
                        snapshots: snapshots, cutoff: cutoff, scope: scope,
                        showLines: showLines, showWorkouts: showWorkouts,
                        presentationSystem: presentationSystem,
                        usesPersistentLODCache: usesPersistentLODCache,
                        matchedSegments: matchedSegments,
                        activityRoadBridges: activityRoadBridges)
                }
            #else
            let layers = Self.computeDerivedLayers(
                snapshots: snapshots, cutoff: cutoff, scope: scope,
                showLines: showLines, showWorkouts: showWorkouts,
                presentationSystem: presentationSystem,
                usesPersistentLODCache: usesPersistentLODCache,
                matchedSegments: matchedSegments,
                activityRoadBridges: activityRoadBridges)
            #endif
            #if DEBUG
            let ms = (CACurrentMediaTime() - startedAt) * 1000
            #endif
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.derivedGeneration == generation else { return }
                self.derivedLayers = layers
                self.derivedVersion += 1
                if usesLaunchPreview {
                    MapStartupDiagnostics.shared.mark(.cachedContentReady)
                    Task { @MainActor in
                        await Task.yield()
                        NotificationCenter.default.post(
                            name: .mapDisplayPreviewReady, object: nil)
                    }
                } else if displayedTrajectoryRevision == DataRevisionStore.snapshot().trajectory {
                    MapStartupDiagnostics.shared.mark(.visibleRegionFresh)
                }
                #if DEBUG
                MapDebugLog.log("derived 重算: \(String(format: "%.1f", ms))ms 可见\(layers.visible.count) 线\(layers.routes.count) 运动线\(layers.workoutRoutes.count) 点\(layers.dots.count)")
                #endif
            }
        }
    }

    private func scheduleRoadMatching(trajectories: [Trajectory],
                                      activityPlan: RecordedActivityPlan,
                                      revision: Int) {
        roadMatchTask?.cancel()
        activityRoadBridges = activityPlan.roadBridges
        guard !trajectories.isEmpty else {
            roadMatchedSegments = [:]
            roadMatchVersion += 1
            return
        }
        let startOfToday = Calendar.current.startOfDay(for: Date())
        let service = RoadMatchingService(provider: RoadMatchingProviderFactory.make())
        roadMatchTask = Task(priority: .utility) {
            if let cached = RoadMatchedGeometryStore.shared.load(dataRevision: revision) {
                guard !Task.isCancelled,
                      displayedTrajectoryRevision == revision else { return }
                roadMatchedSegments = cached
                roadMatchVersion += 1
                return
            }
            let results = await service.matchRecent(
                trajectories: trajectories, since: startOfToday)
            guard !Task.isCancelled,
                  displayedTrajectoryRevision == revision else { return }
            roadMatchedSegments = results.filter { $0.value.usesRoadGeometry }
            roadMatchVersion += 1
            let bridgeResults = await service.matchRoadBridges(
                activityPlan.roadBridges, since: startOfToday)
            guard !Task.isCancelled,
                  displayedTrajectoryRevision == revision else { return }
            roadMatchedSegments.merge(
                bridgeResults.filter { $0.value.usesRoadGeometry }) { _, latest in latest }
            if !roadMatchedSegments.isEmpty {
                _ = RoadMatchedGeometryStore.shared.save(
                    roadMatchedSegments, dataRevision: revision)
            }
            roadMatchVersion += 1
            #if DEBUG
            let matchedCount = roadMatchedSegments.count
            let rejectedCount = results.count - matchedCount
            PerformanceDiagnostics.event(
                "RoadMatching.completed",
                metadata: "matched=\(matchedCount) rejected=\(rejectedCount)")
            #endif
        }
    }

    nonisolated private static func computeDerivedLayers(snapshots: [FootprintSnapshot],
                                                         cutoff: Date?, scope: MapTimeScope,
                                                         showLines: Bool,
                                                         showWorkouts: Bool,
                                                         presentationSystem: CoordinateReferenceSystem,
                                                         usesPersistentLODCache: Bool,
                                                         matchedSegments: [String: RoadMatchedSegment],
                                                         activityRoadBridges: [ActivityRoadBridge] = []) -> DerivedLayers {
        var layers = DerivedLayers()
        guard let cutoff else { return layers }
        let isInWindow: (FootprintSnapshot) -> Bool = {
            $0.t < cutoff && scope.contains($0.t)
        }
        let filteredCount = snapshots.reduce(into: 0) { count, snapshot in
            if isInWindow(snapshot) { count += 1 }
        }
        let cap = 2500
        let stride = filteredCount > cap ? filteredCount / cap : 1
        var visible: [FootprintSnapshot] = []
        visible.reserveCapacity(min(filteredCount, cap + 1))
        var filteredOffset = 0
        for snapshot in snapshots where isInWindow(snapshot) {
            if filteredOffset % stride == 0 { visible.append(snapshot) }
            filteredOffset += 1
        }
        layers.visible = visible
        guard !Task.isCancelled else { return layers }

        let autoRoutes = makeRoutes(
            from: snapshots, workout: false,
            presentationSystem: presentationSystem,
            usesPersistentLODCache: usesPersistentLODCache,
            matchedSegments: matchedSegments,
            includes: {
                isInWindow($0) && MapLayerSemantics.isAutoTrajectory(
                    $0, workoutSourceVisible: showWorkouts)
            })
        let workoutRoutes = makeRoutes(
            from: snapshots, workout: true,
            presentationSystem: presentationSystem,
            usesPersistentLODCache: usesPersistentLODCache,
            matchedSegments: matchedSegments,
            includes: {
                isInWindow($0) && MapLayerSemantics.isWorkoutTrajectory(
                    $0, autoSourceVisible: showLines)
            })
        guard !Task.isCancelled else { return layers }
        var attachedCoordinates: [String: RoadGeometryCoordinate] = [:]
        let roadAttachedPointIDs = autoRoutes.roadAttachedPointIDs
            .union(workoutRoutes.roadAttachedPointIDs)
        for matched in matchedSegments.values
            where matched.usesRoadGeometry
                && !matched.sourceSegmentID.hasPrefix("activity-bridge:") {
            for attachment in matched.attachments
                where roadAttachedPointIDs.contains(attachment.pointID) {
                attachedCoordinates[attachment.pointID] = attachment.coordinate
            }
        }
        layers.routes = autoRoutes.routes
        if showLines {
            layers.routes += makeActivityBridgeRoutes(
                activityRoadBridges, matchedSegments: matchedSegments,
                attachedCoordinates: attachedCoordinates,
                presentationSystem: presentationSystem,
                usesPersistentLODCache: usesPersistentLODCache,
                includes: { $0 < cutoff && scope.contains($0) })
        }
        layers.workoutRoutes = workoutRoutes.routes

        var recentGPS: [FootprintSnapshot] = []
        for snapshot in snapshots.reversed() where isInWindow(snapshot)
            && snapshot.source == FootprintSource.gps.rawValue {
            let attached = attachedCoordinates[snapshotPointID(snapshot)]
            layers.liveHistoryCoordinates[.init(latitude: snapshot.lat, longitude: snapshot.lon,
                timestamp: snapshot.t)] = attached.map {
                    CoordinateValue(latitude: $0.latitude, longitude: $0.longitude)
                } ?? CoordinateValue(latitude: snapshot.lat, longitude: snapshot.lon)
            if recentGPS.count < 32,
               MapLayerSemantics.isFootprintDot(snapshot, workoutSourceVisible: showWorkouts) {
                recentGPS.append(snapshot)
            }
            if layers.liveHistoryCoordinates.count >= 1_024 { break }
        }

        #if DEBUG
        var logicalTrajectoryIDs = Set<String>()
        var trajectorySegmentIDs = Set<String>()
        for snapshot in snapshots where isInWindow(snapshot) {
            if let id = snapshot.trajectoryID { logicalTrajectoryIDs.insert(id) }
            if let id = snapshot.segmentID { trajectorySegmentIDs.insert(id) }
        }
        let renderedRoutes = layers.routes + layers.workoutRoutes
        let renderedPointCount = renderedRoutes.reduce(0) {
            $0 + $1.renderGeometry.rawPoints.count
        }
        PerformanceDiagnostics.count("renderGeometry.rawPointCount", by: filteredCount)
        PerformanceDiagnostics.count("renderGeometry.renderPointCount", by: renderedPointCount)
        PerformanceDiagnostics.count("MapPresentation.logicalTrajectoryCount",
                                     by: logicalTrajectoryIDs.count)
        PerformanceDiagnostics.count("MapPresentation.trajectorySegmentCount",
                                     by: trajectorySegmentIDs.count)
        PerformanceDiagnostics.count("MapPresentation.renderedGeometryCount",
                                     by: renderedRoutes.count)
        #endif

        let dotSnapshots = MapLayerSemantics.footprintDots(
            visible, workoutSourceVisible: showWorkouts)
        let buckets = freqBuckets(of: dotSnapshots)
        let sampledDotCapacity = max(1, 600 - recentGPS.count)
        let step = max(1, (dotSnapshots.count + sampledDotCapacity - 1) / sampledDotCapacity)
        let recentKeys = Set(recentGPS.map {
            LiveTrackMeasurementKey(latitude: $0.lat, longitude: $0.lon, timestamp: $0.t)
        })
        var dots: [FootprintDot] = []
        let sampled = dotSnapshots.enumerated().compactMap { index, snapshot -> FootprintSnapshot? in
            guard index % step == 0, !recentKeys.contains(.init(
                latitude: snapshot.lat, longitude: snapshot.lon, timestamp: snapshot.t)) else { return nil }
            return snapshot
        }
        for (index, s) in (sampled + recentGPS.reversed()).enumerated() {
            let attached = attachedCoordinates[snapshotPointID(s)]
            let canonical = attached.map {
                CoordinateValue(latitude: $0.latitude, longitude: $0.longitude)
            } ?? CoordinateValue(latitude: s.lat, longitude: s.lon)
            let displayed = MapCoordinatePresentation.display(
                canonical,
                targetSystem: presentationSystem)
            dots.append(FootprintDot(id: index, lat: displayed.latitude,
                                     lon: displayed.longitude,
                                     freq: freq(of: s, buckets: buckets)))
        }
        layers.dots = dots
        return layers
    }

    nonisolated private static func resolvedSnapshots(
        from points: [ResolvedTrajectoryPoint],
        matching footprintOriginalKeys: Set<UInt64>
    ) -> (snapshots: [FootprintSnapshot], matchedOriginalKeys: Set<UInt64>, metadataCount: Int) {
        var metadataPool = FootprintSnapshotMetadataPool()
        var snapshots: [FootprintSnapshot] = []
        snapshots.reserveCapacity(points.count)
        var matchedOriginalKeys = Set<UInt64>()
        matchedOriginalKeys.reserveCapacity(min(footprintOriginalKeys.count, points.count))
        for resolved in points {
            let key = originalPointKey(resolved.point.id)
            if footprintOriginalKeys.contains(key) {
                matchedOriginalKeys.insert(key)
            }
            snapshots.append(snapshot(from: resolved, metadataPool: &metadataPool))
        }
        return (snapshots, matchedOriginalKeys, metadataPool.count)
    }

    nonisolated private static func originalPointKey(_ id: String) -> UInt64 {
        var value: UInt64 = 14_695_981_039_346_656_037
        for byte in id.utf8 {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
        return value
    }

    nonisolated private static func snapshot(
        from resolved: ResolvedTrajectoryPoint,
        metadataPool: inout FootprintSnapshotMetadataPool
    ) -> FootprintSnapshot {
        let source: String
        switch resolved.source {
        case .healthWorkout: source = FootprintSource.health.rawValue
        case .coreLocation: source = FootprintSource.gps.rawValue
        case .imported: source = FootprintSource.csv.rawValue
        case .inferred: source = FootprintSource.manual.rawValue
        }
        let metadata = metadataPool.metadata(
            source: source, trajectoryID: resolved.trajectoryID,
            sessionID: resolved.sessionID, segmentID: resolved.segmentID,
            isSuppressedDuplicate: resolved.suppressedByTrajectoryID != nil,
            suppressedBySource: resolved.suppressedBySource?.rawValue)
        return FootprintSnapshot(
            lat: resolved.point.latitude, lon: resolved.point.longitude,
            t: resolved.point.timestamp, metadata: metadata)
    }

    nonisolated private static func freqBuckets(of snaps: [FootprintSnapshot]) -> [Int: Int] {
        var dict: [Int: Int] = [:]
        for s in snaps {
            let key = (Int((s.lat / 0.002).rounded()) << 16) ^ Int((s.lon / 0.002).rounded())
            dict[key, default: 0] += 1
        }
        return dict
    }

    nonisolated private static func freq(of s: FootprintSnapshot, buckets: [Int: Int]) -> Int {
        let key = (Int((s.lat / 0.002).rounded()) << 16) ^ Int((s.lon / 0.002).rounded())
        switch buckets[key] ?? 1 {
        case 1: return 1
        case 2...5: return 2
        case 6...20: return 3
        default: return 4
        }
    }

    nonisolated static func makeRoutes(
        from snapshots: [FootprintSnapshot], workout: Bool,
        presentationSystem: CoordinateReferenceSystem,
        usesPersistentLODCache: Bool,
        matchedSegments: [String: RoadMatchedSegment],
        includes: (FootprintSnapshot) -> Bool
    ) -> RouteBuildResult {
        var buckets: [Int: Int] = [:]
        for snapshot in snapshots where includes(snapshot) {
            let key = (Int((snapshot.lat / 0.002).rounded()) << 16)
                ^ Int((snapshot.lon / 0.002).rounded())
            buckets[key, default: 0] += 1
        }
        var lines: [RouteLine] = []
        var roadAttachedPointIDs = Set<String>()
        var currentCoordinates: [CLLocationCoordinate2D] = []
        var currentFrequencySum = 0
        var currentPointIDs: [String] = []
        var firstSnapshot: FootprintSnapshot?
        var prev: FootprintSnapshot?

        func flush() {
            guard currentCoordinates.count >= 2, let first = firstSnapshot else {
                currentCoordinates = []
                currentFrequencySum = 0
                currentPointIDs = []
                firstSnapshot = nil
                return
            }
            let avg = currentFrequencySum / currentCoordinates.count
            let identity = first.segmentID ?? first.trajectoryID ?? first.sessionID
                ?? "\(Int64((first.t.timeIntervalSince1970 * 1_000).rounded()))"
            let stableID = "\(workout ? "workout" : "auto"):\(identity):\(Int64((first.t.timeIntervalSince1970 * 1_000).rounded()))"
            let renderCoordinates: [CLLocationCoordinate2D]
            if let segmentID = first.segmentID,
               let matched = matchedSegments[segmentID], matched.usesRoadGeometry,
               Set(matched.attachments.map(\.pointID)) == Set(currentPointIDs) {
                roadAttachedPointIDs.formUnion(currentPointIDs)
                renderCoordinates = matched.displayLine.map { coordinate in
                    let displayed = MapCoordinatePresentation.display(
                        CoordinateValue(latitude: coordinate.latitude,
                                        longitude: coordinate.longitude),
                        targetSystem: presentationSystem)
                    return CLLocationCoordinate2D(
                        latitude: displayed.latitude, longitude: displayed.longitude)
                }
            } else {
                renderCoordinates = currentCoordinates
            }
            lines.append(RouteLine(coords: renderCoordinates, freq: avg,
                                   isWorkout: workout, stableID: stableID,
                                   usesPersistentLODCache: usesPersistentLODCache))
            currentCoordinates = []
            currentFrequencySum = 0
            currentPointIDs = []
            firstSnapshot = nil
        }

        var iterations = 0
        for s in snapshots where includes(s) {
            iterations += 1
            if iterations & 0x1FFF == 0, Task.isCancelled { return RouteBuildResult() }
            if let p = prev {
                let gap = s.t.timeIntervalSince(p.t)
                let dist = GeoMath.distanceMeters(from: (p.lat, p.lon), to: (s.lat, s.lon))
                let crossedDomainBoundary = MapLayerSemantics.crossesTrajectoryBoundary(p, s)
                let legacyNeedsInference = !MapLayerSemantics.hasExplicitTrajectoryBoundary(p, s)
                let unsafeGap = gap <= 0 || (!workout && (gap > 5 * 60 || dist > 5_000))
                if crossedDomainBoundary || unsafeGap || (legacyNeedsInference
                    && (gap > 45 * 60 || dist > 3000)) {
                    flush()
                }
            }
            if firstSnapshot == nil { firstSnapshot = s }
            let displayed = MapCoordinatePresentation.display(
                CoordinateValue(latitude: s.lat, longitude: s.lon),
                targetSystem: presentationSystem)
            currentCoordinates.append(CLLocationCoordinate2D(
                latitude: displayed.latitude, longitude: displayed.longitude))
            currentPointIDs.append(snapshotPointID(s))
            currentFrequencySum += freq(of: s, buckets: buckets)
            prev = s
        }
        flush()
        return RouteBuildResult(
            routes: lines, roadAttachedPointIDs: roadAttachedPointIDs)
    }

    nonisolated static func makeActivityBridgeRoutes(
        _ bridges: [ActivityRoadBridge],
        matchedSegments: [String: RoadMatchedSegment],
        attachedCoordinates: [String: RoadGeometryCoordinate] = [:],
        presentationSystem: CoordinateReferenceSystem,
        usesPersistentLODCache: Bool,
        includes: (Date) -> Bool
    ) -> [RouteLine] {
        bridges.compactMap { bridge in
            guard includes(bridge.startTime), includes(bridge.endTime),
                  let matched = matchedSegments[bridge.id], matched.usesRoadGeometry,
                  Set(matched.attachments.map(\.pointID))
                    == Set([bridge.from.id, bridge.to.id]) else { return nil }
            let from = attachedCoordinates[bridge.from.id] ?? RoadGeometryCoordinate(
                latitude: bridge.from.latitude,
                longitude: bridge.from.longitude)
            let to = attachedCoordinates[bridge.to.id] ?? RoadGeometryCoordinate(
                    latitude: bridge.to.latitude,
                    longitude: bridge.to.longitude)
            let coordinates = [from] + matched.geometry + [to]
            let displayed = coordinates.map { coordinate in
                let value = MapCoordinatePresentation.display(
                    CoordinateValue(latitude: coordinate.latitude,
                                    longitude: coordinate.longitude),
                    targetSystem: presentationSystem)
                return CLLocationCoordinate2D(
                    latitude: value.latitude, longitude: value.longitude)
            }
            return RouteLine(
                coords: displayed, freq: 1, isWorkout: false,
                stableID: bridge.id,
                usesPersistentLODCache: usesPersistentLODCache)
        }
    }

    nonisolated private static func snapshotPointID(_ snapshot: FootprintSnapshot) -> String {
        TrajectorySampleIdentity.footprint(
            source: snapshot.source, latitude: snapshot.lat,
            longitude: snapshot.lon, timestamp: snapshot.t)
    }

    private var dots: [FootprintDot] { derivedLayers.dots }
    private var routes: [RouteLine] { derivedLayers.routes }
    private var workoutRoutes: [RouteLine] { derivedLayers.workoutRoutes }

    private var autoRegion: MKCoordinateRegion {
        if let region = dataRegion { return region }
        let ud = UserDefaults.standard
        if let lat = ud.object(forKey: "lastRegionLat") as? Double,
           let lon = ud.object(forKey: "lastRegionLon") as? Double,
           let span = ud.object(forKey: "lastRegionSpan") as? Double, span > 0 {
            return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                      span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span))
        }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737),
            span: MKCoordinateSpan(latitudeDelta: 8, longitudeDelta: 8))
    }

    nonisolated static func boundsRegion(_ snaps: [FootprintSnapshot]) -> MKCoordinateRegion? {
        guard !snaps.isEmpty else { return nil }
        let lats = snaps.map { $0.lat }.sorted()
        let lons = snaps.map { $0.lon }.sorted()
        let lo = min(Int(Double(snaps.count) * 0.01), snaps.count / 2)
        let hi = min(max(snaps.count - 1 - lo, lo + 1), snaps.count - 1)
        let minLat = lats[lo], maxLat = lats[hi]
        let minLon = lons[lo], maxLon = lons[hi]
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
            span: MKCoordinateSpan(
                latitudeDelta: max(maxLat - minLat, 0.02) * 1.4,
                longitudeDelta: max(maxLon - minLon, 0.02) * 1.4))
    }

    private func lineOpacity(_ freq: Int) -> Double {
        switch freq {
        case 4: return 0.95
        case 3: return 0.8
        case 2: return 0.6
        default: return 0.35
        }
    }

    private func lineWidth(_ freq: Int) -> CGFloat {
        switch freq {
        case 4: return 3.2
        case 3: return 2.6
        case 2: return 2.2
        default: return 1.6
        }
    }

    @ViewBuilder
    private var locationDetailsCard: some View {
        if locationDetailsVisible, let loc = LocationService.shared.location {
            VStack(alignment: .leading, spacing: 3) {
                Text("当前位置").fontWeight(.semibold)
                Text(String(format: NSLocalizedString("精度 ±%dm", comment: "Location horizontal accuracy"),
                            Int(loc.horizontalAccuracy)))
                Text(loc.timestamp.formatted(date: .omitted, time: .standard))
            }
            .multilineTextAlignment(.leading)
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.1)))
            .transition(.opacity)
        }
    }

    var body: some View {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("MapScreen.body")
        let _ = bodyDiag.tick()
        #endif
        ZStack(alignment: .top) {
            FootprintMapView(
                dots: dots,
                routes: routes,
                workoutRoutes: workoutRoutes,
                markers: clusterMarkers,
                highlightedPhoto: highlightedReviewPhoto,
                stableLocation: LocationService.shared.location?.coordinate,
                liveTrack: visibleLiveTrack,
                liveHistoryCoordinates: derivedLayers.liveHistoryCoordinates,
                reduceMotion: reduceMotion,
                showPhotos: showPhotos,
                showDots: showDots,
                showLines: showLines,
                showWorkouts: showWorkouts,
                themeColor: UIColor(theme.color),
                contentToken: contentToken,
                markerToken: markerToken,
                mapType: mapTypeRaw,
                globeMode: false,
                customSource: activeCustomSource,
                camera: cameraCommand,
                onCameraMoved: handleCameraMoved,
                onRegionChanged: handleRegionChanged,
                onTap: handleMapTap,
                onMarkerTap: handleMarkerTap,
                onHighlightedPhotoTap: { assetID in
                    openExplore(ids: [assetID], clusterID: "review-photo:\(assetID)", startAt: 0)
                },
                onDoubleTap: toggleChrome,
                onHeadingChanged: { mapIsRotated = $0 })
            .ignoresSafeArea(edges: .all)
            .onAppear {
                #if DEBUG
                PerformanceDiagnostics.event("MapScreen.mapView.onAppear")
                #endif
                if !hasPositioned {
                    cameraCommand = .region(autoRegion, animated: false)
                }
                #if DEBUG
                MapDebugLog.log("onAppear: location=\(String(describing: LocationService.shared.location?.coordinate.latitude)) 快照=\(pointSnapshots.count) 标记=\(clusterMarkers.count)")
                #endif
            }
            .task {
                #if DEBUG
                PerformanceDiagnostics.event("MapScreen.task.locationStart")
                #endif
                LocationService.shared.start()
            }
            .onReceive(NotificationCenter.default.publisher(for: .photoRegionsUpdated)) { _ in
                #if DEBUG
                PerformanceDiagnostics.event("photoRegionsUpdated.receive.MapScreen")
                PerformanceDiagnostics.count("MapScreen.reload.requested")
                #endif
                scheduleReload()
            }

            if !chromeHidden {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        if navigation.suspendedReviewContext != nil {
                            Button(action: navigation.returnToReview) {
                                Label("回到回顾", systemImage: "chevron.left")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 11)
                                    .frame(height: 44)
                                    .background(.regularMaterial, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
                            }
                            .buttonStyle(.plain)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            timeScopeMenu
                            LiveRecordingStatusView(color: theme.color)
                            locationDetailsCard
                        }
                        Spacer(minLength: 16)
                        layerButton
                    }

                    if let highlight = highlightedReviewPhoto,
                       !timeScope.contains(highlight.timestamp) {
                        HStack(spacing: 10) {
                            Text("照片不在当前时间范围")
                                .font(.caption.weight(.medium))
                            Button("显示全部时间") {
                                timeScope = .all
                                lastClusterCenter = nil
                                loadOriginalPhotoLayer()
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }

            if chromeHidden {
                Button(action: toggleChrome) {
                    Image(systemName: "eye")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18)))
                        .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("显示地图控件")
                .accessibilityHint("退出纯净模式")
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.trailing, 16)
                .padding(.top, 8)
            }

            if !chromeHidden, layerMenuVisible {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            layerMenuVisible = false
                        }
                    }
                    .zIndex(40)
                mapLayerMenu
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.trailing, 16)
                    .padding(.top, 62)
                    .transition(reduceMotion
                        ? .opacity
                        : .scale(scale: 0.96, anchor: .topTrailing).combined(with: .opacity))
                    .zIndex(41)
            }

            if let toast = tapToast {
                Text(toast)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 210)
            }

            if !chromeHidden {
                Image(systemName: headingFollowEnabled ? "location.north.line.fill" :
                      (followsUser ? "location.fill" : "location"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(headingFollowEnabled || !followsUser ? theme.color : .primary)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(
                        headingFollowEnabled ? theme.color.opacity(0.75) : .white.opacity(0.18),
                        lineWidth: headingFollowEnabled ? 1.5 : 1))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                    .contentShape(Circle())
                    .gesture(
                        TapGesture(count: 2)
                            .exclusively(before: TapGesture(count: 1))
                            .onEnded { gesture in
                                switch gesture {
                                case .first: followCurrentHeading()
                                case .second: recenter()
                                }
                            }
                    )
                    .accessibilityLabel(headingFollowEnabled ? "正在按朝向跟随" : "回到当前位置")
                    .accessibilityHint("单击定位，双击按朝向跟随")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(named: "按朝向跟随") {
                        followCurrentHeading()
                    }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 14)
                .padding(.bottom, 104)
            }

            if !chromeHidden, mapIsRotated {
                Button(action: resetNorth) {
                    Image(systemName: "safari")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18)))
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("回正北")
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.leading, 14)
                .padding(.bottom, 104)
            }

            if !chromeHidden, let attribution = activeMapAttribution {
                Text(attribution)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 12)
                    .padding(.bottom, 80)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: chromeHidden) { _, hidden in
            if hidden {
                showTapToast(String(localized: "已进入纯净模式，单击屏幕恢复"))
            }
        }
        .onChange(of: currentDerivedKey) { _, key in
            scheduleDerivedRebuild(key)
        }
        .fullScreenCover(item: $navigation.locationReviewSession, onDismiss: restoreMapAfterLocationReview) { exploreSession in
            PhotoExploreView(session: exploreSession, theme: theme,
                             onFinishLocationReview: { navigation.finishLocationReview() })
        }
        .onChange(of: navigation.locationReviewSession?.phase) { _, phase in
            if case .transitioning(let next) = phase, let session = navigation.locationReviewSession {
                let targetLevel = session.level
                Task { @MainActor in
                    await Task.yield()
                    if let centroid = PhotoStore.centroid(level: targetLevel, regionName: next, in: context) {
                        appLog.info("[Camera] 自动飞往「\(next)」 质心(\(String(format: "%.4f", centroid.latitude)),\(String(format: "%.4f", centroid.longitude))) 距离\(Int(distance(for: targetLevel)))m")
                        cameraCommand = .region(
                            region(centeredAt: centroid, distance: distance(for: targetLevel)),
                            animated: !reduceMotion)
                    }
                    session.completePlaceTransition(to: next)
                }
            }
        }

        .onAppear {
            #if DEBUG
            PerformanceDiagnostics.event("MapScreen.onAppear")
            #endif
            let loadedSources = MapSourceStore.load()
            customMapSources = loadedSources
            if mapTypeRaw == "topographic", TopographicMapConfiguration.tileURLTemplate == nil {
                mapTypeRaw = "standard"
            } else if let selectedID = selectedCustomMapID,
                      !loadedSources.contains(where: { $0.id == selectedID }) {
                mapTypeRaw = "standard"
            }
            if !ready {
                if !SnapshotCache.pointSnapshots.isEmpty {
                    pointSnapshots = SnapshotCache.pointSnapshots
                    if let revision = SnapshotCache.pointRevision {
                        displayedTrajectoryRevision = revision.trajectory
                        displayedPlaceRevision = revision.place
                        displayedSafetyRevision = revision.safety
                    }
                    clusterIndex = SnapshotCache.clusterIndex
                    monthStarts = SnapshotCache.monthStarts
                    statsCache = SnapshotCache.stats
                    dataRegion = SnapshotCache.dataRegion
                    ready = true
                    let count = Double(max(0, SnapshotCache.monthStarts.count - 1))
                    minMonthIndex = 0
                    maxMonthIndex = count
                    monthIndex = count
                    if let index = clusterIndex {
                        let region = navigation.mapPhotoHighlight?.focusRegion
                            ?? SnapshotCache.dataRegion ?? autoRegion
                        let level = PhotoCluster.Level.level(for: region.span.latitudeDelta)
                        let result = ClusterIndex.adaptiveVisible(index, preferred: level, region: region)
                        clusterLevel = result.level
                        clusterMarkers = result.clusters
                        markerToken += 1
                    }
                }
                loadStartupPreview()
            } else {
                let current = DataRevisionStore.snapshot()
                if displayedTrajectoryRevision != current.trajectory
                    || displayedPlaceRevision != current.place {
                    scheduleReload()
                }
            }
            applyNavigationHighlight()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dataRevisionChanged)) { notification in
            guard let change = notification.object as? DataRevisionChange,
                  !change.domains.intersection([.trajectory, .place, .photo]).isEmpty else { return }
            if let displayedSafetyRevision,
               displayedSafetyRevision != DataRevisionStore.displaySafetyRevision() {
                pointSnapshots = []
                derivedLayers = DerivedLayers()
                derivedGeneration += 1
                derivedVersion += 1
                self.displayedSafetyRevision = nil
                displayedPlaceRevision = nil
                SnapshotCache.pointSnapshots = []
                SnapshotCache.pointRevision = nil
                clusterIndex = nil
                clusterMarkers = []
                markerToken += 1
                SnapshotCache.clusterIndex = nil
            }
            if change.domains.contains(.photo) {
                if let selected = navigation.mapPhotoHighlight,
                   PhotoStore.hiddenPhotoIDs().contains(selected.assetID) {
                    navigation.mapPhotoHighlight = nil
                }
                SnapshotCache.clusterIndex = nil
            }
            #if DEBUG
            PerformanceDiagnostics.event("dataRevision.receive.MapScreen",
                                           metadata: "domains=\(change.domains.rawValue)")
            PerformanceDiagnostics.count("MapScreen.reload.requested")
            #endif
            if change.domains.contains(.trajectory) {
                TrajectoryResolutionCache.shared.invalidate(for: change.current.trajectory)
            }
            let isLiveBatch = change.reason == "FootprintStore.trackBatch"
                && !change.domains.contains(.photo)
            if !isLiveBatch { nonLiveChangePending = true }
            scheduleReload(throttled: isLiveBatch)
        }
        .onChange(of: navigation.mapPhotoHighlight) { _, _ in applyNavigationHighlight() }
        .onReceive(NotificationCenter.default.publisher(for: .mapSourcesChanged)) { _ in
            let loadedSources = MapSourceStore.load()
            customMapSources = loadedSources
            if let selectedID = selectedCustomMapID,
               !loadedSources.contains(where: { $0.id == selectedID }) {
                mapTypeRaw = "standard"
            }
        }
        .onDisappear {
            roadMatchTask?.cancel()
            #if DEBUG
            PerformanceDiagnostics.event("MapScreen.onDisappear")
            #endif
        }
    }

    private var layerButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                layerMenuVisible.toggle()
            }
        } label: {
            Image(systemName: "square.3.layers.3d.top.filled")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(mapTypeRaw == "standard" && showPhotos && (showDots || showLines) && showWorkouts ? .primary : theme.color)
                .frame(width: 46, height: 46)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("地图图层")
        .accessibilityValue(layerMenuVisible ? "已展开" : "已收起")
    }

    private var mapLayerMenu: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("地图样式").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 4)
            layerRow("标准", selected: mapTypeRaw == "standard") { mapTypeRaw = "standard" }
            layerRow("静谧", selected: mapTypeRaw == MapBasePresentation.quietMapType) {
                mapTypeRaw = MapBasePresentation.quietMapType
            }
            layerRow("卫星", selected: mapTypeRaw == "satellite") { mapTypeRaw = "satellite" }
            if TopographicMapConfiguration.tileURLTemplate != nil {
                layerRow("户外", selected: mapTypeRaw == "topographic") { mapTypeRaw = "topographic" }
            }
            ForEach(customMapSources) { source in
                layerRow(source.name, selected: mapTypeRaw == "custom:\(source.id.uuidString)",
                         verbatim: true) {
                    mapTypeRaw = "custom:\(source.id.uuidString)"
                }
            }
            Divider().overlay(.white.opacity(0.10))
            Text("显示内容").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 4)
            layerRow("足迹", selected: showDots || showLines) {
                let next = !(showDots || showLines); showDots = next; showLines = next
            }
            layerRow("运动", selected: showWorkouts) { showWorkouts.toggle() }
            layerRow("照片", selected: showPhotos) { togglePhotos() }
            Divider().overlay(.white.opacity(0.10))
            Button {
                layerMenuVisible = false
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                    chromeHidden = true
                }
            } label: {
                HStack { Text("纯净模式"); Spacer(); Image(systemName: "eye.slash") }
                    .font(.footnote.weight(.medium))
                    .contentShape(Rectangle())
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 210)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    private func layerRow(_ title: String, selected: Bool, verbatim: Bool = false,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { (verbatim ? Text(verbatim: title) : Text(LocalizedStringKey(title)));
                     Spacer(); Image(systemName: selected ? "checkmark" : "circle") }
                .font(.footnote.weight(.medium))
                .contentShape(Rectangle())
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var visibilityButtons: some View {
        Button {
            let next = !(showDots || showLines)
            showDots = next
            showLines = next
        } label: {
            Label("足迹", systemImage: showDots || showLines ? "checkmark" : "circle")
        }
        Button { showWorkouts.toggle() } label: {
            Label("运动", systemImage: showWorkouts ? "checkmark" : "circle")
        }
        Button(action: togglePhotos) {
            Label("照片", systemImage: showPhotos ? "checkmark" : "circle")
        }
    }

    private var timeScopeMenu: some View {
        Menu {
            ForEach(MapTimeScope.choices(currentYear: Calendar.current.component(.year, from: Date())), id: \.self) { scope in
                Button {
                    guard timeScope != scope else { return }
                    timeScope = scope
                    lastClusterCenter = nil
                    loadOriginalPhotoLayer()
                } label: {
                    Label(timeScopeTitle(scope), systemImage: timeScope == scope ? "checkmark" : "calendar")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(timeScopeTitle(timeScope))
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(timeScope == .all ? Color.primary : theme.color)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }

    private func timeScopeTitle(_ scope: MapTimeScope) -> String {
        switch scope {
        case .all: return String(localized: "全部时间")
        case .year(let year):
            return year == Calendar.current.component(.year, from: Date())
                ? String(localized: "今年") : String(localized: "去年")
        }
    }

    @ViewBuilder
    private func mapTypeButton(_ type: String, title: String, icon: String) -> some View {
        Button {
            mapTypeRaw = type
            appLog.info("[Map] 地图类型 → \(title)")
        } label: {
            Label(title, systemImage: mapTypeRaw == type ? "checkmark" : icon)
        }
    }

    private var activeMapAttribution: String? {
        return activeCustomSource?.attribution
    }

    private var selectedCustomMapID: UUID? {
        guard mapTypeRaw.hasPrefix("custom:") else { return nil }
        return UUID(uuidString: String(mapTypeRaw.dropFirst("custom:".count)))
    }

    private func togglePhotos() {
        showPhotos.toggle()
        appLog.info("[Marker] 照片标记\(showPhotos ? "已开启" : "已关闭")")
    }

    private func setGlobeMode(_ enabled: Bool) {
        guard globeMode != enabled else { return }
        globeMode = enabled
        followsUser = false
        headingFollowEnabled = false
        if enabled {
            setPitch(0, animated: false)
            cameraCommand = .region(
                MKCoordinateRegion(center: autoRegion.center,
                                   span: MKCoordinateSpan(latitudeDelta: 145, longitudeDelta: 300)),
                animated: true
            )
        } else {
            cameraCommand = .region(dataRegion ?? autoRegion, animated: true)
        }
        appLog.info("[Map] 地图模式 → \(enabled ? "地球" : "平面")")
    }

    private var contentToken: Int {
        var h = 1123
        h = h &* 31 &+ derivedVersion
        h = h &* 31 &+ themeRaw.hashValue
        return h
    }

    private func handleRegionChanged(_ region: MKCoordinateRegion) {
        if navigationFocusPending, let target = navigation.mapPhotoHighlight?.focusRegion {
            let distance = GeoMath.distanceMeters(
                from: (region.center.latitude, region.center.longitude),
                to: (target.center.latitude, target.center.longitude))
            if distance > target.span.latitudeDelta * 111_000 * 0.2 { return }
            navigationFocusPending = false
        }
        navigation.mapCameraSnapshot = MapCameraSnapshot(
            latitude: region.center.latitude,
            longitude: region.center.longitude,
            latitudeDelta: region.span.latitudeDelta,
            longitudeDelta: region.span.longitudeDelta
        )
        guard let index = clusterIndex else { return }
        let requestedLevel = PhotoCluster.Level.stableLevel(for: region.span.latitudeDelta,
                                                            current: clusterLevel)
        let indexCopy = index
        let photoGeneration = photoLoadGeneration
        let requestedScope = timeScope

        var shouldRefresh = requestedLevel != clusterLevel
        if let last = lastClusterCenter {
            let moved = GeoMath.distanceMeters(from: (last.latitude, last.longitude),
                                               to: (region.center.latitude, region.center.longitude))
            let spanMeters = region.span.latitudeDelta * 111_000
            shouldRefresh = shouldRefresh || moved > spanMeters * 0.35
        }
        guard shouldRefresh || lastClusterCenter == nil else { return }
        lastClusterCenter = region.center
        clusterViewportGeneration += 1
        let viewportGeneration = clusterViewportGeneration
        Task.detached(priority: .userInitiated) {
            let result = ClusterIndex.adaptiveVisible(indexCopy, preferred: requestedLevel,
                                                      region: region)
            await MainActor.run {
                guard photoGeneration == self.photoLoadGeneration,
                      viewportGeneration == self.clusterViewportGeneration,
                      requestedScope == self.timeScope else { return }
                self.clusterLevel = result.level
                self.clusterMarkers = result.clusters
                self.markerToken += 1
                appLog.info("[Cluster] 级别=\(result.level) 可见集合 \(result.clusters.count) 个")
            }
        }
    }

    private func handleCameraMoved(_ center: CLLocationCoordinate2D) {
        navigationFocusPending = false
        headingFollowEnabled = false
        followsUser = false
        cameraCommand = .none
    }

    private func handleMarkerTap(_ cluster: PhotoCluster) {
        tapHaptic.impactOccurred()
        appLog.info("[Marker] 创建 Location Review → \(cluster.name)（×\(cluster.count)）")
        let ids = lockedPhotoIDs(for: cluster)
        openExplore(ids: ids, clusterID: cluster.id,
                    startAt: ids.isEmpty ? nil : Int.random(in: 0..<ids.count))
    }

    private func lockedPhotoIDs(for cluster: PhotoCluster) -> [String] {
        switch cluster.level {
        case .province:
            guard let key = cluster.id.split(separator: "|", maxSplits: 1).last.map(String.init) else {
                return []
            }
            return PhotoStore.all(in: context).compactMap { photo in
                guard photo.hasLocation else { return nil }
                let provinceKey = photo.provinceName ?? photo.countryName ?? "未知"
                return provinceKey == key ? photo.localIdentifier : nil
            }
        case .city:
            let parts = cluster.id.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { return [] }
            let provinceKey = parts[1]
            let cityKey = parts[2]
            return PhotoStore.all(in: context).compactMap { photo in
                guard photo.hasLocation else { return nil }
                let photoProvince = photo.provinceName ?? photo.countryName ?? "未知"
                let photoCity = photo.cityName ?? photo.provinceName ?? photoProvince
                return photoProvince == provinceKey && photoCity == cityKey
                    ? photo.localIdentifier : nil
            }
        case .district, .town, .block, .spot, .single:
            return cluster.sampleIds ?? []
        }
    }

    private func loadStartupPreview() {
        let revision = DataRevisionStore.snapshot()
        let safetyRevision = DataRevisionStore.displaySafetyRevision()
        Task {
            let cached = await Task.detached(priority: .userInitiated) {
                MapDisplaySnapshotStore.shared.load(revision: revision, safetyRevision: safetyRevision)
            }.value
            let current = DataRevisionStore.snapshot()
            var showedPreview = false
            if !ready, let cached, current.trajectory >= revision.trajectory,
               current.place >= revision.place,
               DataRevisionStore.displaySafetyRevision() == safetyRevision {
                usesLaunchPreview = true
                displayedSafetyRevision = safetyRevision
                displayedTrajectoryRevision = cached.trajectoryRevision
                displayedPlaceRevision = nil
                pointSnapshots = cached.points.map(\.snapshot)
                monthStarts = cached.months
                statsCache = cached.stats
                dataRegion = cached.region
                minMonthIndex = 0
                maxMonthIndex = Double(max(0, cached.months.count - 1))
                monthIndex = maxMonthIndex
                if !hasPositioned {
                    cameraCommand = .region(cached.region, animated: false)
                    hasPositioned = true
                }
                ready = true
                reloadVersion += 1
                showedPreview = true
            }
            if showedPreview {
                try? await Task.sleep(for: .milliseconds(350))
            }
            loadSnapshots()
        }
    }

    private func loadSnapshots() {
        loadOriginalPhotoLayer()
        guard !isLoading else { pendingReload = true; return }
        isLoading = true
        nonLiveChangePending = false
        #if DEBUG
        PerformanceDiagnostics.event("MapScreen.loadSnapshots.start")
        PerformanceDiagnostics.count("MapScreen.rebuild.started")
        #endif
        let container = context.container
        let selectedScope = timeScope
        let loadRevision = DataRevisionStore.snapshot()
        let loadSafetyRevision = DataRevisionStore.displaySafetyRevision()
        if !usesLaunchPreview,
           displayedSafetyRevision == loadSafetyRevision,
           displayedTrajectoryRevision == loadRevision.trajectory,
           displayedPlaceRevision == loadRevision.place {
            let displaySnaps = pointSnapshots
            let months = monthStarts
            let region = dataRegion
            #if DEBUG
            PerformanceDiagnostics.count("MapScreen.rebuild.photoOnly")
            #endif
            Task.detached(priority: .userInitiated) {
                await buildPhotoClusterLayer(
                    container: container, selectedScope: selectedScope,
                    loadRevision: loadRevision, loadSafetyRevision: loadSafetyRevision,
                    trajectoryRevision: loadRevision.trajectory,
                    resolution: TrajectoryResolutionHandoff(nil),
                    loadsResolutionOnDemand: true, displaySnaps: displaySnaps,
                    months: months, region: region, snapCount: displaySnaps.count)
            }
            return
        }
        Task.detached(priority: .userInitiated) {
            var footprintResult: (
                snapshots: [FootprintSnapshot], originalPointKeys: [UInt64], rowCount: Int
            ) =
                autoreleasepool {
                    let pointContext = ModelContext(container)
                    pointContext.autosaveEnabled = false
                    #if DEBUG
                    let rows = PerformanceDiagnostics.measure(
                        "SwiftData.footprint.fetch") {
                            (try? pointContext.fetch(FetchDescriptor<FootprintPoint>(
                                sortBy: [SortDescriptor(\.timestamp)]))) ?? []
                        }
                    let materialized: ([FootprintSnapshot], [UInt64]) = PerformanceDiagnostics.measure(
                        "FootprintSnapshot.build", metadata: "rows=\(rows.count)") {
                            var snapshots: [FootprintSnapshot] = []
                            var originalPointKeys: [UInt64] = []
                            snapshots.reserveCapacity(rows.count)
                            originalPointKeys.reserveCapacity(rows.count)
                            for row in rows {
                                let key = Self.originalPointKey(TrajectorySampleIdentity.footprint(
                                    source: row.sourceRaw, latitude: row.latitude,
                                    longitude: row.longitude, timestamp: row.timestamp))
                                snapshots.append(FootprintSnapshot(
                                    lat: row.latitude, lon: row.longitude,
                                    t: row.timestamp, source: row.sourceRaw,
                                    trajectoryID: row.trajectoryID,
                                    sessionID: row.sessionID, segmentID: row.segmentID))
                                originalPointKeys.append(key)
                            }
                            return (snapshots, originalPointKeys)
                        }
                    #else
                    let rows = (try? pointContext.fetch(FetchDescriptor<FootprintPoint>(
                        sortBy: [SortDescriptor(\.timestamp)]))) ?? []
                    var snapshots: [FootprintSnapshot] = []
                    var originalPointKeys: [UInt64] = []
                    snapshots.reserveCapacity(rows.count)
                    originalPointKeys.reserveCapacity(rows.count)
                    for row in rows {
                        let key = Self.originalPointKey(TrajectorySampleIdentity.footprint(
                            source: row.sourceRaw, latitude: row.latitude,
                            longitude: row.longitude, timestamp: row.timestamp))
                        snapshots.append(FootprintSnapshot(
                            lat: row.latitude, lon: row.longitude,
                            t: row.timestamp, source: row.sourceRaw,
                            trajectoryID: row.trajectoryID,
                            sessionID: row.sessionID, segmentID: row.segmentID))
                        originalPointKeys.append(key)
                    }
                    let materialized = (snapshots, originalPointKeys)
                    #endif
                    return (materialized.0, materialized.1, rows.count)
                }
            var snaps = footprintResult.snapshots
            var footprintOriginalKeys = footprintResult.originalPointKeys
            let footprintRowCount = footprintResult.rowCount
            footprintResult.snapshots.removeAll(keepingCapacity: false)
            footprintResult.originalPointKeys.removeAll(keepingCapacity: false)
            let trajectoryRevision = DataRevisionStore.snapshot().trajectory
            var trajectoryResolution = try? TrajectoryRepository(container: container).loadResolved()
            let roadMatchTrajectories = trajectoryResolution?.trajectories ?? []
            let startOfToday = Calendar.current.startOfDay(for: Date())
            let visibleRecentPointIDs = Set(trajectoryResolution?.points
                .filter {
                    $0.source == .coreLocation
                        && $0.point.timestamp >= startOfToday
                        && $0.suppressedByTrajectoryID == nil
                }
                .map { $0.point.id } ?? [])
            let roadMatchActivityPlan = RecordedActivityPlanner.plan(
                trajectories: roadMatchTrajectories,
                since: startOfToday,
                visiblePointIDs: visibleRecentPointIDs)
            #if DEBUG
            PerformanceDiagnostics.count("Dataset.footprintRows", by: footprintRowCount)
            #endif
            var footprintOriginalKeySet = Set(footprintOriginalKeys)
            var resolvedOriginalKeys = Set<UInt64>()
            var trajectorySnaps: [FootprintSnapshot]
            if let trajectoryResolution {
                #if DEBUG
                let result = PerformanceDiagnostics.measure(
                    "ResolvedSnapshot.build",
                    metadata: "points=\(trajectoryResolution.points.count)") {
                        Self.resolvedSnapshots(
                            from: trajectoryResolution.points,
                            matching: footprintOriginalKeySet)
                    }
                trajectorySnaps = result.snapshots
                resolvedOriginalKeys = result.matchedOriginalKeys
                PerformanceDiagnostics.count(
                    "FootprintSnapshot.uniqueMetadata", by: result.metadataCount)
                #else
                let result = Self.resolvedSnapshots(
                    from: trajectoryResolution.points,
                    matching: footprintOriginalKeySet)
                trajectorySnaps = result.snapshots
                resolvedOriginalKeys = result.matchedOriginalKeys
                #endif
            } else {
                let workoutSnaps = (try? TrajectoryRepository(container: container)
                    .loadWorkoutSnapshotsFallback()) ?? []
                trajectorySnaps = snaps.filter { $0.source == FootprintSource.gps.rawValue }
                    + workoutSnaps
                for index in snaps.indices
                    where snaps[index].source == FootprintSource.gps.rawValue {
                    resolvedOriginalKeys.insert(footprintOriginalKeys[index])
                }
            }
            var displaySnaps: [FootprintSnapshot] = []
            displaySnaps.reserveCapacity(snaps.count + trajectorySnaps.count)
            for index in snaps.indices
                where !resolvedOriginalKeys.contains(footprintOriginalKeys[index]) {
                displaySnaps.append(snaps[index])
            }
            displaySnaps.append(contentsOf: trajectorySnaps)
            #if DEBUG
            PerformanceDiagnostics.measure("FootprintSnapshot.sort.shared") {
                displaySnaps.sort { $0.t < $1.t }
            }
            #else
            displaySnaps.sort { $0.t < $1.t }
            #endif

            let cal = Calendar.current
            var monthCursor = CalendarMonthCursor(calendar: cal)
            var seen = Set<Date>()
            var perYear: [Int: Int] = [:]
            var completedSourceCounts = FootprintSourceCounts()
            for s in displaySnaps {
                if monthCursor.advance(to: s.t), let start = monthCursor.interval?.start {
                    seen.insert(start)
                }
                completedSourceCounts.add(source: s.source)
            }
            for s in snaps {
                perYear[cal.component(.year, from: s.t), default: 0] += 1
            }
            let months = seen.sorted()

            let st = snapshotStats(snaps)
            let region = Self.boundsRegion(displaySnaps)
            var statsResult = FootprintStats()
            statsResult.pointCount = st.count
            statsResult.distanceKM = st.distanceKM
            statsResult.activeDays = st.activeDays
            statsResult.firstDate = st.first
            statsResult.lastDate = st.last
            statsResult.perYear = perYear.sorted { $0.key < $1.key }
                .map { (year: $0.key, count: $0.value) }
            let completedStats = statsResult
            let completedSourceCountsResult = completedSourceCounts
            let completedDisplaySnaps = displaySnaps

            let snapCount = snaps.count
            let phaseOneAccepted = await MainActor.run { () -> Bool in
                let current = DataRevisionStore.snapshot()
                if current.trajectory != loadRevision.trajectory || current.place != loadRevision.place {
                    pendingReload = true
                }
                guard DataRevisionStore.displaySafetyRevision() == loadSafetyRevision else {
                    isLoading = false
                    pendingReload = false
                    scheduleReload()
                    return false
                }
                #if DEBUG
                let mainCommitStarted = CACurrentMediaTime()
                defer {
                    PerformanceDiagnostics.recordDuration(
                        "MapScreen.phase1.mainCommit",
                        milliseconds: (CACurrentMediaTime() - mainCommitStarted) * 1_000,
                        mainThread: true)
                }
                #endif
                reloadVersion += 1
                usesLaunchPreview = false
                lastFootprintLoadAt = Date()
                displayedSafetyRevision = loadSafetyRevision
                displayedTrajectoryRevision = loadRevision.trajectory
                displayedPlaceRevision = loadRevision.place
                SnapshotCache.pointRevision = MapPointLayerRevision(
                    trajectory: loadRevision.trajectory, place: loadRevision.place,
                    safety: loadSafetyRevision)
                SnapshotCache.pointSnapshots = completedDisplaySnaps
                SnapshotCache.sourceCounts = completedSourceCountsResult
                SnapshotCache.pointSnapshotGeneration += 1
                SnapshotCache.monthStarts = months
                SnapshotCache.stats = completedStats
                SnapshotCache.dataRegion = region
                pointSnapshots = completedDisplaySnaps
                monthStarts = months
                statsCache = completedStats
                dataRegion = region
                if let r = region {
                    let defaults = UserDefaults.standard
                    defaults.set(r.center.latitude, forKey: "lastRegionLat")
                    defaults.set(r.center.longitude, forKey: "lastRegionLon")
                    defaults.set(r.span.latitudeDelta, forKey: "lastRegionSpan")
                }
                let count = Double(max(0, months.count - 1))
                minMonthIndex = 0
                maxMonthIndex = count
                monthIndex = count
                if !hasPositioned {
                    hasPositioned = true
                    cameraCommand = .region(region ?? autoRegion, animated: false)
                }
                withAnimation(.easeOut(duration: 0.3)) { ready = true }
                scheduleRoadMatching(
                    trajectories: roadMatchTrajectories,
                    activityPlan: roadMatchActivityPlan,
                    revision: loadRevision.trajectory)
                #if DEBUG
                PerformanceDiagnostics.event("mapSnapshotReady.post.MapScreen")
                #endif
                Task { @MainActor in
                    await Task.yield()
                    NotificationCenter.default.post(name: .mapSnapshotReady, object: nil)
                }
                appLog.info("[Load] 首屏快照就绪：足迹\(snapCount)，照片聚合转入后台")
                return true
            }
            guard phaseOneAccepted else { return }

            if let region {
                _ = StatsSnapshotStore.shared.saveSummary(
                    completedStats, revision: loadRevision)
                _ = MapDisplaySnapshotStore.shared.save(
                    points: completedDisplaySnaps, months: months, region: region,
                    stats: completedStats, revision: loadRevision, safetyRevision: loadSafetyRevision)
            }

            snaps.removeAll(keepingCapacity: false)
            trajectorySnaps.removeAll(keepingCapacity: false)
            resolvedOriginalKeys.removeAll(keepingCapacity: false)
            footprintOriginalKeySet.removeAll(keepingCapacity: false)
            footprintOriginalKeys.removeAll(keepingCapacity: false)

            let resolutionHandoff = TrajectoryResolutionHandoff(trajectoryResolution)
            trajectoryResolution = nil
            await buildPhotoClusterLayer(
                container: container, selectedScope: selectedScope,
                loadRevision: loadRevision, loadSafetyRevision: loadSafetyRevision,
                trajectoryRevision: trajectoryRevision, resolution: resolutionHandoff,
                loadsResolutionOnDemand: false, displaySnaps: displaySnaps,
                months: months, region: region, snapCount: snapCount)
        }
    }

    nonisolated private func buildPhotoClusterLayer(
        container: ModelContainer,
        selectedScope: MapTimeScope,
        loadRevision: DataRevisionSnapshot,
        loadSafetyRevision: Int,
        trajectoryRevision: Int,
        resolution: TrajectoryResolutionHandoff,
        loadsResolutionOnDemand: Bool,
        displaySnaps: [FootprintSnapshot],
        months: [Date],
        region: MKCoordinateRegion?,
        snapCount: Int
    ) async {
        var trajectoryResolution = resolution.take()
        let photoContext = ModelContext(container)
        photoContext.autosaveEnabled = false
        #if DEBUG
        let allPhotoRows = PerformanceDiagnostics.measure("SwiftData.photo.fetch") {
            PhotoStore.mapPhotosInBackground(in: photoContext)
        }
        #else
        let allPhotoRows = PhotoStore.mapPhotosInBackground(in: photoContext)
        #endif
        let phRows = allPhotoRows.filter { selectedScope.contains($0.timestamp) }
        #if DEBUG
        PerformanceDiagnostics.count("Dataset.photoRows", by: allPhotoRows.count)
        PerformanceDiagnostics.count("Dataset.filteredPhotoRows", by: phRows.count)
        let photoRowTotal = phRows.count
        let photoRegionTotal = phRows.filter { $0.regionState == 1 }.count
        #else
        let photoRowTotal = 0
        let photoRegionTotal = 0
        #endif
        let matchablePhotos = phRows.filter { $0.regionState == 1 }
        let photoByID = Dictionary(matchablePhotos.map {
            ($0.localIdentifier, $0)
        }, uniquingKeysWith: { first, _ in first })
        let associationLookup = PhotoTrajectoryAssociationStore.shared.lookup(
            photos: matchablePhotos, safetyRevision: loadSafetyRevision)
        var associationRecords = associationLookup.reusableRecords
        let trailIndex: TrailIndex?
        if associationLookup.missingPhotoIDs.isEmpty {
            trailIndex = nil
            trajectoryResolution = nil
            TrajectoryResolutionCache.shared.discardTransientValue(for: trajectoryRevision)
            #if DEBUG
            PerformanceDiagnostics.count("PhotoAssociation.cacheHit",
                                         by: associationLookup.matches.count)
            #endif
        } else {
            if trajectoryResolution == nil, loadsResolutionOnDemand {
                trajectoryResolution = try? TrajectoryRepository(container: container).loadResolved()
            }
            var trailPoints: [TrailPoint]
            if let trajectoryResolution {
                trailPoints = trajectoryResolution.points.compactMap { resolved in
                    guard resolved.suppressedByTrajectoryID == nil else { return nil }
                    return TrailPoint(
                        lat: resolved.point.latitude, lon: resolved.point.longitude,
                        t: resolved.point.timestamp.timeIntervalSince1970,
                        source: resolved.source, trajectoryID: resolved.trajectoryID,
                        sessionID: resolved.sessionID, segmentID: resolved.segmentID,
                        horizontalAccuracy: resolved.point.horizontalAccuracy,
                        confidence: resolved.confidence,
                        originalPointID: resolved.point.id)
                }
            } else {
                trailPoints = displaySnaps.compactMap {
                    let source: TrajectorySource
                    if $0.source == FootprintSource.health.rawValue { source = .healthWorkout }
                    else if $0.source == FootprintSource.csv.rawValue,
                            $0.trajectoryID != nil { source = .imported }
                    else if $0.source == FootprintSource.gps.rawValue { source = .coreLocation }
                    else { return nil }
                    return TrailPoint(lat: $0.lat, lon: $0.lon,
                        t: $0.t.timeIntervalSince1970, source: source,
                        trajectoryID: $0.trajectoryID, sessionID: $0.sessionID,
                        segmentID: $0.segmentID)
                }
            }
            trajectoryResolution = nil
            TrajectoryResolutionCache.shared.discardTransientValue(for: trajectoryRevision)
            #if DEBUG
            trailIndex = PerformanceDiagnostics.measure(
                "TrailIndex.build", metadata: "points=\(trailPoints.count)") {
                    TrailIndex(points: trailPoints)
                }
            PerformanceDiagnostics.count("PhotoAssociation.cacheMiss",
                                         by: associationLookup.missingPhotoIDs.count)
            #else
            trailIndex = TrailIndex(points: trailPoints)
            #endif
            trailPoints.removeAll(keepingCapacity: false)
        }
        var snapExact = 0, snapSnap = 0, snapInterp = 0, snapKept = 0
        func countSnap(_ result: TrailSnapResult) {
            switch result.kind {
            case .exact: snapExact += 1
            case .snapped: snapSnap += 1
            case .interpolated: snapInterp += 1
            case .kept: snapKept += 1
            }
        }
        func captureAssociation(_ photoID: String, _ result: TrailSnapResult) {
            guard let photo = photoByID[photoID] else { return }
            associationRecords[photoID] = PhotoTrajectoryAssociationRecord(
                photo: photo, result: result)
        }
        #if DEBUG
        let clIndex = PerformanceDiagnostics.measure(
            "PhotoCluster.generation", metadata: "photos=\(phRows.count)") {
                ClusterIndex.build(records: phRows, trails: trailIndex,
                    associations: associationLookup.matches,
                    onSnap: countSnap, onAssociation: captureAssociation)
            }
        #else
        let clIndex = ClusterIndex.build(records: phRows, trails: trailIndex,
            associations: associationLookup.matches,
            onSnap: countSnap, onAssociation: captureAssociation)
        #endif
        _ = PhotoTrajectoryAssociationStore.shared.save(
            records: associationRecords, safetyRevision: loadSafetyRevision)
        let clProvince = clIndex.province.count
        let clCity = clIndex.city.count
        let clDistrict = clIndex.district.count
        let clTown = clIndex.town.count
        let clBlock = clIndex.block.count
        let clSpot = clIndex.spot.count
        let clSingle = clIndex.single.count
        let snapCounts = (exact: snapExact, snapped: snapSnap,
                          interpolated: snapInterp, kept: snapKept)

        appLog.info("[Load] 照片聚合就绪：省\(clProvince)/市\(clCity)/区\(clDistrict)/点\(clSpot)")

        await MainActor.run {
            let current = DataRevisionStore.snapshot()
            guard current.photo == loadRevision.photo,
                  current.trajectory == loadRevision.trajectory,
                  current.place == loadRevision.place,
                  selectedScope == timeScope else {
                isLoading = false
                pendingReload = false
                scheduleReload(throttled: !nonLiveChangePending
                    && current.photo == loadRevision.photo)
                return
            }
            #if DEBUG
            let mainCommitStarted = CACurrentMediaTime()
            defer {
                PerformanceDiagnostics.recordDuration(
                    "MapScreen.phase2.mainCommit",
                    milliseconds: (CACurrentMediaTime() - mainCommitStarted) * 1_000,
                    mainThread: true)
            }
            #endif
            photoLoadGeneration += 1
            SnapshotCache.clusterIndex = clIndex
            clusterIndex = clIndex
            let count = Double(max(0, months.count - 1))
            let visibleRegion = currentPhotoViewport
            let level = PhotoCluster.Level.level(for: visibleRegion.span.latitudeDelta)
            let initialClusters = ClusterIndex.adaptiveVisible(
                clIndex, preferred: level, region: visibleRegion)
            clusterLevel = initialClusters.level
            clusterMarkers = initialClusters.clusters
            markerToken += 1
            #if DEBUG
            MapDebugLog.log("快照就绪：足迹\(snapCount) 照片记录\(photoRowTotal)条(区域=\(photoRegionTotal)) 聚合省\(clProvince)/市\(clCity)/区\(clDistrict)/镇\(clTown)/街\(clBlock)/点\(clSpot)/单\(clSingle) 可见标记\(clusterMarkers.count)")
            MapDebugLog.log("轨迹吸附：精确\(snapCounts.exact) 吸附\(snapCounts.snapped) 插值\(snapCounts.interpolated) 保持\(snapCounts.kept)")
            if let r = region {
                MapDebugLog.log("数据范围：中心(\(String(format: "%.2f", r.center.latitude)),\(String(format: "%.2f", r.center.longitude))) 跨度(\(String(format: "%.2f", r.span.latitudeDelta)))")
            }
            #endif
            isLoading = false
            MapStartupDiagnostics.shared.mark(.photoLayerReady)
            MapStartupDiagnostics.shared.mark(.backgroundRefreshComplete)
            #if DEBUG
            PerformanceDiagnostics.event("MapScreen.loadSnapshots.complete")
            #endif
            applyTestHooks(markerCount: clusterMarkers.count, sliderMax: count)
            if pendingReload {
                pendingReload = false
                scheduleReload(throttled: !nonLiveChangePending)
            }
        }
    }

    private func loadOriginalPhotoLayer() {
        photoLoadGeneration += 1
        let generation = photoLoadGeneration
        let container = context.container
        let scope = timeScope
        let revision = DataRevisionStore.snapshot().photo
        Task.detached(priority: .userInitiated) {
            let photoContext = ModelContext(container)
            photoContext.autosaveEnabled = false
            let rows = PhotoStore.mapPhotosInBackground(in: photoContext)
            let index = ClusterIndex.build(records: rows.filter { scope.contains($0.timestamp) })
            await MainActor.run {
                guard generation == photoLoadGeneration,
                      revision == DataRevisionStore.snapshot().photo,
                      scope == timeScope else { return }
                clusterIndex = index
                SnapshotCache.clusterIndex = index
                let region = currentPhotoViewport
                let visible = ClusterIndex.adaptiveVisible(
                    index, preferred: .level(for: region.span.latitudeDelta), region: region)
                clusterLevel = visible.level
                clusterMarkers = visible.clusters
                markerToken += 1
                MapStartupDiagnostics.shared.mark(.photoLayerReady)
            }
        }
    }

    private var currentPhotoViewport: MKCoordinateRegion {
        guard let snapshot = navigation.mapCameraSnapshot else { return dataRegion ?? autoRegion }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: snapshot.latitude, longitude: snapshot.longitude),
            span: MKCoordinateSpan(latitudeDelta: snapshot.latitudeDelta,
                                   longitudeDelta: snapshot.longitudeDelta))
    }

    private func scheduleReload(throttled: Bool = false) {
        let now = Date()
        var fireAt = now.addingTimeInterval(0.9)
        if throttled, let last = lastFootprintLoadAt {
            if let pending = reloadDeadline, pending > now { return }
            fireAt = max(fireAt, last.addingTimeInterval(Self.liveReloadInterval))
        }
        reloadDeadline = fireAt
        reloadTask?.cancel()
        #if DEBUG
        PerformanceDiagnostics.count("MapScreen.reload.debounceScheduled")
        #endif
        reloadTask = Task {
            try? await Task.sleep(for: .seconds(max(0, fireAt.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            reloadDeadline = nil
            #if DEBUG
            PerformanceDiagnostics.count("MapScreen.reload.debounceFired")
            #endif
            loadSnapshots()
        }
    }

    private func toggleChrome() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            chromeHidden.toggle()
        }
        appLog.info("[Chrome] 纯净模式=\(chromeHidden)")
    }

    private func resetNorth() {
        cameraCommand = .north(animated: !reduceMotion)
        appLog.info("[Camera] 朝向回正北")
    }

    private func handleMapTap(_ coord: CLLocationCoordinate2D) {
        if chromeHidden {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                chromeHidden = false
            }
            appLog.info("[Chrome] 单击恢复显示")
            return
        }
        appLog.debug("[Map] 普通点击不打开照片 Review: \(coord.latitude),\(coord.longitude)")
    }

    private func openExplore(ids: [String], clusterID: String = "map-selection", startAt: Int? = nil) {
        guard !ids.isEmpty else {
            showTapToast(String(localized: "该区域暂无照片"))
            return
        }
        let newSession = ExploreSession(level: RegionLevel.district, regionName: "", context: context,
                                        source: .mapCluster(clusterID: clusterID))
        newSession.loadPhotos(ids: ids, startAt: startAt ?? Int.random(in: 0..<100_000))
        navigation.locationReviewSession = newSession
    }

    private func openExplore(level: String, region name: String,
                             clusterID: String = "map-selection", startAt: Int? = nil) {
        guard !name.isEmpty else {
            showTapToast(String(localized: "该区域暂无照片"))
            return
        }
        let newSession = ExploreSession(level: level, regionName: name, context: context,
                                        source: .mapCluster(clusterID: clusterID))
        newSession.loadPhotos(for: name, startAt: startAt ?? Int.random(in: 0..<100_000))
        navigation.locationReviewSession = newSession
        if let centroid = PhotoStore.centroid(level: level, regionName: name, in: context) {
            cameraCommand = .region(
                region(centeredAt: centroid, distance: distance(for: level)),
                animated: !reduceMotion)
        }
    }

    private func distance(for level: String) -> Double {
        switch level {
        case RegionLevel.district: return 8000
        case RegionLevel.city: return 50000
        case RegionLevel.province: return 380000
        default: return 2500000
        }
    }

    private func mapDistance(for level: PhotoCluster.Level) -> Double {
        switch level {
        case .province: return 420_000
        case .city: return 90_000
        case .district: return 24_000
        case .town: return 9_000
        case .block: return 4_000
        case .spot: return 1_400
        case .single: return 600
        }
    }

    private func applyNavigationHighlight() {
        guard let highlight = navigation.mapPhotoHighlight else {
            highlightedReviewPhoto = nil
            navigationFocusPending = false
            return
        }
        showPhotos = true
        highlightedReviewPhoto = highlight
        followsUser = false
        headingFollowEnabled = false
        hasPositioned = true
        let region = highlight.focusRegion
        navigationFocusPending = true
        navigation.mapCameraSnapshot = MapCameraSnapshot(
            latitude: region.center.latitude, longitude: region.center.longitude,
            latitudeDelta: region.span.latitudeDelta, longitudeDelta: region.span.longitudeDelta)
        cameraCommand = .region(region, animated: !reduceMotion)
        refreshNavigationPhotoClusters(for: highlight)
    }

    private func refreshNavigationPhotoClusters(for highlight: MapPhotoHighlight) {
        guard let index = clusterIndex else { return }
        let region = highlight.focusRegion
        let scope = timeScope
        let photoGeneration = photoLoadGeneration
        clusterViewportGeneration += 1
        let viewportGeneration = clusterViewportGeneration
        lastClusterCenter = region.center
        Task.detached(priority: .userInitiated) {
            let result = ClusterIndex.adaptiveVisible(
                index, preferred: .level(for: region.span.latitudeDelta), region: region)
            await MainActor.run {
                guard viewportGeneration == clusterViewportGeneration,
                      photoGeneration == photoLoadGeneration,
                      scope == timeScope,
                      navigation.mapPhotoHighlight?.requestID == highlight.requestID else { return }
                clusterLevel = result.level
                clusterMarkers = result.clusters
                markerToken += 1
            }
        }
    }

    private func restoreMapAfterLocationReview() {
        navigation.locationReviewSession = nil
        guard let snapshot = navigation.mapCameraSnapshot else { return }
        cameraCommand = .region(
            MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: snapshot.latitude, longitude: snapshot.longitude),
                span: MKCoordinateSpan(latitudeDelta: snapshot.latitudeDelta,
                                       longitudeDelta: snapshot.longitudeDelta)
            ),
            animated: !reduceMotion
        )
    }

    private func region(centeredAt coordinate: CLLocationCoordinate2D, distance: Double) -> MKCoordinateRegion {
        let delta = max(distance / 55_000, 0.001)
        return MKCoordinateRegion(center: coordinate,
                                  span: MKCoordinateSpan(latitudeDelta: delta, longitudeDelta: delta))
    }

    private func showTapToast(_ text: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { tapToast = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { tapToast = nil }
        }
    }

    private func recenter() {
        guard let coord = LocationService.shared.location?.coordinate else {
            showTapToast(String(localized: "正在获取当前位置"))
            LocationService.shared.start()
            return
        }
        appLog.info("[Camera] 回到当前位置: \(String(format: "%.5f", coord.latitude)),\(String(format: "%.5f", coord.longitude))")
        headingFollowEnabled = false
        followsUser = true
        cameraCommand = .userTracking(followHeading: false, animated: !reduceMotion)
        revealLocationDetails()
    }

    private func followCurrentHeading() {
        guard LocationService.shared.location != nil else {
            showTapToast(String(localized: "正在获取当前位置"))
            LocationService.shared.start()
            return
        }
        headingFollowEnabled = true
        followsUser = true
        cameraCommand = .userTracking(followHeading: true, animated: !reduceMotion)
        revealLocationDetails()
        appLog.info("[Camera] 双击定位 → 开启位置与指南针朝向跟随")
    }

    private func revealLocationDetails() {
        locationDetailsTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            locationDetailsVisible = true
        }
        locationDetailsTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                    locationDetailsVisible = false
                }
            }
        }
    }

    private func setPitch(_ value: Double, animated: Bool) {
        cameraPitch = min(max(value, 0), 70)
        cameraCommand = .pitch(cameraPitch, animated: animated)
        appLog.info("[Camera] 俯角 → \(Int(cameraPitch))°")
    }

    private func cycleTheme() {
        let all = AppTheme.allCases
        let index = all.firstIndex(of: theme) ?? 0
        themeRaw = all[(index + 1) % all.count].rawValue
    }

    private func setRange(_ min: Double, _ max: Double) {
        minMonthIndex = min
        maxMonthIndex = max
        monthIndex = max
    }

    private func yearStart(_ year: Int) -> Double {
        Double(yearStartIndex(months: months, year: year))
    }

    private func applyTestHooks(markerCount: Int, sliderMax: Double) {
        #if DEBUG
        if TestHooks.photosHidden { showPhotos = false }
        if TestHooks.photoToggle {
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                togglePhotos()
                appLog.info("[Test] 照片图层快速切换 1/2 → \(showPhotos ? "开" : "关")")
                try? await Task.sleep(nanoseconds: 350_000_000)
                togglePhotos()
                appLog.info("[Test] 照片图层快速切换 2/2 → \(showPhotos ? "开" : "关")")
            }
        }
        if TestHooks.routeToggle {
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                for index in 1...12 {
                    showLines.toggle()
                    appLog.info("[Test] 路线快速切换 \(index)/12 → \(showLines ? "开" : "关")（路线组=\(routes.count)）")
                    try? await Task.sleep(nanoseconds: 180_000_000)
                }
            }
        }
        if TestHooks.headingFollow {
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                followCurrentHeading()
                appLog.info("[Test] 位置+指南针朝向跟随已触发")
            }
        }
        let showing = showPhotos
        appLog.info("[Marker] 照片标记 \(markerCount) 个（初始\(showing ? "显示" : "关闭")）")
        if TestHooks.autoExplore { scheduleAutoExplore() }
        if TestHooks.fakePan || TestHooks.autoRecenter { scheduleCameraTestHooks() }
        if TestHooks.markerTap {
            appLog.info("[Test] markerTap 钩子注册（标记数=\(clusterMarkers.count)）")
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                appLog.info("[Test] markerTap 唤醒（标记数=\(clusterMarkers.count)）")
                if let first = clusterMarkers.first {
                    appLog.info("[Test] 模拟点击照片标记 → \(first.name)")
                    handleMarkerTap(first)
                }
            }
        }
        if TestHooks.doubleTap {
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                appLog.info("[Test] 模拟双击 → 纯净模式")
                toggleChrome()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                appLog.info("[Test] 模拟单击 → 恢复显示")
                toggleChrome()
            }
        }
        if let month = TestHooks.startMonth {
            minMonthIndex = 0
            maxMonthIndex = sliderMax
            monthIndex = min(Double(month), sliderMax)
        } else if let t = TestHooks.startTheme {
            themeRaw = t
        } else if TestHooks.dotMode {
            showDots = true
        }
        if let mapType = TestHooks.startMapType,
           ["standard", MapBasePresentation.quietMapType, "satellite", "topographic"].contains(mapType) {
            mapTypeRaw = mapType
        }
        if let pitch = TestHooks.startPitch {
            setPitch(pitch, animated: false)
        }
        #endif
    }
    #if DEBUG
    private func scheduleAutoExplore() {
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            openExplore(level: RegionLevel.city, region: "哈尔滨市")
            appLog.info("[Test] 模拟点击地图 → 打开「哈尔滨市」照片探索")
        }
    }

    private func scheduleCameraTestHooks() {
        if TestHooks.fakePan {
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                appLog.info("[Test] 模拟用户拖动地图 → 北京")
                cameraCommand = .region(region(centeredAt: CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074),
                                               distance: 1500), animated: true)
            }
        }
        if TestHooks.autoRecenter {
            Task {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                appLog.info("[Test] 模拟点击「回到当前位置」")
                recenter()
            }
        }
    }
    #endif
}

#if DEBUG
private final class MapBodyDiag {
    private var evals = 0
    private var lastLog = Date()

    func tick() {
        evals += 1
        let now = Date()
        let elapsed = now.timeIntervalSince(lastLog)
        guard elapsed >= 5 else { return }
        MapDebugLog.log("MapScreen body: \(evals) 次 / \(String(format: "%.1f", elapsed))s")
        evals = 0
        lastLog = now
    }
}
#endif
