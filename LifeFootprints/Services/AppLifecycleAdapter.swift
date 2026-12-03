import UIKit

/// Restore recording independently of any window or map appearing.
@MainActor
final class AppLifecycleAdapter: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions:
                        [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RecordingServices.coordinator?.recordEvent(.launch)
        RecordingDiagnostics.shared.record("launch", flags: ["locationLaunch": launchOptions?[.location] != nil,
            "appIsActive": application.applicationState == .active])
        LocationService.shared.restoreBackgroundMonitoring(
            appIsActive: application.applicationState == .active)
        appLog.info("[Recording] launch locationEvent=\(launchOptions?[.location] != nil)")
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        RecordingDiagnostics.shared.record("applicationBackground")
        LocationService.shared.setAppActive(false)
        releaseRebuildableCaches()
        SnapshotCache.reset()
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        RecordingDiagnostics.shared.record("applicationActive")
        LocationService.shared.setAppActive(true)
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        releaseRebuildableCaches()
        URLCache.shared.removeAllCachedResponses()
    }

    private func releaseRebuildableCaches() {
        TrajectoryResolutionCache.shared.invalidate()
    }
}
