import XCTest
@testable import LifeFootprints

final class RecordingDiagnosticsTests: XCTestCase {
    private final class TestClock: @unchecked Sendable {
        var value: Double = 0
    }

    func testMeasurementJumpIsCapturedEvenWhenCallbacksKeepArriving() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let time = TestClock()
        let store = RecordingDiagnostics(directory: folder, clock: { time.value })
        let base = Date().addingTimeInterval(-60)
        XCTAssertNotNil(store.beginBatch(source: "standard", count: 1, newestMeasurement: base))
        time.value = 1
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base)
        time.value = 2
        XCTAssertNotNil(store.beginBatch(source: "standard", count: 1,
            newestMeasurement: base.addingTimeInterval(60)))
        await store.flush()
        let event = await store.events().last
        XCTAssertEqual(event?.values["receiptGapSeconds"], 1)
        XCTAssertEqual(event?.values["measurementAdvanceSeconds"], 60)
    }

    func testRepeatedAndOutOfOrderFixesDoNotMoveMeasurementWatermarkBackwards() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let time = TestClock()
        let store = RecordingDiagnostics(directory: folder, clock: { time.value })
        let base = Date().addingTimeInterval(-120)
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base)
        time.value = 1
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base)
        time.value = 2
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base.addingTimeInterval(-30))
        time.value = 3
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base.addingTimeInterval(10))
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events[1].flags["repeatedMeasurement"], true)
        XCTAssertEqual(events[2].flags["outOfOrderMeasurement"], true)
        XCTAssertEqual(events[3].values["measurementAdvanceSeconds"], 10)
    }

    func testAuxiliaryMeasurementsCannotAdvanceStandardWatermark() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let time = TestClock()
        let store = RecordingDiagnostics(directory: folder, clock: { time.value })
        let base = Date().addingTimeInterval(-120)
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base)
        time.value = 1
        _ = store.beginBatch(source: "significantChange", count: 1, newestMeasurement: base.addingTimeInterval(100))
        time.value = 2
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base.addingTimeInterval(60))
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events.last?.values["measurementAdvanceSeconds"], 60)
    }

    func testFutureMeasurementCannotPoisonSubsequentMeasurementWatermark() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let time = TestClock()
        let store = RecordingDiagnostics(directory: folder, clock: { time.value })
        let base = Date().addingTimeInterval(-60)
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base)
        time.value = 1
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: Date().addingTimeInterval(3600))
        time.value = 2
        _ = store.beginBatch(source: "standard", count: 1, newestMeasurement: base.addingTimeInterval(60))
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events[1].flags["futureMeasurement"], true)
        XCTAssertEqual(events.last?.values["measurementAdvanceSeconds"], 60)
        XCTAssertEqual(events.last?.flags["outOfOrderMeasurement"], false)
    }

    private func blockForExecutionProbe() { Thread.sleep(forTimeInterval: 0.12) }
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-test-" + UUID().uuidString)
    }

    func testRotationKeepsStrictFileAndByteBoundsAndLatestEvent() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingDiagnostics(directory: folder, maximumFileBytes: 1024,
                                         maximumFiles: 3, maximumPending: 1024)
        for index in 0..<150 { store.record("runtime", values: ["sequence": Double(index)]) }
        await store.flush()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertLessThanOrEqual(files.count, 3)
        for file in files { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 1024) }
        let events = await store.events()
        XCTAssertEqual(events.last?.values["sequence"], 149)
        XCTAssertGreaterThan(events.count, 0)
    }

    func testPartialFinalLineDoesNotCorruptNextProcessEvents() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"schema\":2".utf8).write(to: folder.appendingPathComponent("runtime-0.jsonl"))
        let store = RecordingDiagnostics(directory: folder)
        store.record("launch")
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.stage, "launch")
    }

    func testInvalidNumbersCannotDestroyAnOtherwiseValidEvent() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingDiagnostics(directory: folder)
        store.record("runtime", values: ["finite": 5, "invalid": .nan, "infinite": .infinity])
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.values, ["finite": 5])
    }

    func testStorageFailureDropsOnlyDiagnosticsAndDoesNotThrowToCaller() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder) // A file cannot be used as a directory.
        let store = RecordingDiagnostics(directory: folder)
        store.record("runtime")
        await store.flush()
        XCTAssertEqual(store.droppedEventCount, 1)
        let events = await store.events()
        XCTAssertTrue(events.isEmpty)
    }

    func testDistantReceiptIsTracedEvenWithinNormalSamplingInterval() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingDiagnostics(directory: folder)
        XCTAssertNotNil(store.beginBatch(source: "standard", count: 1, newestMeasurement: Date()))
        XCTAssertNil(store.beginBatch(source: "standard", count: 1, newestMeasurement: Date()))
        XCTAssertNotNil(store.beginBatch(source: "standard", count: 1,
                                        newestMeasurement: Date().addingTimeInterval(-237)))
        await store.flush()
        let events = await store.events()
        XCTAssertEqual(events.filter { $0.stage == "callbackEntered" }.count, 2)
    }

    @MainActor func testIndependentExecutionObservesMainDelayWithoutFloodingMainQueue() async throws {
        let folder = directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingDiagnostics(directory: folder, maximumPending: 1024)
        let monitor = RecordingExecutionMonitor(diagnostics: store)
        monitor.setEnabled(true, interval: 3600)
        let completed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for _ in 0..<100 { monitor.sampleNow() }
            completed.signal()
        }
        // Deliberately block this test's main thread; the independent observer
        // still executes and queues at most one outstanding main-thread probe.
        XCTAssertEqual(completed.wait(timeout: .now() + 2), .success)
        blockForExecutionProbe()
        let deadline = ContinuousClock.now + .seconds(2)
        var events: [RecordingDiagnosticEvent] = []
        repeat {
            await store.flush(); events = await store.events()
            if events.contains(where: { $0.stage == "mainPulse" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(events.filter { $0.stage == "workerPulse" }.count, 100)
        let main = events.filter { $0.stage == "mainPulse" }
        XCTAssertEqual(main.count, 1)
        XCTAssertGreaterThanOrEqual(main.first?.values["mainQueueDelaySeconds"] ?? 0, 0.1)
        monitor.setEnabled(false)
        monitor.sampleNow()
        await store.flush()
        let after = await store.events()
        XCTAssertEqual(after.count, events.count)
    }
}
