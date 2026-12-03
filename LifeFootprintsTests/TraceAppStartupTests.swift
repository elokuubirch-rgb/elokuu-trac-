import SwiftData
import XCTest
@testable import LifeFootprints

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func next() -> Int { lock.withLock { count += 1; return count } }
}

@MainActor
final class TraceAppStartupTests: XCTestCase {
    func testFailureCanRetryWithoutStartingProducersTwice() async throws {
        let attempts = AttemptCounter()
        let state = TraceAppStartup {
            if attempts.next() == 1 { throw NSError(domain: "Trace.Test", code: 42) }
            return try TraceStoreStartup.open(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        }
        XCTAssertNil(state.container)
        XCTAssertTrue(state.diagnostic.contains("42"))
        var started = 0
        await state.retry { _ in started += 1 }
        XCTAssertNotNil(state.container)
        XCTAssertEqual(state.diagnostic, "")
        XCTAssertFalse(state.isRetrying)
        await state.retry { _ in started += 1 }
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(started, 1)
    }

    func testDeferredStartOpensOffMainAndRetriesOnceOnFailure() async throws {
        let attempts = AttemptCounter()
        let state = TraceAppStartup(deferStart: true) {
            if attempts.next() == 1 { throw NSError(domain: "Trace.Test", code: 5) }
            return try TraceStoreStartup.open(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        }
        XCTAssertNil(state.container)
        XCTAssertEqual(attempts.value, 0)
        var started = 0
        await state.start { _ in started += 1 }
        XCTAssertNotNil(state.container)
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(started, 1)
    }

    func testDiagnosticDoesNotIncludePersonalErrorDescription() async {
        let state = TraceAppStartup {
            throw NSError(domain: "Trace.Test", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "/private/personal-location.store",
                NSFilePathErrorKey: "/private/personal-location.store"
            ])
        }
        XCTAssertFalse(state.diagnostic.contains("personal-location"))
        var started = false
        await state.retry { _ in started = true }
        XCTAssertFalse(started)
        XCTAssertNil(state.container)
        XCTAssertFalse(state.isRetrying)
    }
}
