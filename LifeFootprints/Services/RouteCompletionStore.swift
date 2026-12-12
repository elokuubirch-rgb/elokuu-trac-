import Foundation
import Observation

@MainActor
@Observable
final class RouteCompletionStore {
    static let shared = RouteCompletionStore(
        url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recording/hidden-connectors-v1.json"),
        defaults: .standard)
    static let enabledKey = "routeCompletionEnabled"

    @ObservationIgnored private let url: URL
    @ObservationIgnored private let defaults: UserDefaults
    private var list = HiddenConnectorList()
    private(set) var version = 0

    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.enabledKey)
            version += 1
        }
    }

    init(url: URL, defaults: UserDefaults) {
        self.url = url
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode(HiddenConnectorList.self, from: data) {
            list = stored
        }
    }

    var hiddenCount: Int { list.keys.count }

    var settings: RouteCompletionSettings {
        RouteCompletionSettings(enabled: enabled, hidden: list.set)
    }

    func hide(_ key: ConnectorGapKey) {
        list.hide(key)
        save()
    }

    func restoreAll() {
        list.removeAll()
        save()
    }

    private func save() {
        version += 1
        let snapshot = list
        let url = url
        DispatchQueue.global(qos: .utility).async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
