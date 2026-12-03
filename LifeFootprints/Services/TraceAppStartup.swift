import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class TraceAppStartup {
    private(set) var container: ModelContainer?
    private(set) var diagnostic = ""
    private(set) var isRetrying = false
    @ObservationIgnored private let openStore: () throws -> ModelContainer
    @ObservationIgnored private let pendingRestore: () -> Bool
    @ObservationIgnored private let cancelRestore: () throws -> Void

    var canCancelPendingRestore: Bool { container == nil && pendingRestore() }

    init(pendingRestore: @escaping () -> Bool = { false },
         cancelRestore: @escaping () throws -> Void = {},
         openStore: @escaping () throws -> ModelContainer) {
        self.openStore = openStore
        self.pendingRestore = pendingRestore
        self.cancelRestore = cancelRestore
        attempt()
    }

    func cancelPendingRestore(didOpen: (ModelContainer) -> Void) async {
        guard canCancelPendingRestore, !isRetrying else { return }
        do { try cancelRestore() }
        catch {
            let failure = error as NSError
            diagnostic = "Trace restore cancellation\nDomain: \(failure.domain)\nCode: \(failure.code)"
            return
        }
        await retry(didOpen: didOpen)
    }

    func retry(didOpen: (ModelContainer) -> Void) async {
        guard container == nil, !isRetrying else { return }
        isRetrying = true
        defer { isRetrying = false }
        await Task.yield()
        guard !Task.isCancelled else { return }
        attempt()
        if let container { didOpen(container) }
    }

    private func attempt() {
        do {
            container = try openStore()
            diagnostic = ""
        } catch {
            // Share only error identity, never a localized error containing a personal path.
            let failure = error as NSError
            diagnostic = "Trace startup\nDomain: \(failure.domain)\nCode: \(failure.code)"
        }
    }
}
