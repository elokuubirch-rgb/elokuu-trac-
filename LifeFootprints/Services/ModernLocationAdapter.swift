import CoreLocation
import Foundation

/// Opt-in alternate stream. The owner stops its legacy standard stream before
/// starting this adapter. Both paths feed the same durable recording pipeline.
@MainActor final class ModernLocationAdapter {
    typealias StreamFactory = @Sendable () -> AsyncThrowingStream<CLLocation, Error>
    typealias SessionFactory = @MainActor () -> (@MainActor () -> Void)
    typealias DiagnosticObserver = @Sendable (String, [String: Bool]) -> Void
    private let streamFactory: StreamFactory?
    private let sessionFactory: SessionFactory?
    private var diagnosticObserver: DiagnosticObserver?
    private var endSession: (@MainActor () -> Void)?
    private var task: Task<Void, Never>?
    private var generation = 0
    private(set) var active = false

    init(streamFactory: StreamFactory? = nil, sessionFactory: SessionFactory? = nil) {
        self.streamFactory = streamFactory; self.sessionFactory = sessionFactory
    }

    func reconcile(enabled: Bool, authorized: Bool,
                   onLocation: @escaping @MainActor (CLLocation) -> Void = { _ in },
                   onFailure: @escaping @MainActor (Error) -> Void = { _ in },
                   onDiagnostic: @escaping DiagnosticObserver = { _, _ in }) {
        guard enabled, authorized else { stop(); return }
        guard !active else { return }
        generation += 1
        let token = generation
        diagnosticObserver = onDiagnostic
        endSession = sessionFactory?() ?? Self.systemSession(onDiagnostic: onDiagnostic)
        let stream = streamFactory?() ?? Self.systemUpdates(onDiagnostic: onDiagnostic)
        active = true
        onDiagnostic("modernLifecycle", ["active": true])
        task = Task { [weak self] in
            do {
                for try await location in stream {
                    guard !Task.isCancelled, self?.generation == token else { return }
                    onLocation(location)
                }
                throw StreamFailure.ended
            } catch {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.stop(); onFailure(error)
            }
        }
    }

    func stop() {
        generation += 1; task?.cancel(); task = nil
        endSession?(); endSession = nil; active = false
        diagnosticObserver?("modernLifecycle", ["active": false])
        diagnosticObserver = nil
    }

    private enum StreamFailure: Error { case ended }

    nonisolated private static func systemUpdates(onDiagnostic: @escaping DiagnosticObserver) -> AsyncThrowingStream<CLLocation, Error> {
        AsyncThrowingStream { continuation in
            let producer = Task {
                do {
                    var previousFlags: [String: Bool]?
                    for try await update in CLLocationUpdate.liveUpdates() {
                        guard !Task.isCancelled else { break }
                        if #available(iOS 18.0, *) {
                            let flags = ["stationary": update.stationary,
                                "hasLocation": update.location != nil,
                                "locationUnavailable": update.locationUnavailable,
                                "accuracyLimited": update.accuracyLimited,
                                "authorizationDenied": update.authorizationDenied,
                                "authorizationDeniedGlobally": update.authorizationDeniedGlobally,
                                "authorizationRestricted": update.authorizationRestricted,
                                "insufficientlyInUse": update.insufficientlyInUse,
                                "serviceSessionRequired": update.serviceSessionRequired,
                                "authorizationRequestInProgress": update.authorizationRequestInProgress]
                            if flags != previousFlags {
                                onDiagnostic("modernUpdateState", flags); previousFlags = flags
                            }
                        }
                        if let location = update.location { continuation.yield(location) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    private static func systemSession(onDiagnostic: @escaping DiagnosticObserver) -> (@MainActor () -> Void) {
        RecordingLocationSession.systemSession(onDiagnostic: onDiagnostic)
    }
}
