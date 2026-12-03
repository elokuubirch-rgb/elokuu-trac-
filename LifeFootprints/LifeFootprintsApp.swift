import SwiftUI
import SwiftData
import os

let appLog = Logger(subsystem: "com.footprints.LifeFootprints", category: "test")

@main
struct LifeFootprintsApp: App {
    @AppStorage("onboarded") private var onboarded = false
    @AppStorage("appLanguage") private var appLanguageRaw = AppLanguage.simplifiedChinese.rawValue

    private var appLanguage: AppLanguage {
        AppLanguage(rawValue: appLanguageRaw) ?? .simplifiedChinese
    }

    @State private var startup: TraceAppStartup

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

        let languageRaw = UserDefaults.standard.string(forKey: "appLanguage")
            ?? AppLanguage.simplifiedChinese.rawValue
        AppLanguage.syncAppleLanguages(languageRaw)
        appLog.info("[App] 语言=\(languageRaw)")

        let configuration: ModelConfiguration
        #if DEBUG && targetEnvironment(simulator)
        let isolatedReviewTest = fp["FP_UI_TEST"] == "1"
            && fp["FP_ISOLATED_REVIEW_STORE"] == "1"
        if isolatedReviewTest {
            UserDefaults.standard.set(false, forKey: ObservationEvidenceStore.enabledKey)
            ReviewHistoryStore.reset()
            ReviewSessionPersistence.reset()
            UserDefaults.standard.set(10, forKey: "reviewGroupSize")
            configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        } else {
            configuration = ModelConfiguration()
        }
        #else
        configuration = ModelConfiguration()
        #endif
        let state = TraceAppStartup(pendingRestore: {
            !configuration.isStoredInMemoryOnly && FileManager.default.fileExists(
                atPath: TraceRestoreRequest.directory(for: configuration.url).path)
        }, cancelRestore: {
            try TraceRestoreRequest.cancel(for: configuration.url)
        }, deferStart: true) {
            #if DEBUG
            if ProcessInfo.processInfo.environment["FP_UI_TEST"] == "1",
               ProcessInfo.processInfo.environment["FP_STARTUP_FAILURE"] == "1" {
                throw NSError(domain: "Trace.StartupTest", code: 1)
            }
            #endif
            let container = try TraceStoreStartup.open(configuration: configuration,
                                                       finalizeRestore: TraceRestoreMaintenance.finishOnMain)
            #if DEBUG && targetEnvironment(simulator)
            if configuration.isStoredInMemoryOnly,
               ProcessInfo.processInfo.environment["FP_EVIDENCE_FIXTURE"] == "1" {
                try LocationEvidenceFixture.seed(container: container)
            }
            #endif
            AppLanguage.syncAppleLanguages(UserDefaults.standard.string(forKey: "appLanguage")
                                           ?? AppLanguage.simplifiedChinese.rawValue)
            return container
        }
        _startup = State(initialValue: state)
        Task { @MainActor in await state.start { Self.startServices(container: $0) } }
    }

    private static func startServices(container: ModelContainer) {
        ReviewHistoryStore.configure(container: container)
        TrackPointBatchWriter.shared.configure(container: container)
        ObservationEvidenceStore.shared.configure(container: container)
        #if DEBUG
        if ProcessInfo.processInfo.environment["FP_UI_TEST"] != "1" {
            PhotoIndexSyncService.configure(container: container)
        }
        #else
        PhotoIndexSyncService.configure(container: container)
        #endif
        #if DEBUG
        StorageAuditDiagnostics.runIfRequested()
        #endif
        LocationService.shared.restoreBackgroundMonitoring()
        #if DEBUG
        if ProcessInfo.processInfo.environment["FP_SKIP_HEALTH_RESTORE"] != "1" {
            HealthKitSyncCoordinator.shared.restoreIfEnabled(container: container)
        }
        #else
        HealthKitSyncCoordinator.shared.restoreIfEnabled(container: container)
        #endif
    }

    var body: some Scene {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("LifeFootprintsApp.body")
        #endif
        WindowGroup {
            if let container = startup.container {
                Group {
                    #if DEBUG
                    #if targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["FP_LIVE_TRACK_FIXTURE"] == "1" {
                        LiveTrackFixtureView()
                    } else if ProcessInfo.processInfo.environment["FP_NATURAL_TRACK_FIXTURE"] == "1" {
                        NaturalTrackFixtureView()
                    } else {
                        normalContent(container: container)
                    }
                    #else
                    normalContent(container: container)
                    #endif
                    #else
                    if onboarded { MainTabView() } else { OnboardingView { onboarded = true } }
                    #endif
                }
                .id(appLanguage.rawValue)
                .environment(\.locale, appLanguage.locale)
                .modelContainer(container)
            } else if startup.diagnostic.isEmpty {
                StoreOpeningView()
                    .environment(\.locale, appLanguage.locale)
            } else {
                StoreStartupFailureView(diagnostic: startup.diagnostic, isRetrying: startup.isRetrying,
                                        retry: {
                    Task { await startup.retry { Self.startServices(container: $0) } }
                }, cancelPendingRestore: startup.canCancelPendingRestore ? {
                    Task { await startup.cancelPendingRestore { Self.startServices(container: $0) } }
                } : nil)
                .environment(\.locale, appLanguage.locale)
            }
        }
    }

    #if DEBUG
    @ViewBuilder private func normalContent(container: ModelContainer) -> some View {
                    #if targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["FP_UI_TEST"] == "1",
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
