import CoreMotion
import Foundation

final class MotionIntervalStore: @unchecked Sendable {
    static let shared = MotionIntervalStore(url: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Recording/motion-intervals-v1.json"))

    private let url: URL
    private let lock = NSLock()
    private var loaded = false
    private var values: [MotionActivityInterval] = []

    init(url: URL) { self.url = url }

    func intervals() -> [MotionActivityInterval] {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return values
    }

    func replace(from start: TimeInterval, with fresh: [MotionActivityInterval], now: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        values = MotionActivityReducer.replacing(values, with: fresh, from: start, now: now)
        guard let data = try? JSONEncoder().encode(values) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([MotionActivityInterval].self, from: data) {
            values = stored
        }
    }
}

@MainActor
final class MotionActivityService {
    static let shared = MotionActivityService()

    private let manager = CMMotionActivityManager()
    private let store: MotionIntervalStore
    private var liveUpdates = false
    private var permissionRequested = false
    private(set) var currentKind: MotionActivityKind = .unknown
    private(set) var currentConfidence = 0
    var onChange: ((MotionActivityKind) -> Void)?

    init(store: MotionIntervalStore = .shared) {
        self.store = store
    }

    private var authorized: Bool {
        CMMotionActivityManager.isActivityAvailable() && CMMotionActivityManager.authorizationStatus() == .authorized
    }

    func reconcile(recordingEnabled: Bool, appIsActive: Bool) {
        guard CMMotionActivityManager.isActivityAvailable() else { return }
        switch CMMotionActivityManager.authorizationStatus() {
        case .notDetermined:
            guard recordingEnabled, appIsActive, !permissionRequested else { return }
            permissionRequested = true
            let now = Date()
            manager.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.reconcile(recordingEnabled: recordingEnabled, appIsActive: appIsActive) }
            }
        case .authorized:
            if recordingEnabled { startLiveUpdates() } else { stopLiveUpdates() }
        default:
            stopLiveUpdates()
        }
    }

    func intervals(now: TimeInterval) -> [MotionActivityInterval] {
        var values = store.intervals()
        if authorized, currentConfidence >= MotionActivityReducer.minimumConfidence,
           let last = values.last, last.kind == currentKind, last.end < now {
            values[values.count - 1].end = now
        }
        return values
    }

    func refresh(from start: Date? = nil) {
        guard authorized else { return }
        let now = Date()
        let oldest = now.addingTimeInterval(-MotionActivityReducer.retention + 3600)
        let from = max(oldest, start ?? store.intervals().last.map { Date(timeIntervalSince1970: $0.end - 600) } ?? oldest)
        guard from < now else { return }
        let store = store
        manager.queryActivityStarting(from: from, to: now, to: .main) { activities, _ in
            guard let activities else { return }
            let samples = activities.map {
                MotionActivitySample(time: $0.startDate.timeIntervalSince1970, kind: Self.kind(of: $0),
                                     confidence: $0.confidence.rawValue)
            }
            let fresh = MotionActivityReducer.reduce(samples, until: now.timeIntervalSince1970)
            store.replace(from: from.timeIntervalSince1970, with: fresh, now: now.timeIntervalSince1970)
        }
    }

    private func startLiveUpdates() {
        guard !liveUpdates else { return }
        liveUpdates = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let kind = Self.kind(of: activity)
            let confidence = activity.confidence.rawValue
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentConfidence = confidence
                let changed = kind != self.currentKind
                self.currentKind = kind
                self.refresh(from: Date().addingTimeInterval(-1800))
                if changed { self.onChange?(kind) }
            }
        }
    }

    private func stopLiveUpdates() {
        guard liveUpdates else { return }
        liveUpdates = false
        manager.stopActivityUpdates()
        currentKind = .unknown
        currentConfidence = 0
    }

    nonisolated private static func kind(of activity: CMMotionActivity) -> MotionActivityKind {
        if activity.automotive { return .automotive }
        if activity.cycling { return .cycling }
        if activity.running { return .running }
        if activity.walking { return .walking }
        if activity.stationary { return .stationary }
        return .unknown
    }
}
