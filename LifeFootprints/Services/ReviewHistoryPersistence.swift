import Foundation
import SwiftData

struct ReviewIncrement: Sendable {
    var count: Int
    var date: Date
}

enum ReviewHistoryPersistence {
    static let legacyKey = "reviewPhotoHistoryV1"
    private static let lock = NSRecursiveLock()

    enum Failure: Error { case invalidHistory, unsupportedStore }

    static func snapshot(in container: ModelContainer,
                         defaults: UserDefaults = .standard) throws -> [String: ReviewHistoryEntry] {
        try lock.withLock {
            guard supportsHistory(container) else { return try legacyHistory(defaults) }
            let context = ModelContext(container)
            context.autosaveEnabled = false
            try migrate(in: context, defaults: defaults)
            return try Dictionary(context.fetch(FetchDescriptor<ReviewHistoryRecord>()).map {
                ($0.localIdentifier, ReviewHistoryEntry(lastReviewedAt: $0.lastReviewedAt, reviewCount: $0.reviewCount))
            }, uniquingKeysWith: { first, second in
                ReviewHistoryEntry(lastReviewedAt: max(first.lastReviewedAt ?? 0, second.lastReviewedAt ?? 0),
                                   reviewCount: max(first.reviewCount, second.reviewCount))
            })
        }
    }

    static func record(photoIDs: [String], at date: Date, in container: ModelContainer,
                       defaults: UserDefaults = .standard) throws {
        var increments: [String: ReviewIncrement] = [:]
        for id in Set(photoIDs) where !id.isEmpty { increments[id] = ReviewIncrement(count: 1, date: date) }
        try record(increments: increments, in: container, defaults: defaults)
    }

    static func record(increments: [String: ReviewIncrement], in container: ModelContainer,
                       defaults: UserDefaults = .standard) throws {
        try lock.withLock {
            guard supportsHistory(container) else { throw Failure.unsupportedStore }
            guard increments.values.allSatisfy({ $0.date.timeIntervalSince1970.isFinite && $0.count > 0 })
            else { throw Failure.invalidHistory }
            let context = ModelContext(container)
            context.autosaveEnabled = false
            do {
                try migrate(in: context, defaults: defaults)
                for (id, increment) in increments where !id.isEmpty {
                    var descriptor = FetchDescriptor<ReviewHistoryRecord>(predicate: #Predicate { $0.localIdentifier == id })
                    descriptor.fetchLimit = 1
                    let record = try context.fetch(descriptor).first ?? ReviewHistoryRecord(localIdentifier: id)
                    if record.modelContext == nil { context.insert(record) }
                    guard record.reviewCount <= Int.max - increment.count else { throw Failure.invalidHistory }
                    let time = increment.date.timeIntervalSince1970
                    record.reviewCount += increment.count
                    record.lastReviewedAt = max(record.lastReviewedAt ?? time, time)
                }
                try context.save()
            } catch { context.rollback(); throw error }
        }
    }

    static func replace(_ history: [String: ReviewHistoryEntry], in context: ModelContext,
                        at date: Date = Date()) throws {
        try validate(history)
        try context.delete(model: ReviewHistoryRecord.self)
        try context.delete(model: ReviewHistoryMigrationCheckpoint.self)
        for (id, entry) in history {
            context.insert(ReviewHistoryRecord(localIdentifier: id, lastReviewedAt: entry.lastReviewedAt,
                                               reviewCount: entry.reviewCount))
        }
        context.insert(ReviewHistoryMigrationCheckpoint(completedAt: date))
    }

    static func reset(in context: ModelContext, deletingFacts: () throws -> Void) throws {
        try lock.withLock {
            do {
                if supportsHistory(context.container) { try replace([:], in: context) }
                try deletingFacts()
                try context.save()
            } catch { context.rollback(); throw error }
        }
    }

    private static func supportsHistory(_ container: ModelContainer) -> Bool {
        container.schema.entities.contains { $0.name == "ReviewHistoryRecord" }
    }

    private static func legacyHistory(_ defaults: UserDefaults) throws -> [String: ReviewHistoryEntry] {
        guard let data = defaults.data(forKey: legacyKey) else { return [:] }
        let history = try JSONDecoder().decode([String: ReviewHistoryEntry].self, from: data)
        try validate(history)
        return history
    }

    private static func validate(_ history: [String: ReviewHistoryEntry]) throws {
        guard history.allSatisfy({ !$0.key.isEmpty && $0.value.reviewCount >= 0
            && ($0.value.lastReviewedAt?.isFinite ?? true) }) else { throw Failure.invalidHistory }
    }

    private static func migrate(in context: ModelContext, defaults: UserDefaults) throws {
        var checkpoint = FetchDescriptor<ReviewHistoryMigrationCheckpoint>(predicate: #Predicate { $0.key == "legacy-v1" })
        checkpoint.fetchLimit = 1
        guard try context.fetch(checkpoint).isEmpty else { return }
        let legacy = try legacyHistory(defaults)
        let existing = try context.fetch(FetchDescriptor<ReviewHistoryRecord>())
        var rows = Dictionary(existing.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        do {
            for (id, entry) in legacy {
                let row = rows[id] ?? ReviewHistoryRecord(localIdentifier: id)
                if row.modelContext == nil { context.insert(row); rows[id] = row }
                row.reviewCount = max(row.reviewCount, entry.reviewCount)
                if let time = entry.lastReviewedAt { row.lastReviewedAt = max(row.lastReviewedAt ?? time, time) }
            }
            context.insert(ReviewHistoryMigrationCheckpoint())
            try context.save()
        } catch { context.rollback(); throw error }
    }
}
