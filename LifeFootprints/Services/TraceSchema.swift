import Foundation
import SwiftData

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

enum TraceSchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] {
        TraceSchemaV2.models + [PhotoLibraryIndexEntry.self, PhotoLibraryIndexCheckpoint.self]
    }
}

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

enum TraceSchemaV6: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(6, 0, 0) }
    static var models: [any PersistentModel.Type] { TraceSchemaV5.models + [WorkoutRouteTrack.self] }
}

enum TraceSchemaMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [TraceSchemaV0.self, TraceSchemaV1.self, TraceSchemaV2.self, TraceSchemaV3.self,
         TraceSchemaV4.self, TraceSchemaV5.self, TraceSchemaV6.self]
    }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: TraceSchemaV0.self, toVersion: TraceSchemaV1.self),
         .lightweight(fromVersion: TraceSchemaV1.self, toVersion: TraceSchemaV2.self),
         .lightweight(fromVersion: TraceSchemaV2.self, toVersion: TraceSchemaV3.self),
         .lightweight(fromVersion: TraceSchemaV3.self, toVersion: TraceSchemaV4.self),
         .lightweight(fromVersion: TraceSchemaV4.self, toVersion: TraceSchemaV5.self),
         .lightweight(fromVersion: TraceSchemaV5.self, toVersion: TraceSchemaV6.self)]
    }
}

enum TraceModelContainer {
    static func make(configuration: ModelConfiguration) throws -> ModelContainer {
        let schema = Schema(versionedSchema: TraceSchemaV6.self)
        do {
            return try ModelContainer(for: schema, migrationPlan: TraceSchemaMigrationPlan.self,
                                      configurations: [configuration])
        } catch {
            guard !configuration.isStoredInMemoryOnly,
                  FileManager.default.fileExists(atPath: configuration.url.path) else { throw error }
            appLog.error("[Store] 分阶段迁移无法识别现有数据版本，改用轻量迁移打开: \((error as NSError).domain) \((error as NSError).code)")
            do {
                return try ModelContainer(for: schema, configurations: [configuration])
            } catch {
                appLog.error("[Store] 轻量迁移也失败，保留原始数据文件: \((error as NSError).domain) \((error as NSError).code)")
                throw error
            }
        }
    }
}
