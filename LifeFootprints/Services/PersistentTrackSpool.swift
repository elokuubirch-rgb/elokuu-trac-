import Foundation

/// Bounded per-observation journal. Durable generations invalidate old records before cleanup.
final class PersistentTrackSpool: @unchecked Sendable {
    struct Status: Sendable {
        let pendingCount: Int
        let bytes: Int
        let lastError: String?
        let lastSavedAt: Date?
    }
    private struct Header: Codable {
        let version: Int
        let generation: UUID
        var lastSavedAt: Date? = nil
    }
    private struct Entry: Codable {
        let generation: UUID
        let sequence: UInt64
        let draft: FootprintDraft
    }
    private struct Legacy: Codable { let schemaVersion: Int; let drafts: [FootprintDraft] }

    static let shared = PersistentTrackSpool(url: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("pending-track-points-v1.plist"))

    private let url: URL
    private var directory: URL { url.appendingPathExtension("journal") }
    private var headerURL: URL { directory.appendingPathComponent("generation.json") }
    private let manager: FileManager
    private let maximumRecords: Int
    private let maximumBytes: Int
    private let lock = NSLock()
    private var generation = UUID()
    private var entries: [Entry] = []
    private var captureIDs = Set<String>()
    private var nextSequence: UInt64 = 0
    private var diskBytes = 0
    private var error: String?
    private var lastSavedAt: Date?

    init(url: URL, manager: FileManager = .default,
         maximumRecords: Int = 50_000, maximumBytes: Int = 64 * 1_024 * 1_024) {
        self.url = url
        self.manager = manager
        self.maximumRecords = max(1, maximumRecords)
        self.maximumBytes = max(1_024, maximumBytes)
        do { try load() } catch { entries = []; self.error = "journalUnreadable" }
    }

    var pending: [FootprintDraft] { lock.withLock { entries.map(\.draft) } }
    var status: Status {
        lock.withLock { Status(pendingCount: entries.count, bytes: diskBytes,
                              lastError: error, lastSavedAt: lastSavedAt) }
    }

    @discardableResult
    func append(_ draft: FootprintDraft) -> Bool { enqueue(draft) != nil }

    func enqueue(_ draft: FootprintDraft) -> FootprintDraft? {
        lock.withLock {
            do {
                guard GeoMath.isValid(latitude: draft.latitude, longitude: draft.longitude),
                      draft.timestamp.timeIntervalSince1970.isFinite else { error = "invalidObservation"; return nil }
                guard error != "journalUnreadable" else { return nil }
                try ensureCurrentGeneration()
                guard entries.count < maximumRecords, nextSequence < UInt64.max else { error = "journalFull"; return nil }
                var accepted = draft
                accepted.captureID = accepted.captureID ?? UUID().uuidString
                guard UUID(uuidString: accepted.captureID!) != nil else { error = "invalidCaptureID"; return nil }
                guard !captureIDs.contains(accepted.captureID!) else { error = "duplicateCapture"; return nil }
                let entry = Entry(generation: generation, sequence: nextSequence, draft: accepted)
                let data = try JSONEncoder().encode(entry)
                guard diskBytes + data.count <= maximumBytes else { error = "journalFull"; return nil }
                try write(data, to: file(for: entry))
                entries.append(entry)
                captureIDs.insert(accepted.captureID!)
                nextSequence += 1
                diskBytes += data.count
                error = nil
                return accepted
            } catch { self.error = "journalWriteFailed"; return nil }
        }
    }

    @discardableResult
    func acknowledge(_ committed: [FootprintDraft]) -> Bool {
        lock.withLock {
            do {
                try ensureCurrentGeneration()
                guard !committed.isEmpty, entries.map(\.draft).starts(with: committed) else { return false }
                let now = Date()
                var header = Header(version: 2, generation: generation)
                header.lastSavedAt = now
                try write(try JSONEncoder().encode(header), to: headerURL)
                lastSavedAt = now
                for entry in entries.prefix(committed.count) {
                    let file = file(for: entry)
                    if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
                }
                for draft in committed { if let id = draft.captureID { captureIDs.remove(id) } }
                entries.removeFirst(committed.count)
                diskBytes = try byteCount()
                error = nil
                return true
            } catch { self.error = "journalAckFailed"; return false }
        }
    }

    @discardableResult
    func removeAll() -> Bool {
        lock.withLock {
            do {
                if error != "journalUnreadable" { try ensureCurrentGeneration() }
                let replacement = UUID()
                try write(try JSONEncoder().encode(Header(version: 2, generation: replacement)), to: headerURL)
                generation = replacement
                entries = []
                captureIDs = []
                nextSequence = 0
                lastSavedAt = nil
                for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where file.lastPathComponent != "generation.json" && file.pathExtension == "json" {
                    try? manager.removeItem(at: file)
                }
                if manager.fileExists(atPath: url.path) { try? manager.removeItem(at: url) }
                diskBytes = try byteCount()
                error = nil
                return true
            } catch { self.error = "journalResetFailed"; return false }
        }
    }

    private func ensureCurrentGeneration() throws {
        if manager.fileExists(atPath: headerURL.path) {
            let header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: headerURL))
            guard header.version == 2, header.generation == generation else { throw CocoaError(.fileWriteUnknown) }
        } else {
            guard entries.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try write(try JSONEncoder().encode(Header(version: 2, generation: generation)), to: headerURL)
            diskBytes = try byteCount()
        }
    }

    private func load() throws {
        if manager.fileExists(atPath: headerURL.path) {
            let header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: headerURL))
            guard header.version == 2 else { throw CocoaError(.fileReadCorruptFile) }
            generation = header.generation
            lastSavedAt = header.lastSavedAt
            let filenames = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            diskBytes = try byteCount()
            let currentFiles = filenames.filter { $0.lastPathComponent.hasPrefix(generation.uuidString + "--") }
            guard currentFiles.count <= maximumRecords, diskBytes <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            for file in currentFiles {
                let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
                guard entry.generation == generation, let id = entry.draft.captureID, UUID(uuidString: id) != nil,
                      file.lastPathComponent == self.file(for: entry).lastPathComponent,
                      GeoMath.isValid(latitude: entry.draft.latitude, longitude: entry.draft.longitude),
                      entry.draft.timestamp.timeIntervalSince1970.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                entries.append(entry)
            }
            entries.sort { $0.sequence < $1.sequence }
            captureIDs = Set(entries.compactMap(\.draft.captureID))
            guard entries.count <= maximumRecords,
                  Set(entries.compactMap(\.draft.captureID)).count == entries.count,
                  Set(entries.map(\.sequence)).count == entries.count,
                  entries.last?.sequence != UInt64.max else { throw CocoaError(.fileReadCorruptFile) }
            nextSequence = (entries.last?.sequence).map { $0 + 1 } ?? 0
            diskBytes = try byteCount()
            guard diskBytes <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        } else if manager.fileExists(atPath: directory.path) {
            throw CocoaError(.fileReadCorruptFile)
        } else if manager.fileExists(atPath: url.path) {
            try migrateLegacy()
        }
    }

    private func migrateLegacy() throws {
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= maximumBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        let legacy = try PropertyListDecoder().decode(Legacy.self, from: Data(contentsOf: url))
        guard legacy.schemaVersion == 1, legacy.drafts.count <= maximumRecords else { throw CocoaError(.fileReadCorruptFile) }
        let staging = url.deletingLastPathComponent().appendingPathComponent("Track-journal-migration-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        var migrated: [Entry] = []
        for (index, original) in legacy.drafts.enumerated() {
            guard GeoMath.isValid(latitude: original.latitude, longitude: original.longitude),
                  original.timestamp.timeIntervalSince1970.isFinite else { throw CocoaError(.fileReadCorruptFile) }
            var draft = original
            draft.captureID = draft.captureID ?? UUID().uuidString
            guard UUID(uuidString: draft.captureID!) != nil else { throw CocoaError(.fileReadCorruptFile) }
            draft.legacyJournalReplay = original.captureID == nil
            let entry = Entry(generation: generation, sequence: UInt64(index), draft: draft)
            let data = try JSONEncoder().encode(entry)
            diskBytes += data.count
            guard diskBytes <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            try write(data, to: staging.appendingPathComponent(file(for: entry).lastPathComponent))
            migrated.append(entry)
        }
        try write(try JSONEncoder().encode(Header(version: 2, generation: generation)), to: staging.appendingPathComponent("generation.json"))
        try manager.moveItem(at: staging, to: directory)
        entries = migrated
        captureIDs = Set(migrated.compactMap(\.draft.captureID))
        nextSequence = UInt64(migrated.count)
        try? manager.removeItem(at: url)
    }

    private func file(for entry: Entry) -> URL {
        directory.appendingPathComponent("\(entry.generation.uuidString)--\(entry.sequence)--\(entry.draft.captureID ?? "invalid").json")
    }

    private func byteCount() throws -> Int {
        try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    private func write(_ data: Data, to file: URL) throws {
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
