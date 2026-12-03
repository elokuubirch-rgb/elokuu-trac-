import Foundation

/// Timing and state only. No location, photo identifiers, or free-text errors.
struct RecordingDiagnosticEvent: Codable, Sendable {
    let schema: Int
    let at: Double
    let uptime: Double
    let runID: String
    let processID: Int32
    let buildNumber: String
    let stage: String
    let batchID: String?
    let values: [String: Double]
    let flags: [String: Bool]
    let labels: [String: String]
}

struct RecordingDiagnosticBatch: Sendable {
    let id: String
    let receivedUptime: Double
}

/// Best-effort bounded diagnostics. File I/O never runs on the receiving thread.
/// Overflow/failure drops diagnostics only, never location samples.
final class RecordingDiagnostics: @unchecked Sendable {
    static let shared = RecordingDiagnostics(directory: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Recording/Diagnostics", isDirectory: true))

    private let directory: URL
    private let queue = DispatchQueue(label: "Trace.recording-diagnostics", qos: .utility)
    private let lock = NSLock()
    private let clock: @Sendable () -> Double
    let runIdentifier: UUID
    private let buildNumber: String
    private let maximumFileBytes: Int
    private let maximumFiles: Int
    private let maximumPending: Int
    private var pending = 0
    private var dropped = 0
    private var lastRecorded: [String: Double] = [:]
    private var lastReceipt: [String: Double] = [:]
    // Observation time is independent of receipt cadence. Delayed/repeated fixes
    // must not move the watermark backwards or contaminate a different source.
    private var newestMeasurementBySource: [String: Date] = [:]
    // Only accessed on queue.
    private var handle: FileHandle?
    private var bytes = 0
    private var writes = 0

    init(directory: URL, runID: UUID = UUID(), maximumFileBytes: Int = 2 * 1024 * 1024,
         maximumFiles: Int = 4, maximumPending: Int = 128,
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.directory = directory; self.runIdentifier = runID
        self.maximumFileBytes = max(1024, maximumFileBytes)
        self.maximumFiles = max(1, min(4, maximumFiles))
        self.maximumPending = max(1, maximumPending); self.clock = clock
        buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    deinit { try? handle?.close() }

    var droppedEventCount: Int { lock.withLock { dropped } }

    func beginBatch(source: String, count: Int, newestMeasurement: Date?) -> RecordingDiagnosticBatch? {
        guard count > 0 else { return nil }
        let now = clock()
        let observed = newestMeasurement.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
        let wallNow = Date()
        let future = observed.map { $0.timeIntervalSince(wallNow) > 5 } ?? false
        let measurement = future ? nil : observed
        let timing = lock.withLock { () -> (receiptGap: Double?, measurementDelta: Double?) in
            let gap = lastReceipt[source].map { max(0, now - $0) }
            lastReceipt[source] = now
            let delta = measurement.flatMap { value in newestMeasurementBySource[source].map { value.timeIntervalSince($0) } }
            if let measurement, newestMeasurementBySource[source].map({ measurement > $0 }) ?? true {
                newestMeasurementBySource[source] = measurement
            }
            return (gap, delta)
        }
        let age = observed.map { wallNow.timeIntervalSince($0) }
        let futureTrace = future && admitSample(key: "future:" + source, interval: 30)
        let force = (timing.receiptGap ?? 0) > 30 || (age ?? 0) > 5
            || (timing.measurementDelta ?? 0) > 30 || (timing.measurementDelta ?? 0) < 0 || futureTrace
        guard admitSample(key: "batch:" + source, interval: 30, force: force) else { return nil }
        let trace = RecordingDiagnosticBatch(id: UUID().uuidString, receivedUptime: now)
        var values = ["count": Double(count)]
        if let gap = timing.receiptGap { values["receiptGapSeconds"] = gap }
        if let delta = timing.measurementDelta {
            values["measurementDeltaSeconds"] = delta
            values["measurementAdvanceSeconds"] = max(0, delta)
        }
        if let age { values["newestMeasurementAgeSeconds"] = age }
        if let observed { values["newestMeasurementAt"] = observed.timeIntervalSince1970 }
        record("callbackEntered", batchID: trace.id, values: values,
            flags: ["futureMeasurement": future, "repeatedMeasurement": timing.measurementDelta == 0,
                    "outOfOrderMeasurement": (timing.measurementDelta ?? 0) < 0],
            labels: ["source": source])
        return trace
    }

    @discardableResult
    func admitSample(key: String, interval: Double = 30, force: Bool = false) -> Bool {
        lock.withLock {
            let now = clock()
            guard force || now - (lastRecorded[key] ?? -.infinity) >= interval else { return false }
            lastRecorded[key] = now
            return true
        }
    }

    func record(_ stage: String, batchID: String? = nil,
                values: [String: Double] = [:], flags: [String: Bool] = [:], labels: [String: String] = [:]) {
        let allowed = lock.withLock { () -> Bool in
            guard pending < maximumPending else { dropped += 1; return false }
            pending += 1; return true
        }
        guard allowed else { return }
        let event = RecordingDiagnosticEvent(schema: 2, at: Date().timeIntervalSince1970,
            uptime: clock(), runID: runIdentifier.uuidString, processID: ProcessInfo.processInfo.processIdentifier,
            buildNumber: buildNumber, stage: stage, batchID: batchID,
            values: values.filter { $0.value.isFinite }, flags: flags, labels: labels)
        queue.async { [self] in
            defer { lock.withLock { pending -= 1 } }
            do {
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                var data = try encoder.encode(event); data.append(0x0a)
                guard data.count <= min(8192, maximumFileBytes) else {
                    lock.withLock { dropped += 1 }; return
                }
                try openIfNeeded()
                if bytes + data.count > maximumFileBytes { try rotate(); try openIfNeeded() }
                try handle?.write(contentsOf: data)
                bytes += data.count; writes += 1
                if writes.isMultiple(of: 64) { pruneOldFiles() }
            } catch {
                try? handle?.close(); handle = nil
                lock.withLock { dropped += 1 }
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                try? handle?.synchronize()
                continuation.resume()
            }
        }
    }

    func events() async -> [RecordingDiagnosticEvent] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let decoder = JSONDecoder()
                let rows = (0..<maximumFiles).reversed().flatMap { index -> [RecordingDiagnosticEvent] in
                    guard let data = try? Data(contentsOf: file(index)) else { return [] }
                    return data.split(separator: 0x0a).compactMap {
                        try? decoder.decode(RecordingDiagnosticEvent.self, from: Data($0))
                    }
                }
                continuation.resume(returning: rows)
            }
        }
    }

    private func file(_ index: Int) -> URL {
        directory.appendingPathComponent("runtime-\(index).jsonl")
    }

    private func openIfNeeded() throws {
        guard handle == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var resource = URLResourceValues(); resource.isExcludedFromBackup = true
        try? url.setResourceValues(resource)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                             ofItemAtPath: directory.path)
        #endif
        pruneOldFiles()
        if !FileManager.default.fileExists(atPath: file(0).path) {
            guard FileManager.default.createFile(atPath: file(0).path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                             ofItemAtPath: file(0).path)
        #endif
        handle = try FileHandle(forWritingTo: file(0))
        bytes = Int(try handle!.seekToEnd())
        // A killed process may leave an incomplete last JSON line. Start the
        // next event on a new line so only that incomplete event is discarded.
        if bytes > 0 {
            let reader = try FileHandle(forReadingFrom: file(0))
            defer { try? reader.close() }
            try reader.seek(toOffset: UInt64(bytes - 1))
            if try reader.read(upToCount: 1) != Data([0x0a]) {
                try handle?.write(contentsOf: Data([0x0a])); bytes += 1
            }
        }
    }

    private func rotate() throws {
        try handle?.close(); handle = nil
        let fm = FileManager.default
        if fm.fileExists(atPath: file(maximumFiles - 1).path) { try fm.removeItem(at: file(maximumFiles - 1)) }
        if maximumFiles > 1 {
            for index in stride(from: maximumFiles - 2, through: 0, by: -1) {
                if fm.fileExists(atPath: file(index).path) { try fm.moveItem(at: file(index), to: file(index + 1)) }
            }
        }
        bytes = 0
    }

    private func pruneOldFiles() {
        let cutoff = Date().addingTimeInterval(-3 * 86400)
        for index in 0..<maximumFiles {
            if index == 0, handle != nil { continue }
            if let date = try? file(index).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < cutoff { try? FileManager.default.removeItem(at: file(index)) }
        }
    }
}

/// Observes execution opportunity; it cannot wake a suspended process.
final class RecordingExecutionMonitor: @unchecked Sendable {
    private let diagnostics: RecordingDiagnostics
    private let queue = DispatchQueue(label: "Trace.execution-observation", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var mainPending = false
    private var lastWorkerUptime: Double?

    init(diagnostics: RecordingDiagnostics) { self.diagnostics = diagnostics }
    deinit { timer?.cancel() }

    func setEnabled(_ enabled: Bool, interval: Double = 30) {
        lock.withLock {
            guard enabled != (timer != nil) else { return }
            generation &+= 1; mainPending = false; lastWorkerUptime = nil
            timer?.cancel(); timer = nil
            guard enabled else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            let token = generation
            source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(3))
            source.setEventHandler { [weak self] in self?.observe(token: token) }
            timer = source; source.resume()
        }
    }

    /// Also permits an explicit execution observation at a lifecycle boundary.
    func sampleNow() {
        let token = lock.withLock { generation }
        observe(token: token)
    }

    private func observe(token: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        let result = lock.withLock { () -> (Double?, Bool)? in
            guard token == generation, timer != nil else { return nil }
            let gap = lastWorkerUptime.map { max(0, now - $0) }
            lastWorkerUptime = now
            let scheduleMain = !mainPending
            if scheduleMain { mainPending = true }
            return (gap, scheduleMain)
        }
        guard let result else { return }
        diagnostics.record("workerPulse", values: result.0.map { ["workerGapSeconds": $0] } ?? [:],
                           flags: ["mainProbeAlreadyPending": !result.1])
        guard result.1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let valid = self.lock.withLock { () -> Bool in
                guard token == self.generation, self.timer != nil else { return false }
                self.mainPending = false; return true
            }
            if valid {
                self.diagnostics.record("mainPulse", values: ["mainQueueDelaySeconds":
                    max(0, ProcessInfo.processInfo.systemUptime - now)])
            }
        }
    }
}
