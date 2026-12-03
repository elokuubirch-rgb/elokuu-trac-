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

    /// 共享容器：后台足迹通知的入库观察者使用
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

        // Establish the receiving service before expensive model initialization.
        // The writer can accept points before its container is configured.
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

        // 单一语言来源：让系统级回退（AppleLanguages）始终跟随应用内设置。
        // 快速切 Tab / 分页滑动时，任何未继承 environment(\.locale) 的视图
        // 回退到应用语言，而不是系统语言（此前会闪现法语界面）。
        let languageRaw = UserDefaults.standard.string(forKey: "appLanguage")
            ?? AppLanguage.simplifiedChinese.rawValue
        AppLanguage.syncAppleLanguages(languageRaw)
        appLog.info("[App] 语言=\(languageRaw)")

        #if DEBUG && targetEnvironment(simulator)
        if fp["FP_UI_TEST"] == "1", fp["FP_ISOLATED_REVIEW_STORE"] == "1" {
            ReviewHistoryStore.reset()
            ReviewSessionPersistence.reset()
            UserDefaults.standard.set(10, forKey: "reviewGroupSize")
        }
        #endif
        storage.configure(factory: {
            #if DEBUG && targetEnvironment(simulator)
            if fp["FP_FORCE_STORE_FAILURE"] == "1" {
                throw NSError(domain: "Trace.StorageValidation", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "验证：存储暂时不可用"])
            }
            let isolated = fp["FP_UI_TEST"] == "1" && fp["FP_ISOLATED_REVIEW_STORE"] == "1"
            if isolated {
                return try ModelContainer(for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
                    WorkoutRouteRecord.self, WorkoutRoutePoint.self,
                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            }
            #endif
            return try ModelContainer(for: FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
                WorkoutRouteRecord.self, WorkoutRoutePoint.self)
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
            if try await RecordingServices.coordinator?.resetIsPending() == true {
                try await DataManagementService.resetAllLocalData(in: container.mainContext)
            }
            TrackPointBatchWriter.shared.configure(container: container)
            try await RecordingServices.coordinator?.recover()
            #if DEBUG
            StorageAuditDiagnostics.runIfRequested()
            guard ProcessInfo.processInfo.environment["FP_SKIP_HEALTH_RESTORE"] != "1" else { return }
            #endif
            HealthKitSyncCoordinator.shared.restoreIfEnabled(container: container)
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
            Group {
                #if DEBUG
                if TestHooks.performanceLargeScaleSeed {
                    PerformanceLargeScaleSeedView(container: container)
                } else if onboarded {
                    MainTabView()
                } else {
                    OnboardingView { onboarded = true }
                }
                #else
                if onboarded {
                    MainTabView()
                } else {
                    OnboardingView { onboarded = true }
                }
                #endif
            }
    }
}

#if DEBUG
/// 隔离模拟器造数入口。完成后刻意不进入产品页面，确保后续冷启动审计在
/// 全新进程、无造数峰值残留的条件下执行。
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
