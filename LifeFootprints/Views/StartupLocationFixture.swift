#if DEBUG && targetEnvironment(simulator)
import CoreLocation

/// Synthetic current-position delivery on an empty isolated store, with no GPS
/// or user history involved. Excluded from every device Release build.
@MainActor enum StartupLocationFixture {
    private static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["FP_UI_TEST"] == "1" && env["FP_ISOLATED_REVIEW_STORE"] == "1"
            && env["FP_DELAYED_LOCATION_FIXTURE"] == "1"
    }
    static func makeService() -> LocationService? {
        guard enabled else { return nil }
        let manager = FixtureManager()
        if ProcessInfo.processInfo.environment["FP_LOCATION_FIXTURE_MODE"] == "denied" {
            manager.authorizationStatus = .denied
        }
        return LocationService(manager: manager, writer: TrackPointBatchWriter(), appIsActive: true,
            currentLocationTimeout: ProcessInfo.processInfo.environment["FP_LOCATION_FIXTURE_MODE"] == "timeout" ? 1 : 20)
    }
    static func deliverIfRequested() {
        guard enabled, ProcessInfo.processInfo.environment["FP_LOCATION_FIXTURE_MODE"] == nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            let fix = CLLocation(coordinate: .init(latitude: 31.23, longitude: 121.47), altitude: 0,
                horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
            LocationService.shared.locationManager(CLLocationManager(), didUpdateLocations: [fix])
        }
    }
    private final class FixtureManager: LocationManaging {
        weak var delegate: CLLocationManagerDelegate?
        var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
        var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
        var locationServicesAvailable = true
        var desiredAccuracy: CLLocationAccuracy = 0
        var distanceFilter: CLLocationDistance = 0
        var activityType: CLActivityType = .other
        var pausesLocationUpdatesAutomatically = true
        var allowsBackgroundLocationUpdates = false
        var showsBackgroundLocationIndicator = false
        func startUpdatingLocation() {}
        func stopUpdatingLocation() {}
        func startMonitoringVisits() {}
        func stopMonitoringVisits() {}
        func startMonitoringSignificantLocationChanges() {}
        func stopMonitoringSignificantLocationChanges() {}
        func requestWhenInUseAuthorization() {}
        func requestAlwaysAuthorization() {}
    }
}
#endif
