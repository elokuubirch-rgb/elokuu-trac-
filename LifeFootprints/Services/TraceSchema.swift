import Foundation
import SwiftData

/// The original two-model release. Keep these persisted declarations frozen.
enum TraceSchemaV0: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(0, 1, 0) }
    static var models: [any PersistentModel.Type] { [FootprintPoint.self, PhotoRecord.self] }

    @Model final class FootprintPoint {
        var latitude: Double
        var longitude: Double
        var timestamp: Date
        var sourceRaw: String
        init(latitude: Double, longitude: Double, timestamp: Date, sourceRaw: String) {
            self.latitude = latitude; self.longitude = longitude
            self.timestamp = timestamp; self.sourceRaw = sourceRaw
        }
    }
    @Model final class PhotoRecord {
        var localIdentifier: String
        var latitude: Double
        var longitude: Double
        var timestamp: Date
        var altitude: Double
        var countryName: String?
        var provinceName: String?
        var cityName: String?
        var districtName: String?
        var regionState: Int
        var thumbnailPath: String?
        var thumbState: Int
        init(localIdentifier: String, latitude: Double, longitude: Double, timestamp: Date) {
            self.localIdentifier = localIdentifier; self.latitude = latitude
            self.longitude = longitude; self.timestamp = timestamp
            altitude = 0; regionState = 0; thumbState = 0
        }
    }
}

/// The five fact models shipped before observation evidence. Their persisted fields are
/// frozen: future changes must introduce a new model declaration/schema, not edit V1.
enum TraceSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [FootprintPoint.self, PhotoRecord.self, WorkoutRecord.self,
         WorkoutRouteRecord.self, WorkoutRoutePoint.self]
    }
}

enum TraceSchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(2, 0, 0) }
    static var models: [any PersistentModel.Type] {
        TraceSchemaV1.models + [LocationObservation.self, LocationProcessingDecision.self,
                               ObservationCapacityLedger.self]
    }
}

/// V0–V2 declarations above remain unchanged. New models are rebuildable library
/// indexes, not additional photo facts or user records.
enum TraceSchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] {
        TraceSchemaV2.models + [PhotoLibraryIndexEntry.self, PhotoLibraryIndexCheckpoint.self]
    }
}

// Already installed by the review/recording worktree. UI removal must never
// downgrade the store or drop its historical records.
enum TraceSchemaV4: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(4, 0, 0) }
    static var models: [any PersistentModel.Type] {
        TraceSchemaV3.models + [ReviewHistoryRecord.self, ReviewHistoryMigrationCheckpoint.self]
    }
}

enum TraceSchemaV5: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(5, 0, 0) }
    static var models: [any PersistentModel.Type] { TraceSchemaV4.models + [DayUserRecord.self] }
}

enum TraceSchemaMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [TraceSchemaV0.self, TraceSchemaV1.self, TraceSchemaV2.self, TraceSchemaV3.self,
         TraceSchemaV4.self, TraceSchemaV5.self]
    }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: TraceSchemaV0.self, toVersion: TraceSchemaV1.self),
         .lightweight(fromVersion: TraceSchemaV1.self, toVersion: TraceSchemaV2.self),
         .lightweight(fromVersion: TraceSchemaV2.self, toVersion: TraceSchemaV3.self),
         .lightweight(fromVersion: TraceSchemaV3.self, toVersion: TraceSchemaV4.self),
         .lightweight(fromVersion: TraceSchemaV4.self, toVersion: TraceSchemaV5.self)]
    }
}

enum TraceModelContainer {
    static func make(configuration: ModelConfiguration) throws -> ModelContainer {
        try ModelContainer(for: Schema(versionedSchema: TraceSchemaV5.self),
                           migrationPlan: TraceSchemaMigrationPlan.self,
                           configurations: [configuration])
    }
}
