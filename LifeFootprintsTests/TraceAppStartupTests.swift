import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class TraceAppStartupTests: XCTestCase {
    func testFailureCanRetryWithoutStartingProducersTwice() async throws {
        var attempts = 0
        let state = TraceAppStartup {
            attempts += 1
            if attempts == 1 { throw NSError(domain: "Trace.Test", code: 42) }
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
        XCTAssertEqual(attempts, 2)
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
