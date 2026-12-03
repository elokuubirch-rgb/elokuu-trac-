import Foundation
import SwiftData
import XCTest
@testable import LifeFootprints

@MainActor
final class TraceRestoreIntegrationTests: XCTestCase {
    private func fixture() throws -> (URL, UserDefaults, String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("restore-integration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "restore-integration-\(UUID().uuidString)"
        return (folder, try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    private func seed(_ url: URL, photo: String) throws {
        try autoreleasepool {
            let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: url))
            let context = ModelContext(container)
            context.insert(PhotoRecord(localIdentifier: photo, latitude: 0, longitude: 0,
                                       timestamp: Date(timeIntervalSince1970: 123), hasLocation: false))
            try context.save()
        }
    }

    private func candidate(in folder: URL, defaults: UserDefaults) throws -> TraceRestoreCandidate {
        let source = try TraceStoreStartup.open(configuration: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(source)
        context.insert(PhotoRecord(localIdentifier: "new-photo", latitude: 0, longitude: 0,
                                   timestamp: Date(timeIntervalSince1970: 123), hasLocation: false))
        try context.save()
        defaults.set("fr", forKey: "appLanguage")
        defaults.set(["hidden-new"], forKey: "hiddenPhotoLocalIdentifiers")
        defaults.set(Data("{\"new-photo\":{\"reviewCount\":3}}".utf8), forKey: "reviewPhotoHistoryV1")
        let backup = try TraceBackupService.create(from: source, defaults: defaults, directory: folder)
        return try TraceRestoreRequest.prepare(backup, in: folder)
    }

    func testScheduledRestoreReplacesDatabaseAndUserDecisionsTogether() throws {
        let (folder, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.store")
        try seed(live, photo: "old-photo")
        let prepared = try candidate(in: folder, defaults: defaults)
        defaults.set("en", forKey: "appLanguage")
        defaults.set(["hidden-old"], forKey: "hiddenPhotoLocalIdentifiers")
        try TraceRestoreRequest.schedule(prepared, for: live)
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        var finalized = 0
        let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live),
                                                  defaults: defaults, finalizeRestore: { finalized += 1 })
        let photos = try ModelContext(container).fetch(FetchDescriptor<PhotoRecord>())
        XCTAssertEqual(photos.map(\.localIdentifier), ["new-photo"])
        XCTAssertFalse(photos[0].hasLocation)
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "fr")
        XCTAssertEqual(defaults.stringArray(forKey: "hiddenPhotoLocalIdentifiers"), ["hidden-new"])
        let history = try JSONDecoder().decode([String: ReviewHistoryEntry].self,
                                                from: XCTUnwrap(defaults.data(forKey: "reviewPhotoHistoryV1")))
        XCTAssertEqual(history["new-photo"]?.reviewCount, 3)
        XCTAssertEqual(finalized, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: TraceRestoreRequest.directory(for: live).path))
    }

    func testInterruptedUserStateChangeRollsBackDatabaseAndPreferences() throws {
        let (folder, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.store")
        try seed(live, photo: "old-photo")
        let prepared = try candidate(in: folder, defaults: defaults)
        defaults.set("en", forKey: "appLanguage")
        defaults.set(["hidden-old"], forKey: "hiddenPhotoLocalIdentifiers")
        try TraceRestoreRequest.schedule(prepared, for: live)
        XCTAssertThrowsError(try autoreleasepool {
            try TraceRestoreCoordinator.open(configuration: ModelConfiguration(url: live), defaults: defaults,
                                             finalize: {}, afterStep: { step in
                if case .userStateApplied = step { throw CancellationError() }
            })
        })
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "fr")
        let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live), defaults: defaults)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PhotoRecord>()).map(\.localIdentifier), ["old-photo"])
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
        XCTAssertEqual(defaults.stringArray(forKey: "hiddenPhotoLocalIdentifiers"), ["hidden-old"])
        XCTAssertEqual(defaults.string(forKey: "traceRestoreLastOutcome"), "rolledBack")
    }

    func testConfirmedInterruptionReplaysNewUserStateAndFinishesMaintenance() throws {
        let (folder, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.store")
        try seed(live, photo: "old-photo")
        let prepared = try candidate(in: folder, defaults: defaults)
        defaults.set("en", forKey: "appLanguage")
        try TraceRestoreRequest.schedule(prepared, for: live)
        XCTAssertThrowsError(try autoreleasepool {
            try TraceRestoreCoordinator.open(configuration: ModelConfiguration(url: live), defaults: defaults,
                                             finalize: {}, afterStep: { step in
                if case .confirmed = step { throw CancellationError() }
            })
        })
        defaults.set("en", forKey: "appLanguage")
        var finalized = false
        let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live), defaults: defaults,
                                                  finalizeRestore: { finalized = true })
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PhotoRecord>()).map(\.localIdentifier), ["new-photo"])
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "fr")
        XCTAssertTrue(finalized)
    }

    func testCancelledRequestKeepsCurrentDatabaseAndPreferences() throws {
        let (folder, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.store")
        try seed(live, photo: "old-photo")
        let prepared = try candidate(in: folder, defaults: defaults)
        defaults.set("en", forKey: "appLanguage")
        try TraceRestoreRequest.schedule(prepared, for: live)
        try TraceRestoreRequest.cancel(for: live)
        let container = try TraceStoreStartup.open(configuration: ModelConfiguration(url: live), defaults: defaults)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<PhotoRecord>()).map(\.localIdentifier), ["old-photo"])
        XCTAssertEqual(defaults.string(forKey: "appLanguage"), "en")
    }
}
