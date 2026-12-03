import Foundation
import UIKit

@Observable @MainActor
final class RecordingHealthStore {
    static let shared = RecordingHealthStore()
    private(set) var snapshot = RecordingHealthSnapshot()
    private(set) var modelError: String?
    private(set) var sleepWake = SleepWakeDiagnostics()
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        snapshot.lastReceiptAt = defaults.object(forKey: "recordingLastReceipt") as? Date
        snapshot.lastSavedAt = defaults.object(forKey: "recordingLastSave") as? Date
    }
    func apply(_ value: RecordingHealthSnapshot) {
        var next = value
        next.lastReceiptAt = value.lastReceiptAt ?? snapshot.lastReceiptAt
        next.lastSavedAt = value.lastSavedAt ?? snapshot.lastSavedAt
        if next.storageIssue != nil, !UIApplication.shared.isProtectedDataAvailable {
            next.storageIssue = .protectedData
        }
        if next.lastReceiptAt != snapshot.lastReceiptAt { defaults.set(next.lastReceiptAt, forKey: "recordingLastReceipt") }
        if next.lastSavedAt != snapshot.lastSavedAt { defaults.set(next.lastSavedAt, forKey: "recordingLastSave") }
        snapshot = next
    }
    func applySleepWake(_ value: SleepWakeDiagnostics) { sleepWake = value }
    func setModelError(_ error: String?) { modelError = error }
    func reset() {
        snapshot = .init(); modelError = nil; sleepWake = .init()
        defaults.removeObject(forKey: "recordingLastReceipt")
        defaults.removeObject(forKey: "recordingLastSave")
    }
}
