import Foundation
import XCTest
@testable import LifeFootprints

final class TraceRestoreStoreSwapTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let live: URL
        let prepared: URL
        let transaction: URL

        func write(_ label: String, to store: URL, suffixes: [String] = ["", "-wal", "-shm"]) throws {
            for suffix in suffixes {
                try Data("\(label)\(suffix)".utf8).write(
                    to: URL(fileURLWithPath: store.path + suffix))
            }
        }

        func read(_ store: URL, suffix: String = "") throws -> String {
            String(decoding: try Data(contentsOf: URL(fileURLWithPath: store.path + suffix)),
                   as: UTF8.self)
        }
    }

    private func makeFixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-swap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return Fixture(directory: directory,
                       live: directory.appendingPathComponent("live.store"),
                       prepared: directory.appendingPathComponent("prepared.store"),
                       transaction: directory.appendingPathComponent("transaction", isDirectory: true))
    }

    func testStagingDoesNotChangeLiveStoreAndCanBeRolledBack() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)

        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        XCTAssertEqual(try fixture.read(fixture.live), "old")
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        XCTAssertEqual(try fixture.read(fixture.live), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.transaction.path))
    }

    func testInterruptedStageNeverLeavesAJournalessTransaction() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)

        XCTAssertThrowsError(try TraceRestoreStoreSwap.stage(
            preparedStore: fixture.prepared, liveStore: fixture.live, in: fixture.transaction))
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.transaction.appendingPathComponent("journal.json").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(TraceRestoreStoreSwap.stagingPrefix) }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testStagedCleanupPreservesLaterLiveSidecarAndInstallRejectsChange() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live, suffixes: [""])
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        try fixture.write("late", to: fixture.live, suffixes: ["-wal"])

        XCTAssertThrowsError(try TraceRestoreStoreSwap.install(
            liveStore: fixture.live, in: fixture.transaction)) { error in
                XCTAssertEqual(error as? TraceRestoreStoreSwap.Failure, .liveStoreChanged)
        }
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        XCTAssertEqual(try fixture.read(fixture.live), "old")
        XCTAssertEqual(try fixture.read(fixture.live, suffix: "-wal"), "late-wal")
    }

    func testInterruptedAfterMovingOldStoreRestoresAllFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)

        XCTAssertThrowsError(try TraceRestoreStoreSwap.install(
            liveStore: fixture.live, in: fixture.transaction, afterStep: { step in
                if case .oldStoreMoved = step { throw CancellationError() }
            }))
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertEqual(try fixture.read(fixture.live, suffix: suffix), "old\(suffix)")
        }
    }

    func testInterruptedAfterInstallRollsBackInsteadOfAcceptingNewStore() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)

        XCTAssertThrowsError(try TraceRestoreStoreSwap.install(
            liveStore: fixture.live, in: fixture.transaction, afterStep: { step in
                if case .newStoreInstalled = step { throw CancellationError() }
            }))
        XCTAssertEqual(try fixture.read(fixture.live), "new")
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertEqual(try fixture.read(fixture.live, suffix: suffix), "old\(suffix)")
        }
    }

    func testConfirmedReplacementSurvivesRecovery() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.install(liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.confirm(in: fixture.transaction)
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        XCTAssertEqual(try fixture.read(fixture.live), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.transaction.path))
    }

    func testInterruptedConfirmationFinishesCleanupWithoutRollingBack() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.install(liveStore: fixture.live, in: fixture.transaction)
        XCTAssertThrowsError(try TraceRestoreStoreSwap.confirm(
            in: fixture.transaction, afterStep: { step in
                if case .confirmationRecorded = step { throw CancellationError() }
            }))
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        XCTAssertEqual(try fixture.read(fixture.live), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.transaction.path))
    }

    func testRollbackToPreviouslyEmptyStoreRemovesNewFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared,
                                        liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.install(liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live,
                                                  in: fixture.transaction)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.live.path + suffix))
        }
    }

    func testModifiedLiveContentsAreRejectedEvenWhenFileSetIsUnchanged() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared, liveStore: fixture.live, in: fixture.transaction)
        try fixture.write("changed", to: fixture.live)
        XCTAssertThrowsError(try TraceRestoreStoreSwap.install(liveStore: fixture.live, in: fixture.transaction)) {
            XCTAssertEqual($0 as? TraceRestoreStoreSwap.Failure, .liveStoreChanged)
        }
        XCTAssertEqual(try fixture.read(fixture.live), "changed")
    }

    func testMissingRollbackFileDoesNotSilentlyAcceptReplacement() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try fixture.write("old", to: fixture.live)
        try fixture.write("new", to: fixture.prepared)
        try TraceRestoreStoreSwap.stage(preparedStore: fixture.prepared, liveStore: fixture.live, in: fixture.transaction)
        try TraceRestoreStoreSwap.install(liveStore: fixture.live, in: fixture.transaction)
        try FileManager.default.removeItem(at: fixture.transaction.appendingPathComponent("old/store"))
        XCTAssertThrowsError(try TraceRestoreStoreSwap.recoverIfNeeded(liveStore: fixture.live, in: fixture.transaction))
        XCTAssertEqual(try fixture.read(fixture.live), "new")
        XCTAssertEqual(try fixture.read(fixture.live, suffix: "-wal"), "new-wal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.transaction.path))
    }
}
