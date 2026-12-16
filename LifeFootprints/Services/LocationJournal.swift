import Foundation
import SQLite3
import CryptoKit

final class LocationJournal: @unchecked Sendable {
    enum Failure: Error {
        case sqlite(Int32, String), unsupportedVersion, resetPending, staleEpoch
    }
    struct State {
        let epoch: UUID
        let resetPending: Bool
        let resetCutoff: Date?
        let checkpoint: Data?
    }
    struct RawRecord {
        let sequence: Int64
        let envelope: RecordingEnvelope
    }
    private enum Value { case text(String), blob(Data), int(Int64), double(Double) }
    private let lock = NSLock()
    private var db: OpaquePointer?
    let url: URL
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, maximumBytes: Int = 512 * 1_024 * 1_024, readOnly: Bool = false) throws {
        self.url = url
        if !readOnly {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
            try protect(url.deletingLastPathComponent())
        }
        let result = sqlite3_open_v2(url.path, &db,
            (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK else {
            let failure = error(result)
            sqlite3_close_v2(db); db = nil
            throw failure
        }
        do {
            sqlite3_busy_timeout(db, 1_000)
            if readOnly {
                guard try scalar("SELECT version FROM recording_state WHERE singleton=1") == 1 else {
                    throw Failure.unsupportedVersion
                }
                return
            }
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("PRAGMA wal_autocheckpoint=256")
            let pageSize = try scalar("PRAGMA page_size")
            try execute("PRAGMA max_page_count=\(max(16, maximumBytes / Int(pageSize)))")
            try execute("""
                CREATE TABLE IF NOT EXISTS recording_state (
                  singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL,
                  epoch TEXT NOT NULL, reset_pending INTEGER NOT NULL DEFAULT 0,
                  reset_cutoff REAL, checkpoint BLOB);
                CREATE TABLE IF NOT EXISTS lifecycle_event (
                  sequence INTEGER PRIMARY KEY AUTOINCREMENT, payload BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS raw_sample (
                  sequence INTEGER PRIMARY KEY AUTOINCREMENT, epoch TEXT NOT NULL,
                  measurement_key TEXT NOT NULL, sample_id TEXT NOT NULL,
                  received_at REAL NOT NULL, payload BLOB NOT NULL,
                  decision TEXT NOT NULL DEFAULT 'unprocessed', materialized INTEGER NOT NULL DEFAULT 0,
                  UNIQUE(epoch,measurement_key), UNIQUE(epoch,sample_id));
                CREATE INDEX IF NOT EXISTS raw_pending ON raw_sample(epoch,sequence);
                CREATE TABLE IF NOT EXISTS recording_outbox (
                  receipt_key TEXT PRIMARY KEY, epoch TEXT NOT NULL, payload BLOB NOT NULL,
                  created_at REAL NOT NULL, materialized INTEGER NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS outbox_pending ON recording_outbox(epoch,materialized);
                """)
            try execute("INSERT OR IGNORE INTO recording_state(singleton,version,epoch) VALUES(1,1,?)",
                        [.text(UUID().uuidString)])
            guard try scalar("SELECT version FROM recording_state WHERE singleton=1") == 1 else {
                throw Failure.unsupportedVersion
            }
            try protectFiles()
            try? reclaimSpaceLocked()
            try execute("""
                CREATE INDEX IF NOT EXISTS raw_legacy_time ON raw_sample(epoch, \(Self.legacyTime))
                WHERE \(Self.legacyRows)
                """)
        } catch {
            sqlite3_close_v2(db); db = nil
            throw error
        }
    }

    deinit { sqlite3_close_v2(db) }

    func state() throws -> State { try lock.withLock { try readState() } }

    struct MapCursor: Codable, Sendable {
        let epoch: UUID
        let rowID: Int64
        let pending: [String]
        let anchor: String?
    }

    func mapCursor() throws -> MapCursor {
        try lock.withLock {
            let state = try readState()
            guard !state.resetPending else { throw Failure.resetPending }
            let rowID = try scalar("SELECT COALESCE(MAX(rowid),0) FROM recording_outbox")
            let pending = try rows("SELECT receipt_key FROM recording_outbox WHERE materialized=0 LIMIT 10001", []) {
                string($0, 0)
            }
            guard pending.count <= 10000 else { throw Failure.unsupportedVersion }
            let anchor = try rows("SELECT receipt_key FROM recording_outbox WHERE rowid=?", [.int(rowID)]) { string($0, 0) }.first
            return MapCursor(epoch: state.epoch, rowID: rowID, pending: pending, anchor: anchor)
        }
    }

    func mapDrafts(after cursor: MapCursor, maximum: Int = 100000) throws -> [FootprintDraft] {
        try lock.withLock {
            let state = try readState()
            guard !state.resetPending, state.epoch == cursor.epoch else { throw Failure.staleEpoch }
            if cursor.rowID > 0 {
                let anchor = try rows("SELECT receipt_key FROM recording_outbox WHERE rowid=?", [.int(cursor.rowID)]) { string($0, 0) }.first
                guard let anchor, anchor == cursor.anchor else { throw Failure.unsupportedVersion }
            }
            guard try scalar("SELECT COUNT(*) FROM recording_outbox WHERE materialized=0") == 0,
                  try scalar("SELECT COALESCE(MAX(rowid),0) FROM recording_outbox") >= cursor.rowID else {
                throw Failure.unsupportedVersion
            }
            let keys = Set(cursor.pending)
            var drafts = try rows("SELECT payload FROM recording_outbox WHERE epoch=? AND materialized=1 AND rowid>? ORDER BY rowid LIMIT ?",
                [.text(state.epoch.uuidString), .int(cursor.rowID), .int(Int64(maximum + 1))]) {
                    try RecordingCodec.decode(FootprintDraft.self, from: data($0, 0))
                }
            if !keys.isEmpty {
                let existing = try rows("SELECT receipt_key,payload FROM recording_outbox WHERE epoch=? AND materialized=1 AND rowid<=?",
                    [.text(state.epoch.uuidString), .int(cursor.rowID)]) { statement -> FootprintDraft? in
                        guard keys.contains(string(statement, 0)) else { return nil }
                        return try RecordingCodec.decode(FootprintDraft.self, from: data(statement, 1))
                    }
                drafts += existing.compactMap { $0 }
            }
            guard drafts.count <= maximum else { throw Failure.unsupportedVersion }
            return drafts
        }
    }

    private struct Measurement: Encodable {
        let latitude, longitude: Double
        let timestamp: Date
        let altitude, speed, course, horizontalAccuracy, verticalAccuracy: Double
        let source: LocationSampleSource

        init(_ sample: RawLocationSample) {
            latitude = sample.latitude
            longitude = sample.longitude
            timestamp = sample.timestamp
            altitude = sample.altitude
            speed = sample.speed
            course = sample.course
            horizontalAccuracy = sample.horizontalAccuracy
            verticalAccuracy = sample.verticalAccuracy
            source = sample.source
        }

        func key() throws -> String {
            let digest = SHA256.hash(data: try RecordingCodec.encode(self))
            return "v2:" + Data(digest).base64EncodedString()
        }
    }

    private static let legacyRows = "length(measurement_key) = 64 AND json_valid(CAST(payload AS TEXT))"
    private static let legacyTime = "json_extract(CAST(payload AS TEXT), '$.sample.timestamp')"

    private func containsLegacyMeasurement(_ sample: RawLocationSample, key: String, epoch: UUID) throws -> Bool {
        let time = sample.timestamp.timeIntervalSinceReferenceDate
        let statement = try prepare("""
            SELECT payload FROM raw_sample WHERE epoch=? AND \(Self.legacyRows)
            AND \(Self.legacyTime) BETWEEN ? AND ?
            """, [.text(epoch.uuidString), .double(time - 0.001), .double(time + 0.001)])
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return false }
            guard result == SQLITE_ROW else { throw error(result) }
            if let record = try? RecordingCodec.decode(RecordingEnvelope.self, from: data(statement, 0)),
               try Measurement(record.sample).key() == key { return true }
        }
    }

    @discardableResult
    func append(_ envelopes: [RecordingEnvelope], epoch: UUID) throws -> Int {
        try lock.withLock {
            let inserted = try transaction {
                let state = try readState()
                guard !state.resetPending else { throw Failure.resetPending }
                guard state.epoch == epoch else { throw Failure.staleEpoch }
                var count = 0
                for envelope in envelopes {
                    let sample = envelope.sample
                    let key = try Measurement(sample).key()
                    if try containsLegacyMeasurement(sample, key: key, epoch: epoch) { continue }
                    let sampleID = sample.sampleID ?? sample.observationID
                    try execute("""
                        INSERT OR IGNORE INTO raw_sample(epoch,measurement_key,sample_id,received_at,payload)
                        VALUES(?,?,?,?,?)
                        """, [.text(epoch.uuidString), .text(key), .text(sampleID.uuidString),
                              .double(envelope.receivedAt.timeIntervalSince1970),
                              .blob(try RecordingCodec.encode(envelope))])
                    count += Int(sqlite3_changes(db))
                }
                return count
            }
            try protectFiles()
            return inserted
        }
    }

    func pendingRaw(after sequence: Int64, epoch: UUID, limit: Int = 128) throws -> [RawRecord] {
        try lock.withLock {
            try rows("SELECT sequence,payload FROM raw_sample WHERE epoch=? AND sequence>? ORDER BY sequence LIMIT ?",
                [.text(epoch.uuidString), .int(sequence), .int(Int64(max(1, limit)))]) { statement in
                RawRecord(sequence: sqlite3_column_int64(statement, 0),
                    envelope: try RecordingCodec.decode(RecordingEnvelope.self, from: data(statement, 1)))
            }
        }
    }

    func checkpoint(_ value: RecordingCheckpoint, drafts: [FootprintDraft],
                    decisions: [UUID: String], now: Date = Date()) throws {
        try lock.withLock {
            try transaction {
                let state = try readState()
                guard !state.resetPending else { throw Failure.resetPending }
                guard state.epoch == value.epoch else { throw Failure.staleEpoch }
                for (id, decision) in decisions {
                    try execute("UPDATE raw_sample SET decision=?,materialized=? WHERE epoch=? AND sample_id=?",
                        [.text(decision), .int(decision.hasPrefix("rejected:") ? 1 : 0),
                         .text(value.epoch.uuidString), .text(id.uuidString)])
                }
                for draft in drafts {
                    guard let key = draft.recordingReceiptKey else { throw Failure.staleEpoch }
                    try execute("""
                        INSERT OR IGNORE INTO recording_outbox(receipt_key,epoch,payload,created_at)
                        VALUES(?,?,?,?)
                        """, [.text(key), .text(value.epoch.uuidString),
                              .blob(try RecordingCodec.encode(draft)), .double(now.timeIntervalSince1970)])
                }
                try execute("UPDATE recording_state SET checkpoint=? WHERE singleton=1",
                            [.blob(try RecordingCodec.encode(value))])
            }
            try protectFiles()
        }
    }

    func pendingDrafts(limit: Int = 128) throws -> [FootprintDraft] {
        try lock.withLock {
            let state = try readState()
            guard !state.resetPending else { return [] }
            return try rows("""
                SELECT payload FROM recording_outbox WHERE epoch=? AND materialized=0 ORDER BY rowid LIMIT ?
                """, [.text(state.epoch.uuidString), .int(Int64(max(1, limit)))]) {
                    try RecordingCodec.decode(FootprintDraft.self, from: data($0, 0))
                }
        }
    }

    func recordLifecycle(_ event: RecordingLifecycleEvent, checkpoint: RecordingCheckpoint? = nil) throws {
        try lock.withLock {
            try transaction {
                let state = try readState()
                guard !state.resetPending else { throw Failure.resetPending }
                if let checkpoint {
                    guard checkpoint.epoch == state.epoch else { throw Failure.staleEpoch }
                    try execute("UPDATE recording_state SET checkpoint=? WHERE singleton=1",
                                [.blob(try RecordingCodec.encode(checkpoint))])
                }
                try execute("INSERT INTO lifecycle_event(payload) VALUES(?)", [.blob(try RecordingCodec.encode(event))])
                try execute("DELETE FROM lifecycle_event WHERE sequence <= (SELECT MAX(sequence)-2000 FROM lifecycle_event)")
            }
        }
    }

    func pendingDraftCount() throws -> Int {
        try lock.withLock {
            let state = try readState()
            if state.resetPending { return 0 }
            return try rows("SELECT COUNT(*) FROM recording_outbox WHERE epoch=? AND materialized=0",
                [.text(state.epoch.uuidString)]) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        }
    }

    func acknowledge(_ keys: [String]) throws {
        try lock.withLock {
            try transaction {
                let state = try readState()
                guard !state.resetPending else { return }
                for key in keys {
                    guard key.hasPrefix(state.epoch.uuidString + "/"),
                          let sampleID = key.split(separator: "/").dropFirst().first else { continue }
                    try execute("UPDATE recording_outbox SET materialized=1 WHERE receipt_key=? AND epoch=?",
                                [.text(key), .text(state.epoch.uuidString)])
                    try execute("UPDATE raw_sample SET materialized=1 WHERE sample_id=? AND epoch=?",
                                [.text(String(sampleID)), .text(state.epoch.uuidString)])
                }
            }
        }
    }

    @discardableResult
    func beginReset(at now: Date = Date()) throws -> UUID {
        try lock.withLock {
            try transaction {
                let old = try readState()
                if old.resetPending { return old.epoch }
                let epoch = UUID()
                try execute("UPDATE recording_state SET epoch=?,reset_pending=1,reset_cutoff=?,checkpoint=NULL WHERE singleton=1",
                            [.text(epoch.uuidString), .double(now.timeIntervalSince1970)])
                try execute("DELETE FROM recording_outbox")
                try execute("DELETE FROM raw_sample")
                try execute("DELETE FROM lifecycle_event")
                return epoch
            }
        }
    }

    func finishReset() throws {
        try lock.withLock {
            try execute("UPDATE recording_state SET reset_pending=0 WHERE singleton=1")
        }
    }

    func prune(before cutoff: Date) throws {
        try lock.withLock {
            try transaction {
                try execute("DELETE FROM raw_sample WHERE materialized=1 AND received_at<?",
                            [.double(cutoff.timeIntervalSince1970)])
                try execute("DELETE FROM raw_sample WHERE materialized=1 AND decision LIKE 'rejected%' AND received_at<?",
                            [.double(Date().timeIntervalSince1970 - 3_600)])
                try execute("DELETE FROM recording_outbox WHERE materialized=1 AND created_at<?",
                            [.double(cutoff.timeIntervalSince1970)])
            }
            try reclaimSpaceLocked()
        }
    }

    private func reclaimSpaceLocked() throws {
        let limit = try scalar("PRAGMA max_page_count")
        let used = try scalar("PRAGMA page_count") - scalar("PRAGMA freelist_count")
        guard limit > 0, used * 10 > limit * 6 else { return }
        let rawDone = try scalar("SELECT COUNT(*) FROM raw_sample WHERE materialized=1")
        let outboxDone = try scalar("SELECT COUNT(*) FROM recording_outbox WHERE materialized=1")
        try transaction {
            try execute("DELETE FROM raw_sample WHERE sequence IN (SELECT sequence FROM raw_sample WHERE materialized=1 ORDER BY sequence LIMIT ?)",
                        [.int(max(1, rawDone / 2))])
            try execute("DELETE FROM recording_outbox WHERE rowid IN (SELECT rowid FROM recording_outbox WHERE materialized=1 ORDER BY created_at LIMIT ?)",
                        [.int(max(1, outboxDone / 2))])
        }
    }

    private func readState() throws -> State {
        let states = try rows("SELECT epoch,reset_pending,reset_cutoff,checkpoint FROM recording_state WHERE singleton=1", []) { statement in
            guard let epoch = UUID(uuidString: string(statement, 0)) else { throw Failure.unsupportedVersion }
            return State(epoch: epoch, resetPending: sqlite3_column_int(statement, 1) != 0,
                resetCutoff: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                checkpoint: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : data(statement, 3))
        }
        guard let state = states.first else { throw Failure.unsupportedVersion }
        return state
    }

    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String, _ values: [Value] = []) throws {
        if values.isEmpty {
            let result = sqlite3_exec(db, sql, nil, nil, nil)
            guard result == SQLITE_OK else { throw error(result) }
            return
        }
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw error(result) }
    }

    private func rows<T>(_ sql: String, _ values: [Value],
                         _ map: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var result: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw error(step) }
            result.append(try map(statement))
        }
    }

    private func scalar(_ sql: String) throws -> Int64 {
        try rows(sql, []) { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw error(result) }
        do {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case .text(let text):
                    result = text.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) }
                case .blob(let data):
                    result = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress,
                                                                     Int32($0.count), transient) }
                case .int(let int): result = sqlite3_bind_int64(statement, index, int)
                case .double(let double): result = sqlite3_bind_double(statement, index, double)
                }
                guard result == SQLITE_OK else { throw error(result) }
            }
            return statement
        } catch { sqlite3_finalize(statement); throw error }
    }

    private func error(_ code: Int32) -> Failure {
        .sqlite(code, db.map { String(cString: sqlite3_errmsg($0)) } ?? "Journal unavailable")
    }

    private func data(_ statement: OpaquePointer, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private func string(_ statement: OpaquePointer, _ column: Int32) -> String {
        String(cString: sqlite3_column_text(statement, column))
    }

    private func protectFiles() throws {
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { try protect(file) }
        }
    }

    private func protect(_ file: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                             ofItemAtPath: file.path)
        #endif
    }
}
