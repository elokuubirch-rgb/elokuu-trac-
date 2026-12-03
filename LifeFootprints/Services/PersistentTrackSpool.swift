import Foundation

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
    private var verifiedHeaderStamp: Date?
    private var directoryReady = false

    init(url: URL, manager: FileManager = .default,
         maximumRecords: Int = 50_000, maximumBytes: Int = 64 * 1_024 * 1_024) {
        self.url = url
        self.manager = manager
        self.maximumRecords = max(1, maximumRecords)
        self.maximumBytes = max(1_024, maximumBytes)
        do { try load() } catch { quarantine() }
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
                if error != "journalQuarantined" { error = nil }
                return accepted
            } catch { self.error = "journalWriteFailed"; return nil }
        }
    }

    @discardableResult
    func acknowledge(_ committed: [FootprintDraft]) -> Bool {
        lock.withLock {
            do {
                try ensureCurrentGeneration()
                guard !committed.isEmpty else { return false }
                let ids = Set(committed.compactMap(\.captureID))
                let doomed = entries.filter { $0.draft.captureID.map(ids.contains) == true }
                let now = Date()
                var header = Header(version: 2, generation: generation)
                header.lastSavedAt = now
                if (try? write(try JSONEncoder().encode(header), to: headerURL)) != nil {
                    lastSavedAt = now
                    verifiedHeaderStamp = headerStamp()
                }
                for entry in doomed { try? manager.removeItem(at: file(for: entry)) }
                captureIDs.subtract(ids)
                entries.removeAll { $0.draft.captureID.map(ids.contains) == true }
                diskBytes = (try? byteCount()) ?? diskBytes
                error = nil
                return true
            } catch { self.error = "journalAckFailed"; return false }
        }
    }

    @discardableResult
    func removeAll() -> Bool {
        lock.withLock {
            do {
                try ensureCurrentGeneration()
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
                verifiedHeaderStamp = headerStamp()
                diskBytes = try byteCount()
                error = nil
                return true
            } catch { self.error = "journalResetFailed"; return false }
        }
    }

    private func headerStamp() -> Date? {
        (try? manager.attributesOfItem(atPath: headerURL.path))?[.modificationDate] as? Date
    }

    private func ensureCurrentGeneration() throws {
        if manager.fileExists(atPath: headerURL.path) {
            if let stamp = headerStamp(), stamp == verifiedHeaderStamp { return }
            let header = try JSONDecoder().decode(Header.self, from: Data(contentsOf: headerURL))
            guard header.version == 2, header.generation == generation else { throw CocoaError(.fileWriteUnknown) }
            verifiedHeaderStamp = headerStamp()
        } else {
            guard entries.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try write(try JSONEncoder().encode(Header(version: 2, generation: generation)), to: headerURL)
            verifiedHeaderStamp = headerStamp()
            diskBytes = try byteCount()
        }
    }

    private func quarantine() {
        let suffix = ".bad-" + UUID().uuidString
        for item in [directory, url] where manager.fileExists(atPath: item.path) {
            try? manager.moveItem(at: item, to: item.deletingLastPathComponent()
                .appendingPathComponent(item.lastPathComponent + suffix))
        }
        entries = []
        captureIDs = []
        nextSequence = 0
        diskBytes = 0
        lastSavedAt = nil
        verifiedHeaderStamp = nil
        directoryReady = false
        generation = UUID()
        if manager.fileExists(atPath: headerURL.path) {
            try? write(try JSONEncoder().encode(Header(version: 2, generation: generation)), to: headerURL)
            verifiedHeaderStamp = headerStamp()
        }
        error = "journalQuarantined"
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
            var seenIDs = Set<String>()
            var seenSequences = Set<UInt64>()
            var skipped = 0
            for file in currentFiles {
                guard let data = try? Data(contentsOf: file),
                      let entry = try? JSONDecoder().decode(Entry.self, from: data),
                      entry.generation == generation, let id = entry.draft.captureID, UUID(uuidString: id) != nil,
                      file.lastPathComponent == self.file(for: entry).lastPathComponent,
                      GeoMath.isValid(latitude: entry.draft.latitude, longitude: entry.draft.longitude),
                      entry.draft.timestamp.timeIntervalSince1970.isFinite,
                      entry.sequence != UInt64.max,
                      seenIDs.insert(id).inserted, seenSequences.insert(entry.sequence).inserted else {
                    skipped += 1
                    continue
                }
                entries.append(entry)
            }
            entries.sort { $0.sequence < $1.sequence }
            captureIDs = seenIDs
            if skipped > 0 { error = "journalEntriesSkipped" }
            nextSequence = (entries.last?.sequence).map { $0 + 1 } ?? 0
            diskBytes = try byteCount()
            guard diskBytes <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            verifiedHeaderStamp = headerStamp()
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
            .filter { $0.lastPathComponent == "generation.json" || $0.lastPathComponent.hasPrefix(generation.uuidString + "--") }
            .reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    private func write(_ data: Data, to file: URL) throws {
        if !directoryReady {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            directoryReady = true
        }
        do {
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            directoryReady = false
            throw error
        }
    }
}
