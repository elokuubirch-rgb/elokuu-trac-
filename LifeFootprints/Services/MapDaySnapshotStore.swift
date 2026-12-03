import Foundation

/// An exact selected-day projection plus complete source context. The durable
/// recording outbox supplies acknowledged GPS additions while the map was closed.
/// This is disposable display data, never a source for statistics or recovery.
final class MapDaySnapshotStore: @unchecked Sendable {
    static let shared = MapDaySnapshotStore(url: support.appendingPathComponent("map-day-snapshot-v1.plist"))
    static let journalURL = support.appendingPathComponent("Recording/location-journal-v1.sqlite")
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private let url: URL
    private let lock = NSLock()
    private static let maximumPoints = 100000
    private static let maximumBytes = 32 * 1024 * 1024
    private struct Entry: Codable {
        let schema: Int
        let source: String
        let geometry: Int
        let interval: DateInterval
        let timezone: String
        let savedAt: Date
        let trajectoryRevision: Int
        let placeRevision: Int
        let safety: Int
        let inputs: Int
        let cursor: LocationJournal.MapCursor?
        let raw: [MapDisplaySnapshot.Point]
        let gps: [TrajectorySample]
        let others: [Trajectory]
    }

    init(url: URL) { self.url = url }
    private var source: String { AppBuildInfo.current.manifest?.sourceSHA256 ?? "unmarked-day-projection-v1" }

    func save(_ result: MapBootstrapSnapshotLoader.Result, revision: DataRevisionSnapshot,
              safety: Int, inputs: Int, cursor: LocationJournal.MapCursor?,
              now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard let sources = result.sources,
              let day = calendar.dateInterval(of: .day, for: result.interval.start),
              day == result.interval,
              result.rawPoints.count + sources.gps.count + sources.others.reduce(0, { $0 + $1.segments.reduce(0, { $0 + $1.points.count }) }) <= Self.maximumPoints else { return false }
        let entry = Entry(schema: 1, source: source, geometry: PersistentTrajectoryCache.geometryPresentationVersion,
            interval: result.interval, timezone: calendar.timeZone.identifier, savedAt: now,
            trajectoryRevision: revision.trajectory, placeRevision: revision.place, safety: safety, inputs: inputs,
            cursor: cursor, raw: result.rawPoints.map(MapDisplaySnapshot.Point.init),
            gps: sources.gps, others: sources.others)
        return lock.withLock {
            do {
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                let data = try encoder.encode(entry)
                guard data.count <= Self.maximumBytes else { return false }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
                var file = url; var resources = URLResourceValues(); resources.isExcludedFromBackup = true
                try file.setResourceValues(resources)
                return true
            } catch { return false }
        }
    }

    func load(interval: DateInterval, revision: DataRevisionSnapshot, safety: Int, inputs: Int,
              journal: LocationJournal?, now: Date = Date(),
              calendar: Calendar = .autoupdatingCurrent) throws -> MapBootstrapSnapshotLoader.Result? {
        let entry: Entry? = lock.withLock {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maximumBytes, let data = try? Data(contentsOf: url),
                  let decoded = try? PropertyListDecoder().decode(Entry.self, from: data) else { return nil }
            return decoded
        }
        guard let entry, entry.schema == 1, entry.source == source,
              entry.geometry == PersistentTrajectoryCache.geometryPresentationVersion,
              entry.interval == interval, entry.timezone == calendar.timeZone.identifier,
              entry.safety == safety, entry.inputs == inputs,
              now.timeIntervalSince(entry.savedAt) >= 0, now.timeIntervalSince(entry.savedAt) < 2 * 86400,
              entry.trajectoryRevision <= revision.trajectory, entry.placeRevision <= revision.place,
              entry.raw.count + entry.gps.count + entry.others.reduce(0, { $0 + $1.segments.reduce(0, { $0 + $1.points.count }) }) <= Self.maximumPoints else { return nil }
        try Task.checkCancellation()
        var raw = entry.raw.map(\.snapshot), gps = entry.gps
        if let cursor = entry.cursor, let journal {
            let state = try journal.state()
            guard !state.resetPending, state.epoch == cursor.epoch else { return nil }
        }
        guard raw.allSatisfy({ GeoMath.isValid(latitude: $0.lat, longitude: $0.lon)
            && $0.t.timeIntervalSince1970.isFinite && $0.t >= interval.start && $0.t < interval.end }) else { return nil }
        guard gps.allSatisfy({ GeoMath.isValid(latitude: $0.latitude, longitude: $0.longitude)
            && $0.timestamp.timeIntervalSince1970.isFinite }),
            entry.others.allSatisfy({ trajectory in
                trajectory.startTime.timeIntervalSince1970.isFinite && trajectory.endTime.timeIntervalSince1970.isFinite
                && trajectory.segments.allSatisfy { segment in segment.points.allSatisfy {
                    GeoMath.isValid(latitude: $0.latitude, longitude: $0.longitude) && $0.timestamp.timeIntervalSince1970.isFinite
                } }
            }) else { return nil }
        if entry.trajectoryRevision != revision.trajectory || entry.placeRevision != revision.place {
            guard revision.trajectory - entry.trajectoryRevision == revision.place - entry.placeRevision,
                  let cursor = entry.cursor, let journal else { return nil }
            let additions = try journal.mapDrafts(after: cursor)
            guard !additions.isEmpty, additions.allSatisfy({ $0.source == "gps"
                && $0.sessionID != nil && $0.recordingReceiptKey != nil
                && $0.timestamp.timeIntervalSince1970.isFinite
                && GeoMath.isValid(latitude: $0.latitude, longitude: $0.longitude) }) else { return nil }
            var ids = Set(gps.map(\.id))
            var rawIDs = Set(raw.map { TrajectorySampleIdentity.footprint(source: $0.source,
                latitude: $0.lat, longitude: $0.lon, timestamp: $0.t) })
            // A newly materialized session may begin before midnight. Keep its
            // source context for canonical resolution, while raw display stays
            // strictly inside the selected day.
            let sessions = Set(gps.compactMap(\.sessionID)).union(additions.filter {
                $0.timestamp >= interval.start && $0.timestamp < interval.end
            }.compactMap(\.sessionID))
            for draft in additions {
                let inside = draft.timestamp >= interval.start && draft.timestamp < interval.end
                guard inside || draft.sessionID.map({ sessions.contains($0) }) == true else { continue }
                let id = TrajectorySampleIdentity.footprint(source: "gps", latitude: draft.latitude,
                    longitude: draft.longitude, timestamp: draft.timestamp)
                if ids.insert(id).inserted {
                    gps.append(TrajectorySample(id: id, source: .coreLocation, sourceIdentifier: "gps",
                        sessionID: draft.sessionID, segmentID: draft.segmentID,
                        latitude: draft.latitude, longitude: draft.longitude, timestamp: draft.timestamp,
                        altitude: draft.altitude, horizontalAccuracy: draft.horizontalAccuracy,
                        speed: draft.speed, course: draft.course))
                }
                if inside, rawIDs.insert(id).inserted {
                    raw.append(FootprintSnapshot(lat: draft.latitude, lon: draft.longitude, t: draft.timestamp,
                        source: "gps", trajectoryID: draft.trajectoryID, sessionID: draft.sessionID, segmentID: draft.segmentID,
                        connectionEligible: draft.horizontalAccuracy.map { $0 <= TrackConnectionPolicy.maximumConnectionAccuracy } ?? true))
                }
            }
        }
        guard raw.count + gps.count + entry.others.reduce(0, { $0 + $1.segments.reduce(0, { $0 + $1.points.count }) }) <= Self.maximumPoints else { return nil }
        raw.sort { $0.t < $1.t }
        try Task.checkCancellation()
        var result = MapBootstrapSnapshotLoader.materialize(raw: raw,
            sources: .init(gps: gps, others: entry.others), interval: interval)
        result.dayCacheHit = true
        return result
    }
}
