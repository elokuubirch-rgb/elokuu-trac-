import Foundation
import SwiftData

/// Page-local model contexts bound live SwiftData objects to 5,000 rows.
/// Cancellation is observed between fetches and before committing UI state.
enum FootprintReadProjection {
    static let pageSize = 5_000
    static func load(container: ModelContainer, interval: DateInterval? = nil) throws -> (
        snapshots: [FootprintSnapshot], originalPointIDs: [String], rowCount: Int
    ) {
        var snapshots: [FootprintSnapshot] = [], identifiers: [String] = []
        var offset = 0, pool = FootprintSnapshotMetadataPool()
        while true {
            try Task.checkCancellation()
            let count = try autoreleasepool { () throws -> Int in
                let context = ModelContext(container)
                context.autosaveEnabled = false
                var descriptor = FetchDescriptor<FootprintPoint>(sortBy: [
                    SortDescriptor(\.timestamp), SortDescriptor(\.latitude),
                    SortDescriptor(\.longitude), SortDescriptor(\.sourceRaw)])
                if let interval {
                    let start = interval.start, end = interval.end
                    descriptor.predicate = #Predicate { $0.timestamp >= start && $0.timestamp < end }
                }
                descriptor.fetchLimit = pageSize; descriptor.fetchOffset = offset
                let rows = try context.fetch(descriptor)
                for row in rows {
                    let metadata = pool.metadata(source: row.sourceRaw,
                        trajectoryID: row.trajectoryID, sessionID: row.sessionID,
                        segmentID: row.segmentID, isSuppressedDuplicate: false, suppressedBySource: nil,
                        connectionEligible: row.horizontalAccuracy.map { $0.isFinite && $0 >= 0 && $0 <= TrackConnectionPolicy.maximumConnectionAccuracy } ?? true)
                    snapshots.append(FootprintSnapshot(lat: row.latitude, lon: row.longitude,
                        t: row.timestamp, metadata: metadata))
                    identifiers.append(TrajectorySampleIdentity.footprint(source: row.sourceRaw,
                        latitude: row.latitude, longitude: row.longitude, timestamp: row.timestamp))
                }
                return rows.count
            }
            offset += count
            if count < pageSize { break }
        }
        try Task.checkCancellation()
        return (snapshots, identifiers, offset)
    }
}
