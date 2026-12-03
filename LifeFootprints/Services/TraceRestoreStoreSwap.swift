import Foundation
import CryptoKit

/// Offline SQLite store replacement. Call only before a ModelContainer opens the live store,
/// or after every owner of that container has stopped and released it. A staged replacement is
/// rolled back on the next launch unless the caller explicitly confirms the reopened store.
enum TraceRestoreStoreSwap {
    enum Step {
        case oldStoreMoved
        case newStoreInstalled
        case confirmationRecorded
    }

    enum Failure: Error, Equatable {
        case transactionAlreadyExists
        case missingPreparedStore
        case missingJournal
        case invalidPhase
        case missingRollbackFile
        case liveStoreChanged
        case transactionNotSibling
    }

    private enum Phase: String, Codable {
        case staged
        case installing
        case installed
        case confirmed
    }

    private struct Journal: Codable {
        var phase: Phase
        let oldFiles: Set<String>
        let newFiles: Set<String>
        let oldHashes: [String: String]?
        let userStateHash: String?
    }

    private static let suffixes = ["", "-wal", "-shm"]
    private static let journalName = "journal.json"

    static func stage(preparedStore: URL, liveStore: URL, in directory: URL, userState: Data? = nil) throws {
        let files = FileManager.default
        guard directory.deletingLastPathComponent().standardizedFileURL
                == liveStore.deletingLastPathComponent().standardizedFileURL else {
            throw Failure.transactionNotSibling
        }
        guard !files.fileExists(atPath: directory.path) else {
            throw Failure.transactionAlreadyExists
        }
        guard files.fileExists(atPath: preparedStore.path) else {
            throw Failure.missingPreparedStore
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let newDirectory = directory.appendingPathComponent("new", isDirectory: true)
            let oldDirectory = directory.appendingPathComponent("old", isDirectory: true)
            try files.createDirectory(at: newDirectory, withIntermediateDirectories: false)
            try files.createDirectory(at: oldDirectory, withIntermediateDirectories: false)
            let newFiles = Set(suffixes.filter {
                files.fileExists(atPath: sibling(preparedStore, suffix: $0).path)
            })
            let oldFiles = Set(suffixes.filter {
                files.fileExists(atPath: sibling(liveStore, suffix: $0).path)
            })
            for suffix in newFiles {
                try files.copyItem(at: sibling(preparedStore, suffix: suffix),
                                   to: stagedFile(in: newDirectory, suffix: suffix))
            }
            var oldHashes: [String: String] = [:]
            for suffix in oldFiles { oldHashes[suffix] = try hash(sibling(liveStore, suffix: suffix)) }
            if let userState {
                try userState.write(to: directory.appendingPathComponent("user-state.json"), options: .atomic)
            }
            try save(Journal(phase: .staged, oldFiles: oldFiles, newFiles: newFiles,
                             oldHashes: oldHashes,
                             userStateHash: userState.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }),
                     in: directory)
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    /// Leaves the rollback copy and journal intact. Reopen and audit the new store before confirm.
    static func install(liveStore: URL, in directory: URL,
                        afterStep: ((Step) throws -> Void)? = nil) throws {
        try checkSibling(liveStore, directory)
        let files = FileManager.default
        var journal = try load(in: directory)
        guard journal.phase == .staged else { throw Failure.invalidPhase }
        let currentFiles = Set(suffixes.filter {
            files.fileExists(atPath: sibling(liveStore, suffix: $0).path)
        })
        guard currentFiles == journal.oldFiles else { throw Failure.liveStoreChanged }
        for (suffix, expected) in journal.oldHashes ?? [:] {
            guard try hash(sibling(liveStore, suffix: suffix)) == expected else {
                throw Failure.liveStoreChanged
            }
        }
        journal.phase = .installing
        try save(journal, in: directory)
        let oldDirectory = directory.appendingPathComponent("old", isDirectory: true)
        let newDirectory = directory.appendingPathComponent("new", isDirectory: true)
        for suffix in suffixes where journal.oldFiles.contains(suffix) {
            try files.moveItem(at: sibling(liveStore, suffix: suffix),
                               to: stagedFile(in: oldDirectory, suffix: suffix))
        }
        try afterStep?(.oldStoreMoved)
        for suffix in suffixes where journal.newFiles.contains(suffix) {
            try files.moveItem(at: stagedFile(in: newDirectory, suffix: suffix),
                               to: sibling(liveStore, suffix: suffix))
        }
        journal.phase = .installed
        try save(journal, in: directory)
        try afterStep?(.newStoreInstalled)
    }

    /// Confirmation is intentionally separate: a successful rename is not proof that the app
    /// can reopen the replacement database and its records.
    static func confirm(in directory: URL, cleanup: Bool = true,
                        afterStep: ((Step) throws -> Void)? = nil) throws {
        var journal = try load(in: directory)
        guard journal.phase == .installed else { throw Failure.invalidPhase }
        journal.phase = .confirmed
        try save(journal, in: directory)
        try afterStep?(.confirmationRecorded)
        if cleanup { try FileManager.default.removeItem(at: directory) }
    }

    static func isConfirmed(in directory: URL) throws -> Bool {
        try load(in: directory).phase == .confirmed
    }

    /// Call before opening the live ModelContainer. An unconfirmed swap always rolls back.
    static func recoverIfNeeded(liveStore: URL, in directory: URL, cleanup: Bool = true) throws {
        try checkSibling(liveStore, directory)
        let files = FileManager.default
        let journalURL = directory.appendingPathComponent(journalName)
        guard files.fileExists(atPath: journalURL.path) else { return }
        let journal = try load(in: directory)
        if journal.phase == .confirmed {
            if cleanup { try files.removeItem(at: directory) }
            return
        }
        if journal.phase == .staged {
            if cleanup { try files.removeItem(at: directory) }
            return
        }
        let oldDirectory = directory.appendingPathComponent("old", isDirectory: true)
        // Validate every rollback source before modifying any live file. Keep rollback copies
        // until the whole recovery succeeds so another interruption remains recoverable.
        for suffix in journal.oldFiles {
            let old = stagedFile(in: oldDirectory, suffix: suffix)
            if files.fileExists(atPath: old.path) {
                if let expected = journal.oldHashes?[suffix], try hash(old) != expected {
                    throw Failure.missingRollbackFile
                }
            } else {
                let live = sibling(liveStore, suffix: suffix)
                guard files.fileExists(atPath: live.path),
                      let expected = journal.oldHashes?[suffix], try hash(live) == expected else {
                    throw Failure.missingRollbackFile
                }
            }
        }
        for suffix in suffixes {
            let live = sibling(liveStore, suffix: suffix)
            let old = stagedFile(in: oldDirectory, suffix: suffix)
            if files.fileExists(atPath: old.path) {
                if files.fileExists(atPath: live.path) { try files.removeItem(at: live) }
                try files.copyItem(at: old, to: live)
            } else if !journal.oldFiles.contains(suffix) {
                if files.fileExists(atPath: live.path) { try files.removeItem(at: live) }
            } else if !files.fileExists(atPath: live.path) {
                throw Failure.missingRollbackFile
            }
        }
        if cleanup { try files.removeItem(at: directory) }
    }

    private static func sibling(_ store: URL, suffix: String) -> URL {
        URL(fileURLWithPath: store.path + suffix)
    }

    private static func stagedFile(in directory: URL, suffix: String) -> URL {
        directory.appendingPathComponent("store" + suffix)
    }

    private static func save(_ journal: Journal, in directory: URL) throws {
        try JSONEncoder().encode(journal).write(
            to: directory.appendingPathComponent(journalName), options: .atomic)
    }

    private static func load(in directory: URL) throws -> Journal {
        let url = directory.appendingPathComponent(journalName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Failure.missingJournal
        }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
        guard journal.oldFiles.isSubset(of: Set(suffixes)),
              journal.newFiles.isSubset(of: Set(suffixes)), journal.newFiles.contains(""),
              Set(journal.oldHashes?.keys.map { $0 } ?? []).isSubset(of: journal.oldFiles) else {
            throw Failure.invalidPhase
        }
        if let expected = journal.userStateHash,
           try hash(directory.appendingPathComponent("user-state.json")) != expected {
            throw Failure.invalidPhase
        }
        return journal
    }

    private static func checkSibling(_ live: URL, _ directory: URL) throws {
        guard live.deletingLastPathComponent().standardizedFileURL
                == directory.deletingLastPathComponent().standardizedFileURL else {
            throw Failure.transactionNotSibling
        }
    }

    private static func hash(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
