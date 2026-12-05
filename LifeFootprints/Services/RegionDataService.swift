import CryptoKit
import Foundation

extension Notification.Name {
    static let regionDataChanged = Notification.Name("regionDataChanged")
}

final class RegionCatalog: @unchecked Sendable {
    static let shared = RegionCatalog(root: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RegionData", isDirectory: true))

    let root: URL
    private let lock = NSLock()
    private var loaded = false
    private var state = RegionLocalState()

    init(root: URL) { self.root = root }

    private var stateURL: URL { root.appendingPathComponent("state.json") }
    private var indexURL: URL { root.appendingPathComponent("index.json") }

    func snapshot() -> RegionLocalState {
        lock.withLock {
            loadIfNeeded()
            return state
        }
    }

    func update(_ change: (inout RegionLocalState) -> Void) {
        lock.withLock {
            loadIfNeeded()
            change(&state)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
        }
    }

    func regionID(latitude: Double, longitude: Double) -> String? {
        let cities = snapshot().cities.values
        return RegionPicker.pick(latitude: latitude, longitude: longitude,
                                 boxes: cities.map { ($0.id, $0.bbox) })
    }

    func fileURL(id: String, kind: String) -> URL? {
        guard RegionIndex.isSafeID(id), RegionIndex.fileKinds.contains(kind) else { return nil }
        return root.appendingPathComponent(id, isDirectory: true).appendingPathComponent("\(kind).json")
    }

    func cachedIndex() -> RegionIndex? {
        guard let data = try? Data(contentsOf: indexURL) else { return nil }
        return RegionIndex.decode(data)
    }

    func saveIndex(_ data: Data) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: indexURL, options: .atomic)
    }

    func remove(id: String) {
        guard RegionIndex.isSafeID(id) else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        update { $0.cities[id] = nil }
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: stateURL),
           let stored = try? JSONDecoder().decode(RegionLocalState.self, from: data) {
            state = stored
        }
    }
}

final class RegionDataService: @unchecked Sendable {
    static let shared = RegionDataService()

    private let catalog: RegionCatalog
    private let queue = DispatchQueue(label: "Trace.region-data", qos: .utility)
    private let session: URLSession
    private var busy = false
    private var lastAttempt: TimeInterval?

    init(catalog: RegionCatalog = .shared) {
        self.catalog = catalog
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func noteLocation(latitude: Double, longitude: Double, force: Bool) {
        guard GeoMath.isValid(latitude: latitude, longitude: longitude) else { return }
        let now = Date().timeIntervalSince1970
        if !force, catalog.regionID(latitude: latitude, longitude: longitude) != nil { return }
        queue.async { [self] in
            guard !busy, RegionSchedule.mayAttempt(lastAttempt: lastAttempt, now: now) else { return }
            busy = true
            lastAttempt = now
            run(location: (latitude, longitude), refreshExisting: force) { [self] _ in
                queue.async { self.busy = false }
            }
        }
    }

    func checkForUpdates(latitude: Double?, longitude: Double?, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard !busy else { completion(false); return }
            busy = true
            let location = latitude.flatMap { lat in longitude.map { (lat, $0) } }
            run(location: location, refreshExisting: true, forceIndex: true) { [self] ok in
                queue.async { self.busy = false }
                completion(ok)
            }
        }
    }

    private func run(location: (Double, Double)?, refreshExisting: Bool, forceIndex: Bool = false,
                     completion: @escaping @Sendable (Bool) -> Void) {
        let now = Date().timeIntervalSince1970
        let stale = forceIndex || RegionSchedule.indexIsStale(fetchedAt: catalog.snapshot().indexFetchedAt, now: now)
        if !stale, let index = catalog.cachedIndex() {
            sync(index: index, location: location, refreshExisting: refreshExisting, completion: completion)
            return
        }
        fetch(path: "index.json", validate: { RegionIndex.decode($0) != nil }) { [self] data in
            queue.async { [self] in
                if let data, let index = RegionIndex.decode(data) {
                    catalog.saveIndex(data)
                    catalog.update { $0.indexFetchedAt = Date().timeIntervalSince1970 }
                    sync(index: index, location: location, refreshExisting: refreshExisting, completion: completion)
                } else if let index = catalog.cachedIndex() {
                    sync(index: index, location: location, refreshExisting: refreshExisting, completion: completion)
                } else {
                    completion(false)
                }
            }
        }
    }

    private func sync(index: RegionIndex, location: (Double, Double)?, refreshExisting: Bool,
                      completion: @escaping @Sendable (Bool) -> Void) {
        var wanted: [RegionCity] = []
        if let location, let city = RegionPicker.pick(latitude: location.0, longitude: location.1, in: index) {
            wanted.append(city)
        }
        if refreshExisting {
            for id in catalog.snapshot().cities.keys.sorted() where !wanted.contains(where: { $0.id == id }) {
                if let city = index.cities.first(where: { $0.id == id }) { wanted.append(city) }
            }
        }
        download(cities: wanted[...], changed: false, allOK: true, completion: completion)
    }

    private func download(cities: ArraySlice<RegionCity>, changed: Bool, allOK: Bool,
                          completion: @escaping @Sendable (Bool) -> Void) {
        guard let city = cities.first else {
            if changed {
                DispatchQueue.main.async {
                    RegionAssets.shared.reset()
                    NotificationCenter.default.post(name: .regionDataChanged, object: nil)
                }
            }
            completion(allOK)
            return
        }
        let local = catalog.snapshot().cities[city.id]
        let pending = RegionSync.pendingKinds(for: city, local: local) { [catalog] kind in
            catalog.fileURL(id: city.id, kind: kind).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
        guard !pending.isEmpty else {
            download(cities: cities.dropFirst(), changed: changed, allOK: allOK, completion: completion)
            return
        }
        fetchFiles(city: city, kinds: pending[...], received: [:]) { [self] received in
            queue.async { [self] in
                guard let received else {
                    download(cities: cities.dropFirst(), changed: changed, allOK: false, completion: completion)
                    return
                }
                store(city: city, files: received, previous: local)
                download(cities: cities.dropFirst(), changed: true, allOK: allOK, completion: completion)
            }
        }
    }

    private func fetchFiles(city: RegionCity, kinds: ArraySlice<String>, received: [String: Data],
                            completion: @escaping @Sendable ([String: Data]?) -> Void) {
        guard let kind = kinds.first, let path = city.files[kind], let expected = city.sha256[kind] else {
            completion(received)
            return
        }
        fetch(path: path, validate: { RegionSync.matches(expected: expected, actual: Self.sha256($0)) }) { [self] data in
            guard let data else { completion(nil); return }
            var next = received
            next[kind] = data
            fetchFiles(city: city, kinds: kinds.dropFirst(), received: next, completion: completion)
        }
    }

    private func store(city: RegionCity, files: [String: Data], previous: RegionLocalCity?) {
        var sha = previous?.sha256 ?? [:]
        var bytes = previous?.bytes ?? [:]
        for (kind, data) in files {
            guard let url = catalog.fileURL(id: city.id, kind: kind) else { continue }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? data.write(to: url, options: .atomic)) != nil else { continue }
            sha[kind] = Self.sha256(data)
            bytes[kind] = data.count
        }
        for kind in sha.keys where city.files[kind] == nil {
            if let url = catalog.fileURL(id: city.id, kind: kind) { try? FileManager.default.removeItem(at: url) }
            sha[kind] = nil
            bytes[kind] = nil
        }
        let entry = RegionLocalCity(id: city.id, name: city.name, nameEn: city.nameEn, bbox: city.bbox,
                                    updated: Date().timeIntervalSince1970, sha256: sha, bytes: bytes)
        catalog.update { $0.cities[city.id] = entry }
    }

    private func fetch(path: String, validate: @escaping @Sendable (Data) -> Bool,
                       completion: @escaping @Sendable (Data?) -> Void) {
        attempt(urls: RegionMirrors.urls(path: path)[...], validate: validate, completion: completion)
    }

    private func attempt(urls: ArraySlice<URL>, validate: @escaping @Sendable (Data) -> Bool,
                         completion: @escaping @Sendable (Data?) -> Void) {
        guard let url = urls.first else { completion(nil); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: request) { [self] data, response, _ in
            if let data, (response as? HTTPURLResponse)?.statusCode == 200, validate(data) {
                completion(data)
            } else {
                attempt(urls: urls.dropFirst(), validate: validate, completion: completion)
            }
        }.resume()
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
