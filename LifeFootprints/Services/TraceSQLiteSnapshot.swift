import Foundation
import SQLite3

/// SQLite's backup API includes committed WAL content without copying a live WAL/SHM pair.
enum TraceSQLiteSnapshot {
    struct Failure: Error { let code: Int32 }

    static func create(from source: URL, at destination: URL) throws {
        var sourceDB: OpaquePointer?
        var targetDB: OpaquePointer?
        defer {
            if let sourceDB { sqlite3_close(sourceDB) }
            if let targetDB { sqlite3_close(targetDB) }
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        var code = sqlite3_open_v2(source.path, &sourceDB, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK, let sourceDB else { throw Failure(code: code) }
        code = sqlite3_open_v2(destination.path, &targetDB,
                               SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let targetDB else { throw Failure(code: code) }
        guard let backup = sqlite3_backup_init(targetDB, "main", sourceDB, "main") else {
            throw Failure(code: sqlite3_errcode(targetDB))
        }
        var attempts = 0
        repeat {
            code = sqlite3_backup_step(backup, 1_024)
            if code == SQLITE_BUSY || code == SQLITE_LOCKED {
                attempts += 1
                if attempts < 50 { sqlite3_sleep(10) }
            }
        } while code == SQLITE_OK || ((code == SQLITE_BUSY || code == SQLITE_LOCKED) && attempts < 50)
        let finished = sqlite3_backup_finish(backup)
        guard code == SQLITE_DONE, finished == SQLITE_OK else {
            throw Failure(code: code == SQLITE_DONE ? finished : code)
        }
        guard sqlite3_exec(targetDB, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw Failure(code: sqlite3_errcode(targetDB))
        }
    }
}
