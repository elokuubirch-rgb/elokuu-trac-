import SwiftUI
import SwiftData
import os

let appLog = Logger(subsystem: "com.footprints.LifeFootprints", category: "test")

@main
struct LifeFootprintsApp: App {
    @UIApplicationDelegateAdaptor(AppLifecycleAdapter.self) private var lifecycleAdapter
    @AppStorage("onboarded") private var onboarded = false
    @AppStorage("appLanguage") private var appLanguageRaw = AppLanguage.simplifiedChinese.rawValue

    private var appLanguage: AppLanguage {
        AppLanguage(rawValue: appLanguageRaw) ?? .simplifiedChinese
    }

    @State private var storage = ApplicationStorage.shared

    init() {
        MapStartupDiagnostics.shared.mark(.processStarted)
        #if DEBUG
        let fp = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("FP_") }
        if fp["FP_UI_TEST"] == "1", fp["FP_PRESERVE_USER_PREFERENCES"] != "1" {
            UserDefaults.standard.set(true, forKey: "onboarded")
            UserDefaults.standard.set(false, forKey: "bgFootprints")
            UserDefaults.standard.set(false,
                                      forKey: HealthKitSyncCoordinator.automaticSyncEnabledKey)
        }
        if let language = fp["FP_LANGUAGE"], AppLanguage(rawValue: language) != nil {
            UserDefaults.standard.set(language, forKey: "appLanguage")
        }
        appLog.info("[App] 测试环境变量: \(fp)")
        appLog.info("[App] onboarded=\(UserDefaults.standard.bool(forKey: "onboarded"))")
        #endif

        RecordingServices.coordinator?.start()
        LocationService.shared.restoreBackgroundMonitoring()
        #if DEBUG && targetEnvironment(simulator)
        if fp["FP_UI_TEST"] == "1", fp["FP_RECORDING_DURATION_FIXTURE"] == "1" {
            var accumulator = RecordingDurationAccumulator()
            let base = Date(timeIntervalSince1970: 1_700_000_000), run = UUID()
            let times = Array(stride(from: 0, through: 120, by: 10))
                + Array(stride(from: 130, through: 220, by: 10)) + [400]
            for time in times {
                let north = time <= 120 ? 0 : Double(time - 120) * 4
                let date = base.addingTimeInterval(Double(time))
                accumulator.observe(RecordingEnvelope(sample: RawLocationSample(
                    latitude: 31 + north / 111_000, longitude: 121, timestamp: date,
                    speed: time <= 120 ? 0 : 4, horizontalAccuracy: 5, source: .standard),
                    receivedAt: date, receivedUptime: Double(time), runID: run, configuration: .init()))
            }
            var health = RecordingHealthSnapshot()
            health.durations = accumulator.summary
            RecordingHealthStore.shared.apply(health)
        }
        #endif

        let languageRaw = UserDefaults.standard.string(forKey: "appLanguage")
            ?? AppLanguage.simplifiedChinese.rawValue
        AppLanguage.syncAppleLanguages(languageRaw)
        appLog.info("[App] 语言=\(languageRaw)")

        #if DEBUG && targetEnvironment(simulator)
        let isolatedStore = fp["FP_UI_TEST"] == "1" && fp["FP_ISOLATED_REVIEW_STORE"] == "1"
        if isolatedStore {
            UserDefaults.standard.set(false, forKey: ObservationEvidenceStore.enabledKey)
            ReviewHistoryStore.reset()
            ReviewSessionPersistence.reset()
            UserDefaults.standard.set(10, forKey: "reviewGroupSize")
        }
        let configuration = isolatedStore ? ModelConfiguration(isStoredInMemoryOnly: true) : ModelConfiguration()
        #else
        let configuration = ModelConfiguration()
        #endif
        storage.configure(factory: {
            #if DEBUG && targetEnvironment(simulator)
            if fp["FP_FORCE_STORE_FAILURE"] == "1" {
                throw NSError(domain: "Trace.StorageValidation", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "验证：存储暂时不可用"])
            }
            if fp["FP_UI_TEST"] == "1", fp["FP_STARTUP_FAILURE"] == "1" {
                throw NSError(domain: "Trace.StartupTest", code: 1)
            }
            #endif
            let container = try TraceStoreStartup.open(configuration: configuration,
                                                       finalizeRestore: TraceRestoreMaintenance.finishOnMain)
            #if DEBUG && targetEnvironment(simulator)
            if configuration.isStoredInMemoryOnly, fp["FP_EVIDENCE_FIXTURE"] == "1" {
                try LocationEvidenceFixture.seed(container: container)
            }
            #endif
            AppLanguage.syncAppleLanguages(UserDefaults.standard.string(forKey: "appLanguage")
                                           ?? AppLanguage.simplifiedChinese.rawValue)
            return container
        }, bootstrap: { container in
            #if DEBUG && targetEnvironment(simulator)
            if fp["FP_UI_TEST"] == "1", fp["FP_MAP_TIME_FIXTURE"] == "1" {
                SnapshotCache.reset()
                try MapTimeFixture.seed(container: container)
                DataRevisionStore.commit([.trajectory, .place, .photo, .stats],
                    reason: "isolated-map-time-fixture", invalidatesDisplay: true)
                if fp["FP_MAP_STALE_PREVIEW_FIXTURE"] == "1" {
                    try MapTimeFixture.seedStalePreview(container: container)
                }
                return
            }
            #endif
            if (try? await RecordingServices.coordinator?.resetIsPending()) == true {
                try await DataManagementService.resetAllLocalData(in: container.mainContext)
            }
            if UserDefaults.standard.bool(forKey: RecordingServices.restoreResetPendingKey) {
                try await RecordingServices.coordinator?.beginReset()
                try await RecordingServices.coordinator?.finishReset()
                UserDefaults.standard.removeObject(forKey: RecordingServices.restoreResetPendingKey)
            }
            ReviewHistoryStore.configure(container: container)
            ObservationEvidenceStore.shared.configure(container: container)
            TrackPointBatchWriter.shared.configure(container: container)
            try await RecordingServices.coordinator?.recoverForLaunch()
            #if DEBUG
            if ProcessInfo.processInfo.environment["FP_UI_TEST"] != "1" {
                PhotoIndexSyncService.configure(container: container)
            }
            StorageAuditDiagnostics.runIfRequested()
            guard ProcessInfo.processInfo.environment["FP_SKIP_HEALTH_RESTORE"] != "1" else { return }
            #else
            PhotoIndexSyncService.configure(container: container)
            #endif
            HealthKitSyncCoordinator.shared.restoreIfEnabled(container: container)
        }, pendingRestore: {
            !configuration.isStoredInMemoryOnly && FileManager.default.fileExists(
                atPath: TraceRestoreRequest.directory(for: configuration.url).path)
        }, cancelRestore: {
            try TraceRestoreRequest.cancel(for: configuration.url)
        })
    }

    var body: some Scene {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("LifeFootprintsApp.body")
        #endif
        WindowGroup {
            Group {
                if let container = storage.container {
                    appContent(container: container)
                        .modelContainer(container)
                } else {
                    StorageUnavailableView(storage: storage)
                }
            }
            .environment(\.locale, appLanguage.locale)
            .id(appLanguage.rawValue)
        }
    }

    @ViewBuilder private func appContent(container: ModelContainer) -> some View {
        #if DEBUG
        normalContent(container: container)
        #else
        if onboarded { MainTabView() } else { OnboardingView { onboarded = true } }
        #endif
    }

    #if DEBUG
    @ViewBuilder private func normalContent(container: ModelContainer) -> some View {
                    #if targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["FP_LIVE_TRACK_FIXTURE"] == "1" {
                        LiveTrackFixtureView()
                    } else if ProcessInfo.processInfo.environment["FP_NATURAL_TRACK_FIXTURE"] == "1" {
                        NaturalTrackFixtureView()
                    } else if ProcessInfo.processInfo.environment["FP_UI_TEST"] == "1",
                       ProcessInfo.processInfo.environment["FP_ISOLATED_REVIEW_STORE"] == "1",
                       ProcessInfo.processInfo.environment["FP_PHOTOKIT_FIXTURE"] == "1" {
                        PhotoKitIndexFixtureView(container: container)
                    } else {
                        defaultContent(container: container)
                    }
                    #else
                    defaultContent(container: container)
                    #endif
    }
    @ViewBuilder private func defaultContent(container: ModelContainer) -> some View {
                    if TestHooks.performanceLargeScaleSeed {
                        PerformanceLargeScaleSeedView(container: container)
                    } else if onboarded {
                        MainTabView()
                    } else {
                        OnboardingView { onboarded = true }
                    }
    }
    #endif
}

#if DEBUG
private struct PerformanceLargeScaleSeedView: View {
    let container: ModelContainer
    @State private var status = "正在生成 182 万点性能夹具…"

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(status)
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .task {
            let succeeded = await TestHooks.seedLargeScalePerformanceData(into: container)
            status = succeeded
                ? "性能夹具已完成，可以终止进程并开始冷启动审计"
                : "性能夹具生成失败；已停止，未进入产品页面"
        }
    }
}
#endif
