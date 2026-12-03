import Foundation

enum DatabaseHeavyWorkGate {
    private static let lock = NSLock()

    static func withExclusiveAccess<T>(_ label: String, _ operation: () throws -> T) rethrows -> T {
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        #endif
        lock.lock()
        defer { lock.unlock() }
        #if DEBUG
        PerformanceDiagnostics.recordDuration(
            "DatabaseHeavyWorkGate.wait.\(label)",
            milliseconds: (CFAbsoluteTimeGetCurrent() - started) * 1_000,
            mainThread: Thread.isMainThread)
        #endif
        return try operation()
    }
}
