import Foundation
import Observation
import SwiftData

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

@MainActor
@Observable
final class TraceAppStartup {
    private(set) var container: ModelContainer?
    private(set) var diagnostic = ""
    private(set) var isRetrying = false
    @ObservationIgnored private let openStore: @Sendable () throws -> ModelContainer
    @ObservationIgnored private let pendingRestore: () -> Bool
    @ObservationIgnored private let cancelRestore: () throws -> Void

    var canCancelPendingRestore: Bool { container == nil && pendingRestore() }

    init(pendingRestore: @escaping () -> Bool = { false },
         cancelRestore: @escaping () throws -> Void = {},
         deferStart: Bool = false,
         openStore: @escaping @Sendable () throws -> ModelContainer) {
        self.openStore = openStore
        self.pendingRestore = pendingRestore
        self.cancelRestore = cancelRestore
        if !deferStart { attempt() }
    }

    func start(didOpen: (ModelContainer) -> Void) async {
        guard container == nil, !isRetrying else { return }
        isRetrying = true
        defer { isRetrying = false }
        var result = await openOffMain()
        if case .failure = result { result = await openOffMain() }
        apply(result)
        if let container { didOpen(container) }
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
        apply(await openOffMain())
        if let container { didOpen(container) }
    }

    private func openOffMain() async -> Result<ModelContainer, Error> {
        let open = UncheckedSendable(value: openStore)
        return await Task.detached(priority: .userInitiated) {
            Result { try open.value() }
        }.value
    }

    private func attempt() {
        apply(Result { try openStore() })
    }

    private func apply(_ result: Result<ModelContainer, Error>) {
        switch result {
        case .success(let opened):
            container = opened
            diagnostic = ""
        case .failure(let error):
            let failure = error as NSError
            diagnostic = "Trace startup\nDomain: \(failure.domain)\nCode: \(failure.code)"
        }
    }
}
