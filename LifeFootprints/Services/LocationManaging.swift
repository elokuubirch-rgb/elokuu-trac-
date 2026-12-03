import CoreLocation

/// System adapter boundary; only one manager owns continuous standard updates.
@MainActor
protocol LocationManaging: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    var accuracyAuthorization: CLAccuracyAuthorization { get }
    var locationServicesAvailable: Bool { get }
    var desiredAccuracy: CLLocationAccuracy { get set }
    var distanceFilter: CLLocationDistance { get set }
    var activityType: CLActivityType { get set }
    var pausesLocationUpdatesAutomatically: Bool { get set }
    var allowsBackgroundLocationUpdates: Bool { get set }
    var showsBackgroundLocationIndicator: Bool { get set }
    func startUpdatingLocation()
    func stopUpdatingLocation()
    func startMonitoringVisits()
    func stopMonitoringVisits()
    func startMonitoringSignificantLocationChanges()
    func stopMonitoringSignificantLocationChanges()
    func requestWhenInUseAuthorization()
    func requestAlwaysAuthorization()
}

extension CLLocationManager: LocationManaging {
    // CoreLocation reports .denied when system location services are disabled
    // (CLLocationManager.h). Avoid a synchronous locationServicesEnabled IPC on
    // the main thread during every app/scene transition.
    var locationServicesAvailable: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }
}
