import Foundation

/// One synchronous background operation at a time. Superseded work is cancelled
/// cooperatively; while it exits, only the latest pending request is retained.
@MainActor
final class LatestTaskRunner<Output> {
    private struct Work {
        let generation: Int
        let operation: @Sendable () throws -> Output
        let publish: @MainActor (Output) -> Void
    }

    private var generation = 0
    private var pending: Work?
    private var task: Task<Void, Never>?

    func submit(operation: @escaping @Sendable () throws -> Output,
                publish: @escaping @MainActor (Output) -> Void) {
        generation += 1
        pending = Work(generation: generation, operation: operation, publish: publish)
        task?.cancel()
        startPendingIfIdle()
    }

    func cancel() {
        generation += 1
        pending = nil
        task?.cancel()
    }

    private func startPendingIfIdle() {
        guard task == nil, let work = pending else { return }
        pending = nil
        task = Task.detached(priority: .userInitiated) {
            let result = Result {
                try Task.checkCancellation()
                let output = try work.operation()
                try Task.checkCancellation()
                return output
            }
            await self.complete(work, result: result)
        }
    }

    private func complete(_ work: Work, result: Result<Output, Error>) {
        task = nil
        if work.generation == generation, case .success(let output) = result {
            work.publish(output)
        }
        startPendingIfIdle()
    }
}
