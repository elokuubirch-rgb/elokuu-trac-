import CryptoKit
import Foundation

struct TraceRestoreCandidate: Identifiable, Sendable {
    let id = UUID()
    let directory: URL
    let manifest: TraceBackupManifest

    var recordCount: Int { manifest.sections.reduce(0) { $0 + $1.recordCount } }
}

enum TraceRestoreRequest {
    struct Payload: Codable {
        let version: Int
        let manifest: TraceBackupManifest
        let userState: TraceRestoreUserState
        let databaseHash: String
    }

    static func directory(for store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent("Trace-restore-request", isDirectory: true)
    }

    /// Build and audit a separate database, then seal it using SQLite's snapshot API.
    /// No live container or preferences are touched, and cancellation never schedules a restore.
    static func prepare(_ backup: URL, in parent: URL = FileManager.default.temporaryDirectory)
        throws -> TraceRestoreCandidate {
        let folder = parent.appendingPathComponent("Trace-restore-candidate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            return try autoreleasepool {
                let prepared = try TraceRestorePreparation.prepare(backup, in: folder)
                defer { try? FileManager.default.removeItem(at: prepared.directory) }
                try Task.checkCancellation()
                let database = folder.appendingPathComponent("sealed.store")
                try TraceSQLiteSnapshot.create(
                    from: prepared.directory.appendingPathComponent("prepared.store"), at: database)
                let payload = Payload(version: 1, manifest: prepared.manifest,
                                      userState: TraceRestoreUserState(prepared: prepared),
                                      databaseHash: try hash(database))
                try JSONEncoder().encode(payload).write(
                    to: folder.appendingPathComponent("request.json"), options: .atomic)
                return TraceRestoreCandidate(directory: folder, manifest: prepared.manifest)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func schedule(_ candidate: TraceRestoreCandidate, for store: URL) throws {
        let target = directory(for: store)
        guard !FileManager.default.fileExists(atPath: target.path),
              !FileManager.default.fileExists(atPath: TraceStoreStartup.transactionDirectory(for: store).path) else {
            throw TraceRestoreStoreSwap.Failure.transactionAlreadyExists
        }
        _ = try read(in: candidate.directory)
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent("Trace-restore-scheduling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: candidate.directory, to: staging)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: target)
    }

    static func cancel(for store: URL) throws {
        let folder = directory(for: store)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    static func read(in folder: URL) throws -> Payload {
        let payload = try JSONDecoder().decode(Payload.self,
            from: Data(contentsOf: folder.appendingPathComponent("request.json")))
        guard payload.version == 1,
              payload.manifest.formatVersion == TraceBackupManifest.currentFormatVersion,
              TraceBackupManifest.readableSchemaVersions.contains(payload.manifest.schemaVersion),
              payload.manifest.sections.map(\.name)
                == TraceBackupService.SectionID.forSchema(payload.manifest.schemaVersion).map(\.name),
              payload.manifest.sections.allSatisfy({ $0.recordCount >= 0 }),
              try hash(folder.appendingPathComponent("sealed.store")) == payload.databaseHash else {
            throw TraceRestorePreparation.Failure.contentMismatch
        }
        return payload
    }

    private static func hash(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
