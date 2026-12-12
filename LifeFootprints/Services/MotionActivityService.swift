import CoreMotion
import Foundation
import Observation
import UIKit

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

enum MotionPermissionState: Sendable {
    case allowed, denied, notAsked

    static var current: MotionPermissionState {
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
    }
}

@MainActor
@Observable
final class MotionPermissionPrompt {
    static let shared = MotionPermissionPrompt()
    static let deferredKey = "motionPermissionDeferred"

    var isPresenting = false
    private(set) var statusVersion = 0

    var isDeferred: Bool { UserDefaults.standard.bool(forKey: Self.deferredKey) }

    func present() { isPresenting = true }

    func postpone() {
        UserDefaults.standard.set(true, forKey: Self.deferredKey)
        isPresenting = false
    }

    func proceed() {
        UserDefaults.standard.set(false, forKey: Self.deferredKey)
        isPresenting = false
        MotionActivityService.shared.requestSystemPermission()
    }

    func statusChanged() { statusVersion += 1 }

    func openFromSettings() {
        switch MotionPermissionState.current {
        case .notAsked:
            present()
        case .denied:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        case .allowed:
            break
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
    private var lastRecordingEnabled = false
    private var lastAppIsActive = false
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
        lastRecordingEnabled = recordingEnabled
        lastAppIsActive = appIsActive
        switch CMMotionActivityManager.authorizationStatus() {
        case .notDetermined:
            guard recordingEnabled, appIsActive, !permissionRequested else { return }
            let prompt = MotionPermissionPrompt.shared
            if !prompt.isDeferred, !prompt.isPresenting { prompt.present() }
        case .authorized:
            if recordingEnabled { startLiveUpdates() } else { stopLiveUpdates() }
        default:
            stopLiveUpdates()
        }
    }

    func requestSystemPermission() {
        guard CMMotionActivityManager.isActivityAvailable(), !permissionRequested else { return }
        permissionRequested = true
        let now = Date()
        manager.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                MotionPermissionPrompt.shared.statusChanged()
                self.reconcile(recordingEnabled: self.lastRecordingEnabled, appIsActive: self.lastAppIsActive)
            }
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
