import Foundation
import UIKit
import ImageIO

final class MapTileLoader: @unchecked Sendable {
    static let shared = MapTileLoader()

    private let session: URLSession
    private let memory = NSCache<NSString, NSData>()
    private let images = NSCache<NSString, UIImage>()
    private let root: URL
    private let lock = NSLock()
    private var pending: [String: [(Data?, (any Error)?) -> Void]] = [:]
    private var prefetchInFlight = 0
    private var writesSinceTrim = 0
    private let ioQueue = DispatchQueue(label: "trace.maptiles.io", qos: .userInitiated, attributes: .concurrent)
    private let trimQueue = DispatchQueue(label: "trace.maptiles.trim", qos: .utility)

    private init() {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.httpMaximumConnectionsPerHost = 10
        session = URLSession(configuration: configuration)
        memory.totalCostLimit = 48 * 1_024 * 1_024
        images.countLimit = 160
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        root = caches.appendingPathComponent("MapTiles", isDirectory: true)
        trimQueue.async { [weak self] in
            for legacy in [caches.appendingPathComponent("custom-map-tiles"),
                           caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "-")
                               .appendingPathComponent("custom-map-tiles")] {
                try? FileManager.default.removeItem(at: legacy)
            }
            self?.trim()
        }
    }

    private func fileURL(_ key: MapTileKey) -> URL {
        root.appendingPathComponent(key.cacheKey + ".tile")
    }

    private func decodable(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0 && CGImageSourceGetStatus(source) == .statusComplete
    }

    func cachedData(_ key: MapTileKey) -> Data? {
        let name = key.cacheKey as NSString
        if let hit = memory.object(forKey: name) { return hit as Data }
        let url = fileURL(key)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        memory.setObject(data as NSData, forKey: name, cost: data.count)
        if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           Date().timeIntervalSince(date) > 43_200 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    func cachedImage(_ key: MapTileKey) -> UIImage? {
        let name = key.cacheKey as NSString
        if let hit = images.object(forKey: name) { return hit }
        guard let data = cachedData(key), let image = UIImage(data: data) else { return nil }
        images.setObject(image, forKey: name)
        return image
    }

    func isCached(_ key: MapTileKey) -> Bool {
        memory.object(forKey: key.cacheKey as NSString) != nil
            || FileManager.default.fileExists(atPath: fileURL(key).path)
    }

    func load(_ key: MapTileKey, urls: [URL], completion: @escaping (Data?, (any Error)?) -> Void) {
        let name = key.cacheKey
        if let hit = memory.object(forKey: name as NSString) {
            completion(hit as Data, nil)
            return
        }
        lock.lock()
        if pending[name] != nil {
            pending[name]?.append(completion)
            lock.unlock()
            return
        }
        pending[name] = [completion]
        lock.unlock()
        ioQueue.async { [self] in
            if let data = cachedData(key) {
                finish(name, data, nil)
            } else {
                fetch(key, urls: urls[...], priority: URLSessionTask.defaultPriority)
            }
        }
    }

    func prefetch(_ key: MapTileKey, urls: [URL]) {
        lock.lock()
        guard prefetchInFlight < 6, pending[key.cacheKey] == nil else {
            lock.unlock()
            return
        }
        prefetchInFlight += 1
        lock.unlock()
        ioQueue.async { [self] in
            defer {
                lock.lock()
                prefetchInFlight -= 1
                lock.unlock()
            }
            guard !isCached(key) else { return }
            let semaphore = DispatchSemaphore(value: 0)
            load(key, urls: urls) { _, _ in semaphore.signal() }
            _ = semaphore.wait(timeout: .now() + 30)
        }
    }

    private func fetch(_ key: MapTileKey, urls: ArraySlice<URL>, priority: Float) {
        guard let url = urls.first else {
            finish(key.cacheKey, nil, URLError(.badServerResponse))
            return
        }
        let task = session.dataTask(with: URLRequest(url: url)) { [self] data, response, error in
            if let data, error == nil,
               let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode),
               decodable(data) {
                store(key, data)
                finish(key.cacheKey, data, nil)
            } else if urls.count > 1 {
                fetch(key, urls: urls.dropFirst(), priority: priority)
            } else {
                finish(key.cacheKey, nil, error ?? URLError(.badServerResponse))
            }
        }
        task.priority = priority
        task.resume()
    }

    private func store(_ key: MapTileKey, _ data: Data) {
        memory.setObject(data as NSData, forKey: key.cacheKey as NSString, cost: data.count)
        let url = fileURL(key)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        lock.lock()
        writesSinceTrim += 1
        let due = writesSinceTrim >= 200
        if due { writesSinceTrim = 0 }
        lock.unlock()
        if due { trimQueue.async { [weak self] in self?.trim() } }
    }

    private func finish(_ name: String, _ data: Data?, _ error: (any Error)?) {
        lock.lock()
        let callbacks = pending.removeValue(forKey: name) ?? []
        lock.unlock()
        for callback in callbacks { callback(data, error) }
    }

    private func trim() {
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .contentModificationDateKey, .isRegularFileKey]
        ) else { return }
        var files: [MapTileCacheFile] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            files.append(MapTileCacheFile(path: url.path,
                                          bytes: Int64(values?.totalFileAllocatedSize ?? 0),
                                          modified: values?.contentModificationDate ?? .distantPast))
        }
        for path in MapTileCachePolicy.evictions(files: files) {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}
