import Foundation

final class RegionalStore<Value>: @unchecked Sendable {
    private let kind: String
    private let bundledName: String
    private let parse: @Sendable (Data) -> Value?
    private let catalog: RegionCatalog
    private let lock = NSLock()
    private var bundledLoaded = false
    private var bundled: Value?
    private var regions: [String: Value] = [:]
    private var loading: Set<String> = []

    init(kind: String, bundledName: String, catalog: RegionCatalog = .shared,
         parse: @escaping @Sendable (Data) -> Value?) {
        self.kind = kind
        self.bundledName = bundledName
        self.catalog = catalog
        self.parse = parse
    }

    func value(latitude: Double, longitude: Double, waitForRegion: Bool = true) -> Value? {
        guard let id = catalog.regionID(latitude: latitude, longitude: longitude),
              let url = catalog.fileURL(id: id, kind: kind) else { return bundledValue() }
        if let cached = lock.withLock({ regions[id] }) { return cached }
        if waitForRegion {
            if let loaded = load(id: id, url: url) { return loaded }
            return bundledValue()
        }
        let shouldLoad = lock.withLock { loading.insert(id).inserted }
        if shouldLoad {
            DispatchQueue.global(qos: .utility).async { [self] in
                _ = load(id: id, url: url)
                lock.withLock { _ = loading.remove(id) }
            }
        }
        return bundledValue()
    }

    func reset() {
        lock.withLock { regions = [:] }
    }

    private func load(id: String, url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url), let parsed = parse(data) else { return nil }
        lock.withLock { regions[id] = parsed }
        return parsed
    }

    private func bundledValue() -> Value? {
        lock.withLock {
            if !bundledLoaded {
                bundledLoaded = true
                if let url = Bundle.main.url(forResource: bundledName, withExtension: "json"),
                   let data = try? Data(contentsOf: url) {
                    bundled = parse(data)
                }
            }
            return bundled
        }
    }
}

enum RegionAssets {
    static let shared = RegionAssetsHandle()
}

final class RegionAssetsHandle: @unchecked Sendable {
    let metro = RegionalStore<MetroNetwork>(kind: "metro", bundledName: "metro-shenzhen") { MetroNetwork(data: $0) }
    let tunnels = RegionalStore<TunnelNetwork>(kind: "tunnels", bundledName: "tunnels-shenzhen") { TunnelNetwork(data: $0) }
    let signals = RegionalStore<TrafficSignalIndex>(kind: "signals", bundledName: "signals-shenzhen") { TrafficSignalIndex(data: $0) }

    func reset() {
        metro.reset()
        tunnels.reset()
        signals.reset()
        MetroGapEstimator.clearCache()
    }
}
