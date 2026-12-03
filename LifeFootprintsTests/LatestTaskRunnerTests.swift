import XCTest
@testable import LifeFootprints

final class LatestTaskRunnerTests: XCTestCase {
    @MainActor
    func testSupersededWorkExitsBeforeLatestStartsAndIntermediateWorkNeverRuns() async {
        let runner = LatestTaskRunner<Int>()
        let started = expectation(description: "first operation started")
        let finished = expectation(description: "latest output published")
        let release = DispatchSemaphore(value: 0)
        let events = Events()
        var published: [Int] = []
        runner.submit(operation: {
            events.enter(1)
            defer { events.leave() }
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            try Task.checkCancellation()
            return 1
        }, publish: { published.append($0) })
        await fulfillment(of: [started], timeout: 5)
        for value in 2...20 {
            runner.submit(operation: {
                events.enter(value)
                defer { events.leave() }
                return value
            }, publish: {
                published.append($0)
                finished.fulfill()
            })
        }
        release.signal()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(events.started, [1, 20])
        XCTAssertEqual(events.maximumConcurrent, 1)
        XCTAssertEqual(published, [20])
    }

    @MainActor
    func testCancelDropsPendingWorkAndAllowsANewRequest() async {
        let runner = LatestTaskRunner<Int>()
        let started = expectation(description: "running work")
        let finished = expectation(description: "fresh output")
        let release = DispatchSemaphore(value: 0)
        let events = Events()
        var published: [Int] = []
        runner.submit(operation: {
            events.enter(1)
            defer { events.leave() }
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
            // Deliberately noncooperative: the runner's final cancellation check
            // must also prevent this stale result from being published.
            return 1
        }, publish: { published.append($0) })
        await fulfillment(of: [started], timeout: 5)
        runner.submit(operation: { events.enter(2); events.leave(); return 2 },
                      publish: { published.append($0) })
        runner.cancel()
        runner.submit(operation: { events.enter(3); events.leave(); return 3 }, publish: {
            published.append($0)
            finished.fulfill()
        })
        release.signal()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(events.started, [1, 3])
        XCTAssertEqual(events.maximumConcurrent, 1)
        XCTAssertEqual(published, [3])
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        private var active = 0
        private var maximum = 0
        var started: [Int] { lock.withLock { values } }
        var maximumConcurrent: Int { lock.withLock { maximum } }
        func enter(_ value: Int) {
            lock.withLock {
                values.append(value)
                active += 1
                maximum = max(maximum, active)
            }
        }
        func leave() { lock.withLock { active -= 1 } }
    }
}
