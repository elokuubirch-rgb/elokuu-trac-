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
final class SystemStopGeofence: StopGeofenceMonitoring {
    private static let monitorName = "TraceStopGeofence"
    private static let identifier = "stop"
    var onExit: (@MainActor () -> Void)?
    private let monitorTask = Task { await CLMonitor(SystemStopGeofence.monitorName) }
    private var consumer: Task<Void, Never>?

    func start() {
        guard consumer == nil else { return }
        let monitorTask = monitorTask
        consumer = Task { [weak self] in
            let monitor = await monitorTask.value
            do {
                for try await event in await monitor.events {
                    guard event.identifier == Self.identifier, event.state == .unsatisfied else { continue }
                    self?.onExit?()
                }
            } catch {
                appLog.warning("[Loc.Sleep] 地理围栏事件流结束: \((error as NSError).code)")
            }
            self?.consumer = nil
        }
    }

    func arm(latitude: Double, longitude: Double, radius: Double) async -> Bool {
        let monitor = await monitorTask.value
        await monitor.remove(Self.identifier)
        let condition = CLMonitor.CircularGeographicCondition(
            center: .init(latitude: latitude, longitude: longitude), radius: radius)
        await monitor.add(condition, identifier: Self.identifier, assuming: .satisfied)
        start()
        return true
    }

    func disarm() async {
        let monitor = await monitorTask.value
        await monitor.remove(Self.identifier)
    }
}
