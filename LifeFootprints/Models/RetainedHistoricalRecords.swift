import Foundation
import SwiftData

// These declarations match the V4/V5 versions previously installed on Birch.
// Keep their persisted fields frozen even while the corresponding UI is deferred.
@Model final class ReviewHistoryRecord {
    @Attribute(.unique) var localIdentifier: String
    var lastReviewedAt: Double?
    var reviewCount: Int

    init(localIdentifier: String, lastReviewedAt: Double? = nil, reviewCount: Int = 0) {
        self.localIdentifier = localIdentifier
        self.lastReviewedAt = lastReviewedAt
        self.reviewCount = reviewCount
    }
}

@Model final class ReviewHistoryMigrationCheckpoint {
    @Attribute(.unique) var key: String
    var completedAt: Date

    init(key: String = "legacy-v1", completedAt: Date = Date()) {
        self.key = key
        self.completedAt = completedAt
    }
}

/// Retain the original payload verbatim; no postponed day-review actions are exposed.
@Model final class DayUserRecord {
    @Attribute(.unique) var recordID: String
    var start: Date
    var end: Date
    var createdAt: Date
    var payload: Data

    init(recordID: String, start: Date, end: Date, createdAt: Date, payload: Data) {
        self.recordID = recordID
        self.start = start
        self.end = end
        self.createdAt = createdAt
        self.payload = payload
    }

    convenience init(_ value: DayRecordValue) throws {
        self.init(recordID: value.id, start: value.start, end: value.end,
                  createdAt: value.createdAt, payload: try JSONEncoder().encode(value))
    }

    func value() throws -> DayRecordValue {
        let value = try JSONDecoder().decode(DayRecordValue.self, from: payload)
        guard value.id == recordID,
              value.start.timeIntervalSince1970 == start.timeIntervalSince1970,
              value.end.timeIntervalSince1970 == end.timeIntervalSince1970,
              value.createdAt.timeIntervalSince1970 == createdAt.timeIntervalSince1970,
              value.isValid else { throw HistoricalRecordFailure.invalidRecord }
        return value
    }
}
