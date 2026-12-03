import Foundation

struct LocationDiagnosticsSnapshot: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let updatedAt: Date
    let lastCallbackAt: Date?
    let backgroundEnabled: Bool
    let standardUpdatesActive: Bool
    let systemLocationPaused: Bool
    let trackingState: String
    let metrics: LocationPipelineMetrics
    // Optional additions keep existing v1 snapshots readable.
    var authorizationRaw: Int? = nil
    var appIsActive: Bool? = nil
    var allowsBackgroundLocationUpdates: Bool? = nil
    var pausesLocationUpdatesAutomatically: Bool? = nil
}

/// Coordinate-free diagnostics used to distinguish missing callbacks from
/// filtering and persistence problems after a real background recording run.
final class LocationDiagnosticsStore: @unchecked Sendable {
    static let shared = LocationDiagnosticsStore(url: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("location-diagnostics-v1.plist"))

    private let url: URL
    private let lock = NSLock()

    init(url: URL) { self.url = url }

    func save(_ snapshot: LocationDiagnosticsSnapshot) {
        lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try PropertyListEncoder().encode(snapshot)
                try data.write(to: url, options: [
                    .atomic, .completeFileProtectionUntilFirstUserAuthentication
                ])
            } catch {
                appLog.error("[Loc.Diagnostics] 保存失败: \(error.localizedDescription)")
            }
        }
    }

    func load() -> LocationDiagnosticsSnapshot? {
        lock.withLock {
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? PropertyListDecoder().decode(
                    LocationDiagnosticsSnapshot.self, from: data),
                  snapshot.schemaVersion == 1 else { return nil }
            return snapshot
        }
    }
}
