import Foundation
import SQLite3

public enum SQLiteStoreMaintenance {
    public struct Footprint: Equatable, Sendable {
        public let pageSize: Int64
        public let pageCount: Int64
        public let freePages: Int64
        public var fileBytes: Int64 { pageSize * pageCount }
        public var reclaimableBytes: Int64 { pageSize * freePages }
        public var liveBytes: Int64 { pageSize * (pageCount - freePages) }
    }

    public enum Outcome: Equatable, Sendable {
        case skippedNotWorthwhile(Footprint)
        case skippedInsufficientSpace(Footprint)
        case vacuumed(before: Footprint, after: Footprint)
        case failed(String)
    }

    public static func footprint(at url: URL) -> Footprint? {
        guard let db = open(url) else { return nil }
        defer { sqlite3_close(db) }
        return footprint(db)
    }

    public static func vacuumIfWorthwhile(at url: URL, availableBytes: Int64,
                                          minimumReclaimableBytes: Int64 = 64 * 1_024 * 1_024,
                                          minimumReclaimableFraction: Double = 0.25) -> Outcome {
        guard let db = open(url) else { return .failed("open") }
        defer { sqlite3_close(db) }
        guard checkpoint(db), let before = footprint(db) else { return .failed("inspect") }
        guard before.reclaimableBytes >= minimumReclaimableBytes,
              Double(before.reclaimableBytes) >= Double(before.fileBytes) * minimumReclaimableFraction
        else { return .skippedNotWorthwhile(before) }
        guard availableBytes >= before.liveBytes * 3 + 64 * 1_024 * 1_024 else {
            return .skippedInsufficientSpace(before)
        }
        guard sqlite3_exec(db, "VACUUM", nil, nil, nil) == SQLITE_OK else {
            return .failed("vacuum \(sqlite3_errcode(db))")
        }
        guard checkpoint(db), let after = footprint(db) else { return .failed("verify") }
        return .vacuumed(before: before, after: after)
    }

    private static func open(_ url: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 5_000)
        return db
    }

    private static func checkpoint(_ db: OpaquePointer?) -> Bool {
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK
    }

    private static func footprint(_ db: OpaquePointer?) -> Footprint? {
        guard let pageSize = singleInteger(db, "PRAGMA page_size"),
              let pageCount = singleInteger(db, "PRAGMA page_count"),
              let freePages = singleInteger(db, "PRAGMA freelist_count") else { return nil }
        return Footprint(pageSize: pageSize, pageCount: pageCount, freePages: freePages)
    }

    private static func singleInteger(_ db: OpaquePointer?, _ sql: String) -> Int64? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }
}
