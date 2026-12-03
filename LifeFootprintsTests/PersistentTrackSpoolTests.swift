import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class PersistentTrackSpoolTests: XCTestCase {
    private func point() -> FootprintDraft {
        FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(timeIntervalSince1970: 123), source: "gps")
    }

    func testDistinctAcceptedObservationsHaveStableIDsAcrossRestartAndReplay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = PersistentTrackSpool(url: url)
        XCTAssertTrue(spool.append(point()))
        XCTAssertTrue(spool.append(point()))
        let accepted = spool.pending
        XCTAssertNotNil(accepted.first?.captureID)
        XCTAssertNotEqual(accepted[0].captureID, accepted[1].captureID)
        let restarted = PersistentTrackSpool(url: url)
        XCTAssertEqual(restarted.pending, accepted)
        let container = try ModelContainer(for: FootprintPoint.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let first = await FootprintStore.persistTrackBatch(accepted, container: container)
        let replay = await FootprintStore.persistTrackBatch(restarted.pending, container: container)
        XCTAssertTrue(first)
        XCTAssertTrue(replay)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), 2)
    }

    func testCapacityRefusesNewPointWithoutDroppingAcceptedPoints() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = PersistentTrackSpool(url: folder.appendingPathComponent("pending.plist"), maximumRecords: 1)
        XCTAssertTrue(spool.append(point()))
        XCTAssertFalse(spool.append(point()))
        XCTAssertEqual(spool.pending.count, 1)
    }

    func testResetGenerationStopsStaleSpoolFromReintroducingOldPoints() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        let stale = PersistentTrackSpool(url: url)
        XCTAssertTrue(stale.append(point()))
        let current = PersistentTrackSpool(url: url)
        XCTAssertTrue(current.removeAll())
        XCTAssertFalse(stale.append(point()))
        XCTAssertFalse(stale.acknowledge(stale.pending))
        XCTAssertTrue(PersistentTrackSpool(url: url).pending.isEmpty)
    }

    func testLegacySpoolMigrationDoesNotDuplicatePreviouslyCommittedObservation() async throws {
        struct Legacy: Encodable { let schemaVersion = 1; let drafts: [FootprintDraft] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("legacy.plist")
        try PropertyListEncoder().encode(Legacy(drafts: [point()])).write(to: url)
        let container = try ModelContainer(for: FootprintPoint.self,
                                          configurations: ModelConfiguration(url: folder.appendingPathComponent("facts.store")))
        let alreadySaved = await FootprintStore.persistTrackBatch([point()], container: container)
        XCTAssertTrue(alreadySaved)
        let migrated = PersistentTrackSpool(url: url)
        XCTAssertEqual(migrated.pending.count, 1)
        let replay = await FootprintStore.persistTrackBatch(migrated.pending, container: container)
        XCTAssertTrue(replay)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<FootprintPoint>()), 1)
        XCTAssertTrue(migrated.acknowledge(migrated.pending))
        XCTAssertNotNil(PersistentTrackSpool(url: url).status.lastSavedAt)
    }

    func testWriteFailureDoesNotClaimToAcceptAnObservation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let blocked = folder.appendingPathComponent("blocked")
        try Data("not-a-directory".utf8).write(to: blocked)
        let spool = PersistentTrackSpool(url: blocked.appendingPathComponent("pending.plist"))
        XCTAssertFalse(spool.append(point()))
        XCTAssertTrue(spool.pending.isEmpty)
        XCTAssertNotNil(spool.status.lastError)
    }

    func testResetTombstoneSurvivesFailureToRemoveOldJournalFiles() throws {
        final class KeepEntries: FileManager, @unchecked Sendable {
            override func removeItem(at url: URL) throws {
                if url.pathExtension == "json", url.lastPathComponent != "generation.json" {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try super.removeItem(at: url)
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = PersistentTrackSpool(url: url, manager: KeepEntries())
        XCTAssertTrue(spool.append(point()))
        XCTAssertTrue(spool.removeAll())
        XCTAssertTrue(PersistentTrackSpool(url: url).pending.isEmpty)
    }

    func testCorruptEntryIsSkippedAndSpoolKeepsAccepting() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = PersistentTrackSpool(url: url)
        XCTAssertTrue(spool.append(point()))
        XCTAssertTrue(spool.append(point()))
        let journal = url.appendingPathExtension("journal")
        let entries = try FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != "generation.json" }
        try Data("garbage".utf8).write(to: entries[0])
        let restarted = PersistentTrackSpool(url: url)
        XCTAssertEqual(restarted.pending.count, 1)
        XCTAssertTrue(restarted.append(point()))
        XCTAssertEqual(restarted.pending.count, 2)
    }

    func testUnreadableHeaderIsQuarantinedAndSpoolKeepsAccepting() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(PersistentTrackSpool(url: url).append(point()))
        try Data("garbage".utf8).write(to: url.appendingPathExtension("journal").appendingPathComponent("generation.json"))
        let restarted = PersistentTrackSpool(url: url)
        XCTAssertTrue(restarted.pending.isEmpty)
        XCTAssertTrue(restarted.append(point()))
        XCTAssertEqual(restarted.pending.count, 1)
        XCTAssertEqual(PersistentTrackSpool(url: url).pending.count, 1)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(siblings.contains { $0.contains(".bad-") })
    }

    func testAcknowledgeIsIdempotentAndSurvivesRemovalFailure() throws {
        final class FailRemoval: FileManager, @unchecked Sendable {
            override func removeItem(at url: URL) throws { throw CocoaError(.fileWriteNoPermission) }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("pending.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = PersistentTrackSpool(url: url, manager: FailRemoval())
        XCTAssertTrue(spool.append(point()))
        let accepted = spool.pending
        XCTAssertTrue(spool.acknowledge(accepted))
        XCTAssertTrue(spool.pending.isEmpty)
        XCTAssertTrue(spool.acknowledge(accepted))
    }
}
