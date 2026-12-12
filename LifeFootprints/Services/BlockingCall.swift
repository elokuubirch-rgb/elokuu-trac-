import Foundation

enum BlockingCall {
    private final class Slot<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<T, Error>?

        func set(_ value: Result<T, Error>) {
            lock.lock()
            if result == nil { result = value }
            lock.unlock()
        }

        func get() -> Result<T, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    static func run<T>(_ start: (@escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        let group = DispatchGroup()
        let slot = Slot<T>()
        group.enter()
        var left = false
        let leaveLock = NSLock()
        start { value in
            slot.set(value)
            leaveLock.lock()
            let shouldLeave = !left
            left = true
            leaveLock.unlock()
            if shouldLeave { group.leave() }
        }
        group.wait()
        return try slot.get()!.get()
    }
}
