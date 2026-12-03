import Foundation
import SwiftData

struct PhotoLibrarySnapshot: Sendable {
    var access: PhotoLibraryAccess
    var infos: [PhotoInfo]
    /// nil means an incremental change; a complete fetch supplies all visible IDs,
    /// including assets without creationDate. Missing dates are never fabricated.
    var visibleIDs: Set<String>?
    var removedIDs: Set<String> = []
    var revision: Int = 0
}

protocol PhotoLibrarySource: Sendable {
    func scan(forceFull: Bool, shouldContinue: @escaping @Sendable () -> Bool,
              progress: @escaping @Sendable (Int, Int) -> Void) throws -> PhotoLibrarySnapshot
    func isCurrent(_ snapshot: PhotoLibrarySnapshot) -> Bool
    func didPublish(_ snapshot: PhotoLibrarySnapshot)
}

/// Cancellation and commit have one linearization point. Cancelling after a
/// successful commit does not falsely report that committed data was discarded.
final class PhotoSyncTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var published = false
    var isCurrent: Bool { lock.withLock { !cancelled } }
    func cancel() { lock.withLock { if !published { cancelled = true } } }
    func publish(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try operation()
            published = true
        }
    }
}

private enum PhotoIndexFailure: Error { case incompleteSnapshot }

/// First grant, launch reconciliation and manual rescan share this interface.
/// Only PhotoKit is replaceable in tests; SwiftData and the query paths are real.
@MainActor final class PhotoIndexSyncService {
    private(set) static var shared: PhotoIndexSyncService?
    let container: ModelContainer
    let source: any PhotoLibrarySource
    private var activeTicket: PhotoSyncTicket?
    private var runningRequests = 0
    private var automaticTask: Task<Void, Never>?
    private var pendingFullScan: Bool?
    private var automaticEnabled = true
    init(container: ModelContainer, source: any PhotoLibrarySource) {
        self.container = container; self.source = source
    }

    static func configure(container: ModelContainer) {
        if shared?.container === container { return }
        shared?.stopAutomaticSync()
        let source = SystemPhotoLibrarySource()
        let sync = PhotoIndexSyncService(container: container, source: source)
        shared = sync
        source.onChange = { [weak sync] in Task { @MainActor in sync?.requestAutomatic(forceFull: false) } }
        sync.refreshAutomaticSync()
    }

    static func forContainer(_ container: ModelContainer) -> PhotoIndexSyncService {
        if let shared, shared.container === container {
            shared.automaticEnabled = true
            return shared
        }
        configure(container: container)
        return shared!
    }

    func refreshAutomaticSync() {
        guard automaticEnabled else { return }
        if SystemPhotoLibrarySource.currentAccess() != .unavailable {
            (source as? SystemPhotoLibrarySource)?.startObserving()
        }
        requestAutomatic(forceFull: true)
    }

    private func requestAutomatic(forceFull: Bool) {
        guard automaticEnabled else { return }
        pendingFullScan = (pendingFullScan ?? false) || forceFull
        scheduleAutomaticIfIdle()
    }

    private func scheduleAutomaticIfIdle() {
        guard runningRequests == 0, automaticTask == nil, pendingFullScan != nil else { return }
        automaticTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            while !Task.isCancelled, let full = pendingFullScan {
                pendingFullScan = nil
                let result = await synchronize(forceFull: full)
                if result.status == .failed { break }
            }
            automaticTask = nil
            if !Task.isCancelled { scheduleAutomaticIfIdle() }
        }
    }

    func stopAutomaticSync() {
        automaticEnabled = false
        pendingFullScan = nil
        automaticTask?.cancel()
        activeTicket?.cancel()
        (source as? SystemPhotoLibrarySource)?.stopObserving()
    }

    func synchronize(forceFull: Bool = true,
                     progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async -> LocalImportResult {
        guard let token = LocalImportCoordinator.shared.capture() else {
            return .init(status: .cancelled)
        }
        let source = source
        runningRequests += 1
        defer { runningRequests -= 1; scheduleAutomaticIfIdle() }
        if let system = source as? SystemPhotoLibrarySource,
           SystemPhotoLibrarySource.currentAccess() != .unavailable { system.startObserving() }
        activeTicket?.cancel()
        let ticket = PhotoSyncTicket()
        activeTicket = ticket
        return await withTaskCancellationHandler {
          do {
            let (snapshot, version) = try await Task.detached(priority: .utility) { [container] in
                let version = Self.indexVersion(in: ModelContext(container))
                let snapshot = try source.scan(forceFull: forceFull || version == 0, shouldContinue: {
                    ticket.isCurrent && LocalImportCoordinator.shared.isCurrent(token)
                }, progress: progress)
                return (snapshot, version)
            }.value
            guard snapshot.visibleIDs != nil || version > 0 else { throw PhotoIndexFailure.incompleteSnapshot }
            guard ticket.isCurrent, source.isCurrent(snapshot) else { throw CancellationError() }
            let result = await PhotoStore.importPhotos(snapshot.infos, container: container,
                token: token, librarySnapshot: snapshot, ticket: ticket,
                sourceIsCurrent: { source.isCurrent(snapshot) })
            if result.status == .completed { source.didPublish(snapshot) }
            return result
          } catch {
            return .init(status: error is CancellationError ? .cancelled : .failed)
          }
        } onCancel: { ticket.cancel() }
    }

    func cancel() { activeTicket?.cancel() }

    nonisolated static func indexVersion(in context: ModelContext) -> Int {
        (try? context.fetch(FetchDescriptor<PhotoLibraryIndexCheckpoint>()).first?.version) ?? 0
    }
}
