import Foundation
import SwiftData

@Observable @MainActor
final class ApplicationStorage {
    static let shared = ApplicationStorage()
    private(set) var container: ModelContainer?
    private(set) var isOpening = false
    private(set) var message: String?
    private(set) var diagnostic = ""
    private(set) var attempts = 0
    @ObservationIgnored private var factory: (@Sendable () throws -> ModelContainer)?
    @ObservationIgnored private var opened: ModelContainer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var bootstrap: @MainActor (ModelContainer) async throws -> Void = { _ in }
    @ObservationIgnored private var pendingRestore: () -> Bool = { false }
    @ObservationIgnored private var cancelRestore: () throws -> Void = {}
    private let retryDelay: TimeInterval

    init(retryDelay: TimeInterval = 2) { self.retryDelay = retryDelay }

    var canCancelPendingRestore: Bool { container == nil && pendingRestore() }

    func configure(factory: @escaping @Sendable () throws -> ModelContainer,
                   bootstrap: @escaping @MainActor (ModelContainer) async throws -> Void = { _ in },
                   pendingRestore: @escaping () -> Bool = { false },
                   cancelRestore: @escaping () throws -> Void = {}) {
        guard self.factory == nil else { return }
        self.factory = factory; self.bootstrap = bootstrap
        self.pendingRestore = pendingRestore; self.cancelRestore = cancelRestore
        retryNow()
    }

    func cancelPendingRestore() {
        guard canCancelPendingRestore, !isOpening else { return }
        do { try cancelRestore() } catch {
            let failure = error as NSError
            diagnostic = "Trace restore cancellation\nDomain: \(failure.domain)\nCode: \(failure.code)"
            return
        }
        retryNow()
    }

    func retryNow() {
        guard !isOpening, container == nil, let factory else { return }
        task?.cancel(); generation += 1
        let token = generation
        isOpening = true; message = nil; diagnostic = ""; attempts += 1
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let candidate: ModelContainer
                if let opened = self.opened { candidate = opened }
                else { candidate = try await Task.detached(priority: .userInitiated, operation: factory).value }
                guard !Task.isCancelled, token == self.generation else { return }
                self.opened = candidate
                try await self.bootstrap(candidate)
                guard !Task.isCancelled, token == self.generation else { return }
                self.container = candidate; self.message = nil; self.isOpening = false
                RecordingHealthStore.shared.setModelError(nil)
            } catch {
                guard !Task.isCancelled, token == self.generation else { return }
                self.isOpening = false; self.message = error.localizedDescription
                let failure = error as NSError
                self.diagnostic = "Trace startup\nDomain: \(failure.domain)\nCode: \(failure.code)"
                RecordingHealthStore.shared.setModelError(error.localizedDescription)
                let delay = min(60, self.retryDelay * pow(2, Double(min(5, self.attempts - 1))))
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, token == self.generation else { return }
                self.retryNow()
            }
        }
    }

    func cancel() { generation += 1; task?.cancel(); task = nil; isOpening = false }
}
