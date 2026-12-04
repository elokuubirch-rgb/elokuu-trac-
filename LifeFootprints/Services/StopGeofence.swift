import CoreLocation
import Foundation

@MainActor
protocol StopGeofenceMonitoring: AnyObject {
    var onExit: (@MainActor () -> Void)? { get set }
    func start()
    func arm(latitude: Double, longitude: Double, radius: Double) async -> Bool
    func disarm() async
}

@MainActor
final class SystemStopGeofence: NSObject, StopGeofenceMonitoring, @preconcurrency CLLocationManagerDelegate {
    static let identifier = "trace.stop"
    private static let duplicateWindow: TimeInterval = 5
    var onExit: (@MainActor () -> Void)?
    private let manager = CLLocationManager()
    private var lastExitAt: Date?

    override init() {
        super.init()
        manager.delegate = self
    }

    var isArmed: Bool {
        manager.monitoredRegions.contains { $0.identifier == Self.identifier }
    }

    func start() {
        for region in manager.monitoredRegions where region.identifier != Self.identifier
            && region.identifier.hasPrefix("trace.") {
            manager.stopMonitoring(for: region)
        }
    }

    func arm(latitude: Double, longitude: Double, radius: Double) async -> Bool {
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return false }
        let center = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        guard CLLocationCoordinate2DIsValid(center) else { return false }
        let region = CLCircularRegion(center: center,
                                      radius: min(radius, manager.maximumRegionMonitoringDistance),
                                      identifier: Self.identifier)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        lastExitAt = nil
        manager.startMonitoring(for: region)
        return true
    }

    func disarm() async {
        for region in manager.monitoredRegions where region.identifier == Self.identifier {
            manager.stopMonitoring(for: region)
        }
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        guard region.identifier == Self.identifier else { return }
        let now = Date()
        if let last = lastExitAt, now.timeIntervalSince(last) < Self.duplicateWindow { return }
        lastExitAt = now
        onExit?()
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?,
                         withError error: Error) {
        guard region?.identifier == Self.identifier else { return }
        appLog.warning("[Loc.Sleep] 停留圈监视失败，改为保持记录: \((error as NSError).code)")
        onExit?()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
