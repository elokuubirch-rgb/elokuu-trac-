import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class TraceStoreStartupTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("startup-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func seed(_ store: URL, identifier: String) throws {
        try autoreleasepool {
            let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: store))
            let context = ModelContext(container)
            context.insert(PhotoRecord(localIdentifier: identifier, latitude: 31,
                                       longitude: 121, timestamp: Date(timeIntervalSince1970: 100),
                                       altitude: 0, hasLocation: true))
            try context.save()
        }
    }

    func testStartupRollsBackUnconfirmedRealSQLiteReplacement() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("live.store")
        let prepared = root.appendingPathComponent("prepared.store")
        try seed(live, identifier: "original")
        try seed(prepared, identifier: "replacement")
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        try TraceRestoreStoreSwap.stage(preparedStore: prepared, liveStore: live, in: transaction)
        try TraceRestoreStoreSwap.install(liveStore: live, in: transaction)

        let reopened = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live))
        let photos = try ModelContext(reopened).fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(photos.map(\.localIdentifier), ["original"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testStartupKeepsConfirmedRealSQLiteReplacement() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("live.store")
        let prepared = root.appendingPathComponent("prepared.store")
        try seed(live, identifier: "original")
        try seed(prepared, identifier: "replacement")
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        try TraceRestoreStoreSwap.stage(preparedStore: prepared, liveStore: live, in: transaction)
        try TraceRestoreStoreSwap.install(liveStore: live, in: transaction)
        XCTAssertThrowsError(try TraceRestoreStoreSwap.confirm(in: transaction, afterStep: { _ in
            throw CancellationError()
        }))
        let reopened = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live))
        let photos = try ModelContext(reopened).fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(photos.map(\.localIdentifier), ["replacement"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testJournalessTransactionIsDiscardedAndLiveStoreStaysUntouched() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("live.store")
        try seed(live, identifier: "original")
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        try FileManager.default.createDirectory(
            at: transaction.appendingPathComponent("new", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: transaction.appendingPathComponent("user-state.json"))
        let abandoned = root.appendingPathComponent(
            TraceRestoreStoreSwap.stagingPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        let reopened = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live))
        let photos = try ModelContext(reopened).fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(photos.map(\.localIdentifier), ["original"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    }

    func testStartupRestoresRealSQLiteWhenInterruptedBeforeReplacement() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("live.store")
        let prepared = root.appendingPathComponent("prepared.store")
        try seed(live, identifier: "original")
        try seed(prepared, identifier: "replacement")
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        try TraceRestoreStoreSwap.stage(preparedStore: prepared, liveStore: live, in: transaction)
        XCTAssertThrowsError(try TraceRestoreStoreSwap.install(
            liveStore: live, in: transaction, afterStep: { step in
                if case .oldStoreMoved = step { throw CancellationError() }
            }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        let reopened = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live))
        let photos = try ModelContext(reopened).fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(photos.map(\.localIdentifier), ["original"])
    }

    func testCorruptJournalPreservesStoreAndRecoveryEvidence() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("live.store")
        try seed(live, identifier: "original")
        let transaction = TraceStoreStartup.transactionDirectory(for: live)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: false)
        let journal = transaction.appendingPathComponent("journal.json")
        let corrupt = Data("truncated".utf8)
        try corrupt.write(to: journal)
        let before = try Data(contentsOf: live)
        XCTAssertThrowsError(try TraceStoreStartup.open(configuration: ModelConfiguration(url: live)))
        XCTAssertEqual(try Data(contentsOf: live), before)
        XCTAssertEqual(try Data(contentsOf: journal), corrupt)
    }
}
