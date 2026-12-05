import Foundation

final class TrafficSignalStore: @unchecked Sendable {
    static let shared = TrafficSignalStore()

    private let lock = NSLock()
    private var loaded = false
    private var value: TrafficSignalIndex?

    func current() -> TrafficSignalIndex? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            loaded = true
            if let url = Bundle.main.url(forResource: "signals-shenzhen", withExtension: "json"),
               let data = try? Data(contentsOf: url) {
                value = TrafficSignalIndex(data: data)
            }
        }
        return value
    }
}

final class TunnelNetworkStore: @unchecked Sendable {
    static let shared = TunnelNetworkStore()

    private let lock = NSLock()
    private var loaded = false
    private var value: TunnelNetwork?

    func current() -> TunnelNetwork? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            loaded = true
            if let url = Bundle.main.url(forResource: "tunnels-shenzhen", withExtension: "json"),
               let data = try? Data(contentsOf: url) {
                value = TunnelNetwork(data: data)
            }
        }
        return value
    }
}
