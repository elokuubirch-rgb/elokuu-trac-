import CoreLocation
import Foundation

/// Recording intent retains Always authorization independently of the receiver,
/// map lifetime, sampling bursts, and stream error recovery. Automatic recording
/// does not create the visible CLBackgroundActivitySession.
@MainActor final class RecordingLocationSession {
    typealias DiagnosticObserver = @Sendable (String, [String: Bool]) -> Void
    typealias Factory = @MainActor (@escaping DiagnosticObserver) -> (@MainActor () -> Void)
    static let restorationKey = "recordingLocationSessionEstablishedV1"

    private let defaults: UserDefaults
    private let factory: Factory
    private let observer: DiagnosticObserver
    private var endSession: (@MainActor () -> Void)?
    private(set) var active = false
    private(set) var awaitingForeground = false
    var authorizationSessionActive: Bool {
        if #available(iOS 18.0, *) { return active }
        return false
    }

    init(defaults: UserDefaults, diagnostics: RecordingDiagnostics? = nil,
         factory: Factory? = nil) {
        self.defaults = defaults
        self.factory = factory ?? Self.systemSession
        observer = { [weak diagnostics] scope, flags in
            diagnostics?.record("sessionDiagnostic", flags: flags, labels: ["scope": scope])
        }
    }

    func reconcile(recordingEnabled: Bool, authorized: Bool, appIsActive: Bool) {
        guard recordingEnabled, authorized else { stop(); return }
        guard !active else { return }
        // Establish an Always service session in the foreground; on background
        // launch rejoin the established authorization goal. A persisted flag is intent,
        // not proof that the system still retains that session.
        guard appIsActive || defaults.bool(forKey: Self.restorationKey) else {
            if !awaitingForeground {
                observer("recordingSessionLifecycle", ["active": false, "awaitingForeground": true])
            }
            awaitingForeground = true
            return
        }
        let restoring = !appIsActive
        endSession = factory(observer)
        active = true
        awaitingForeground = false
        defaults.set(true, forKey: Self.restorationKey)
        observer("recordingSessionLifecycle", ["active": true, "restoring": restoring])
    }

    func stop() {
        let wasActive = active
        let ending = endSession
        endSession = nil
        active = false
        awaitingForeground = false
        defaults.removeObject(forKey: Self.restorationKey)
        ending?()
        if wasActive { observer("recordingSessionLifecycle", ["active": false]) }
    }

    static func systemSession(onDiagnostic: @escaping DiagnosticObserver) -> (@MainActor () -> Void) {
        if #available(iOS 18.0, *) {
            let authorization = CLServiceSession(authorization: .always)
            let authorizationTask = Task {
                do {
                    for try await diagnostic in authorization.diagnostics {
                        guard !Task.isCancelled else { return }
                        onDiagnostic("authorizationSession", [
                            "authorizationDenied": diagnostic.authorizationDenied,
                            "authorizationDeniedGlobally": diagnostic.authorizationDeniedGlobally,
                            "authorizationRestricted": diagnostic.authorizationRestricted,
                            "insufficientlyInUse": diagnostic.insufficientlyInUse,
                            "serviceSessionRequired": diagnostic.serviceSessionRequired,
                            "fullAccuracyDenied": diagnostic.fullAccuracyDenied,
                            "alwaysAuthorizationDenied": diagnostic.alwaysAuthorizationDenied,
                            "authorizationRequestInProgress": diagnostic.authorizationRequestInProgress])
                    }
                } catch { if !Task.isCancelled { onDiagnostic("authorizationDiagnosticsEnded", [:]) } }
            }
            return {
                authorizationTask.cancel()
                authorization.invalidate()
            }
        }
        // iOS 17 uses the Always-authorized CLLocationManager background path.
        return {}
    }
}
