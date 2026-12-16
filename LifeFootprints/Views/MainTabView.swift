import SwiftUI
import SwiftData
import MapKit

extension Notification.Name {
    static let mapSnapshotReady = Notification.Name("mapSnapshotReady")
    static let reviewPhotoLocationRequested = Notification.Name("reviewPhotoLocationRequested")
    #if DEBUG
    static let performanceOpenSettings = Notification.Name("performanceOpenSettings")
    static let performanceCloseSettings = Notification.Name("performanceCloseSettings")
    #endif
}

enum AppTab: Int, Hashable {
    case map = 0
    case review = 1
    case statistics = 2
}

enum MapEntrySource: Equatable {
    case mapTab
    case review(sessionID: UUID, assetID: String)
}

struct MapPhotoHighlight: Equatable {
    let requestID = UUID()
    let assetID: String
    let latitude: Double
    let longitude: Double
    let timestamp: Date
    let thumbnailPath: String?
    let clusterID: String?
    let focusDistance: Double

    var focusRegion: MKCoordinateRegion {
        let delta = max(focusDistance / 55_000, 0.001)
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            span: MKCoordinateSpan(latitudeDelta: delta, longitudeDelta: delta)
        )
    }
}

struct MapCameraSnapshot: Equatable {
    let latitude: Double
    let longitude: Double
    let latitudeDelta: Double
    let longitudeDelta: Double
}

struct SuspendedReviewContext: Equatable {
    let sessionID: UUID
    let assetID: String
    let index: Int
    let source: ReviewSource
}

@MainActor
@Observable
final class AppNavigationCoordinator {
    var selectedTab: AppTab
    var mapEntrySource: MapEntrySource = .mapTab
    var mapPhotoHighlight: MapPhotoHighlight?
    var globalReviewSession: ExploreSession?
    var reviewOverviewGroups: [ReviewOverviewGroup] = []
    var locationReviewSession: ExploreSession?
    var suspendedReviewContext: SuspendedReviewContext?
    var mapCameraSnapshot: MapCameraSnapshot?
    var mapTimeScope: MapTimeScope = .today
    var nativeMapSystem: CoordinateReferenceSystem = NativeMapPresentationEvidence.restoredSystem() ?? .wgs84

    init(selectedTab: AppTab = .map) { self.selectedTab = selectedTab }

    func showOnMap(photo: PhotoRecord, session: ExploreSession) {
        suspendedReviewContext = SuspendedReviewContext(
            sessionID: session.id,
            assetID: photo.localIdentifier,
            index: session.index,
            source: session.source
        )
        mapEntrySource = .review(sessionID: session.id, assetID: photo.localIdentifier)
        mapPhotoHighlight = MapPhotoHighlight(assetID: photo.localIdentifier,
                                              latitude: photo.latitude,
                                              longitude: photo.longitude,
                                              timestamp: photo.timestamp,
                                              thumbnailPath: photo.thumbnailPath,
                                              clusterID: nil,
                                              focusDistance: 1_200)
        selectedTab = .map
    }

    func returnToReview() {
        guard suspendedReviewContext != nil else { return }
        if let session = globalReviewSession {
            session.reconcileAvailablePhotos()
            reviewOverviewGroups = reviewOverviewGroups.compactMap { group in
                let available = session.availablePhotoIDs(from: group.photoIDs)
                guard !available.isEmpty else { return nil }
                return ReviewOverviewGroup(title: group.title, photoIDs: available,
                                           previewID: group.previewID, completed: group.completed)
            }
            if session.photos.isEmpty { globalReviewSession = nil }
        }
        mapEntrySource = .mapTab
        mapPhotoHighlight = nil
        selectedTab = .review
        suspendedReviewContext = nil
    }

    func finishLocationReview() {
        locationReviewSession = nil
        mapEntrySource = .mapTab
        mapPhotoHighlight = nil
    }
}

struct MainTabView: View {
    @AppStorage("theme") private var themeRaw = AppTheme.crimson.rawValue
    @AppStorage("mapType") private var mapTypeRaw = "standard"
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigation: AppNavigationCoordinator
    @State private var chromeHidden = false
    @State private var motionPrompt = MotionPermissionPrompt.shared
    @State private var launchDataReady = !SnapshotCache.pointSnapshots.isEmpty
    @State private var minimumLogoElapsed = false
    @State private var reviewImmersive = false
    @State private var didScheduleLegacyRouteMigration = false

    init() {
        #if DEBUG
        PerformanceDiagnostics.event("MainTabView.init")
        _navigation = State(initialValue: AppNavigationCoordinator(
            selectedTab: AppTab(rawValue: TestHooks.startTab ?? 0) ?? .map))
        #else
        _navigation = State(initialValue: AppNavigationCoordinator())
        #endif
    }

    var body: some View {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("MainTabView.body")
        #endif
        GeometryReader { viewport in
        ZStack(alignment: .bottom) {
            Group {
              if scenePhase != .background {
               ZStack {
                MapScreen(chromeHidden: $chromeHidden, navigation: navigation)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .zIndex(navigation.selectedTab == .map ? 1 : 0)
                    .allowsHitTesting(navigation.selectedTab == .map)
                    .accessibilityHidden(navigation.selectedTab != .map)
                ReviewTabView(
                    session: $navigation.globalReviewSession,
                    groups: $navigation.reviewOverviewGroups,
                    isActive: navigation.selectedTab == .review && scenePhase == .active,
                    onShowLocation: { photo, session in
                        navigation.showOnMap(photo: photo, session: session)
                    },
                    onReturnToMap: { navigation.selectedTab = .map },
                    onImmersiveChanged: { reviewImmersive = $0 }
                )
                .frame(width: viewport.size.width, height: viewport.size.height)
                .zIndex(navigation.selectedTab == .review ? 1 : 0)
                .allowsHitTesting(navigation.selectedTab == .review)
                .accessibilityHidden(navigation.selectedTab != .review)
                StatsScreen(isActive: navigation.selectedTab == .statistics && scenePhase == .active)
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .zIndex(navigation.selectedTab == .statistics ? 1 : 0)
                    .allowsHitTesting(navigation.selectedTab == .statistics)
                    .accessibilityHidden(navigation.selectedTab != .statistics)
            }
              } else {
                Color.clear
              }
            }
            .tint(AppTheme(rawValue: themeRaw)?.color ?? .red)
            .preferredColorScheme(.dark)
            .overlay(alignment: .top) { RecordingStorageBanner() }
            .sheet(isPresented: $motionPrompt.isPresenting) {
                MotionPermissionCard(onContinue: { motionPrompt.proceed() },
                                     onLater: { motionPrompt.postpone() })
            }
            .onAppear(perform: applyTestHooks)
            .onReceive(NotificationCenter.default.publisher(for: .mapSnapshotReady)) { _ in
                guard !didScheduleLegacyRouteMigration else { return }
                didScheduleLegacyRouteMigration = true
                let container = context.container
                Task.detached(priority: .utility) {
                    _ = LegacyRouteMigration.runIfNeeded(container: container)
                    WorkoutRouteCompaction.runIfNeeded(container: container)
                }
            }
            .task {
                var batches = 0
                while await RegionService.geocodeNextBatch(in: context) > 0 {
                    batches += 1
                    if batches % 5 == 0 {
                        #if DEBUG
                        PerformanceDiagnostics.event("photoRegionsUpdated.post.batch")
                        #endif
                        NotificationCenter.default.post(name: .photoRegionsUpdated, object: nil)
                    }
                }
                if batches > 0 {
                    #if DEBUG
                    PerformanceDiagnostics.event("photoRegionsUpdated.post.final")
                    #endif
                    NotificationCenter.default.post(name: .photoRegionsUpdated, object: nil)
                }
            }
            .task {
                #if DEBUG
                if TestHooks.tabCycle {
                    for tab in [AppTab.review, .statistics, .map, .review, .statistics, .map] {
                        try? await Task.sleep(for: .seconds(2))
                        navigation.selectedTab = tab
                        appLog.info("[Test] 自动切 Tab → \(tab.rawValue)")
                    }
                }
                #endif
            }
            .task {
                #if DEBUG
                guard TestHooks.performanceAutoCycle else { return }
                for _ in 0..<600 where SnapshotCache.clusterIndex == nil {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                let requestedScenario = TestHooks.performanceScenario
                PerformanceDiagnostics.event(
                    "AUDIT_STEADY_STATE_BEGIN",
                    metadata: "scenario=\(requestedScenario ?? "all")|snapshots=\(SnapshotCache.pointSnapshots.count)|clustersReady=\(SnapshotCache.clusterIndex != nil)")

                if requestedScenario == nil || requestedScenario == "map_stats_map" {
                    for iteration in 1...20 {
                        PerformanceDiagnostics.event("AUDIT_SCENARIO",
                                                     metadata: "map_stats_map|\(iteration)")
                        withAnimation(.easeInOut(duration: 0.27)) {
                            navigation.selectedTab = .statistics
                        }
                        try? await Task.sleep(for: .milliseconds(450))
                        withAnimation(.easeInOut(duration: 0.27)) {
                            navigation.selectedTab = .map
                        }
                        try? await Task.sleep(for: .milliseconds(450))
                    }
                }

                if requestedScenario == nil || requestedScenario == "map_settings_map" {
                    for iteration in 1...20 {
                        PerformanceDiagnostics.event("AUDIT_SCENARIO",
                                                     metadata: "map_settings_map|\(iteration)")
                        navigation.selectedTab = .statistics
                        try? await Task.sleep(for: .milliseconds(350))
                        NotificationCenter.default.post(name: .performanceOpenSettings, object: nil)
                        try? await Task.sleep(for: .milliseconds(450))
                        NotificationCenter.default.post(name: .performanceCloseSettings, object: nil)
                        try? await Task.sleep(for: .milliseconds(450))
                        navigation.selectedTab = .map
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }

                if requestedScenario == nil || requestedScenario == "stats_settings_stats" {
                    navigation.selectedTab = .statistics
                    try? await Task.sleep(for: .milliseconds(450))
                    for iteration in 1...20 {
                        PerformanceDiagnostics.event("AUDIT_SCENARIO",
                                                     metadata: "stats_settings_stats|\(iteration)")
                        NotificationCenter.default.post(name: .performanceOpenSettings, object: nil)
                        try? await Task.sleep(for: .milliseconds(450))
                        NotificationCenter.default.post(name: .performanceCloseSettings, object: nil)
                        try? await Task.sleep(for: .milliseconds(450))
                    }
                }
                PerformanceDiagnostics.event("AUDIT_SCENARIO_COMPLETE")
                try? await Task.sleep(for: .seconds(2))
                PerformanceDiagnostics.flush()
                #endif
            }

            let hidesTabBar = (navigation.selectedTab == .review && reviewImmersive)
                || (navigation.selectedTab == .map && chromeHidden)
            customTabBar
                .opacity(hidesTabBar ? 0 : 1)
                .allowsHitTesting(!hidesTabBar)
                .accessibilityHidden(hidesTabBar)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: hidesTabBar)

            if !launchDataReady || !minimumLogoElapsed {
                BrandLoadingView(accent: AppTheme(rawValue: themeRaw)?.color ?? .red)
                    .transition(.opacity)
                    .zIndex(100)
            }
        }
        .frame(width: viewport.size.width, height: viewport.size.height)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: chromeHidden)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: launchDataReady)
        .task {
            #if DEBUG
            let duration: UInt64 = ProcessInfo.processInfo.environment["FP_HOLD_LOGO"] == "1"
                ? 3_000_000_000 : 650_000_000
            #else
            let duration: UInt64 = 650_000_000
            #endif
            try? await Task.sleep(nanoseconds: duration)
            minimumLogoElapsed = true
            if launchDataReady { MapStartupDiagnostics.shared.mark(.mapShellReady) }
        }
        .task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !launchDataReady {
                appLog.warning("[Launch] 快照准备超时，先进入界面并在后台继续加载")
                launchDataReady = true
                MapStartupDiagnostics.shared.mark(.mapShellReady)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mapSnapshotReady)) { _ in
            launchDataReady = true
            if minimumLogoElapsed { MapStartupDiagnostics.shared.mark(.mapShellReady) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mapDisplayPreviewReady)) { _ in
            launchDataReady = true
            if minimumLogoElapsed { MapStartupDiagnostics.shared.mark(.mapShellReady) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .localDataReset)) { _ in
            navigation.globalReviewSession = nil
            navigation.reviewOverviewGroups.removeAll(keepingCapacity: false)
            navigation.locationReviewSession = nil
            navigation.suspendedReviewContext = nil
            navigation.mapPhotoHighlight = nil
            navigation.mapEntrySource = .mapTab
            reviewImmersive = false
        }
        .onAppear {
            #if DEBUG
            PerformanceDiagnostics.event("MainTabView.onAppear")
            if TestHooks.performanceAutoCycle {
                UIApplication.shared.isIdleTimerDisabled = true
            }
            #endif
            LocationService.shared.restoreBackgroundMonitoring()
            LocationService.shared.setAppActive(scenePhase == .active)
            WorkoutRouteCompaction.schedule(container: context.container, after: 30)
        }
        .onChange(of: scenePhase) { _, phase in
            LocationService.shared.setAppActive(phase == .active)
            if phase != .active { ReviewHistoryStore.flushNow() }
            if phase == .background { WorkoutRouteCompaction.requestStop() }
            if phase == .active {
                PhotoIndexSyncService.shared?.refreshAutomaticSync()
                WorkoutRouteCompaction.schedule(container: context.container)
            }
        }
        .onChange(of: navigation.selectedTab) { oldTab, newTab in
            #if DEBUG
            PerformanceDiagnostics.tabSelectionChanged(from: oldTab.rawValue,
                                                       to: newTab.rawValue)
            DispatchQueue.main.async {
                PerformanceDiagnostics.tabFirstFrameCommitted(tab: newTab.rawValue)
            }
            #endif
        }
        .onDisappear {
            #if DEBUG
            PerformanceDiagnostics.event("MainTabView.onDisappear")
            PerformanceDiagnostics.flush()
            if TestHooks.performanceAutoCycle {
                UIApplication.shared.isIdleTimerDisabled = false
            }
            #endif
        }
    }

    private var customTabBar: some View {
        MainLiquidTabBar(
            selectedTab: Binding(
                get: { navigation.selectedTab },
                set: { tab in
                    navigation.selectedTab = tab
                    if tab == .map, navigation.suspendedReviewContext == nil {
                        navigation.mapEntrySource = .mapTab
                    }
                }
            ),
            accent: AppTheme(rawValue: themeRaw)?.color ?? .mint,
            onMapDoubleTap: {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                    chromeHidden.toggle()
                }
                appLog.info("[Chrome] tab 双击 → 纯净模式=\(chromeHidden)")
            }
        )
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func applyTestHooks() {
        #if DEBUG
        guard TestHooks.seedSample || TestHooks.importCSV || TestHooks.seedPhotos
                || TestHooks.seedCustomMap || TestHooks.performanceVisualSeed else { return }
        let hasData = (try? context.fetchCount(FetchDescriptor<FootprintPoint>())) ?? 0
        let photoCount = (try? context.fetchCount(FetchDescriptor<PhotoRecord>())) ?? 0
        if TestHooks.seedSample, hasData == 0 {
            TestHooks.seedSampleData(into: context)
        }
        if TestHooks.performanceVisualSeed, hasData == 0 {
            TestHooks.seedPerformanceVisualData(into: context)
        }
        if TestHooks.seedPhotos, photoCount == 0 {
            TestHooks.seedPhotoData(into: context)
        }
        if TestHooks.importCSV {
            TestHooks.importSampleCSV(into: context)
        }
        if TestHooks.seedCustomMap, let template = TopographicMapConfiguration.tileURLTemplate {
            let id = UUID(uuidString: "E8FA647E-2214-4D99-A7D1-C33B33CF5A24")!
            let source = CustomMapSource(id: id, name: "Cold Start Tile Test",
                                         urlTemplate: template, minimumZoom: 0, maximumZoom: 20,
                                         attribution: "© MapTiler · © OpenStreetMap contributors")
            MapSourceStore.upsert(source)
            mapTypeRaw = "custom:\(id.uuidString)"
        }
        #endif
    }
}
