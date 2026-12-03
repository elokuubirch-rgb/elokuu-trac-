#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftData
import MapKit

/// Isolated, bounded fixture consumed by the real MapScreen and its background layers.
@MainActor enum MapTimeFixture {
    static func seed(container: ModelContainer) throws {
        let context = ModelContext(container)
        let calendar = Calendar.current, start = calendar.startOfDay(for: Date())
        let emptyToday = ProcessInfo.processInfo.environment["FP_MAP_EMPTY_TODAY"] == "1"
        for day in [-1, 0] where day != 0 || !emptyToday {
            let date = calendar.date(byAdding: .day, value: day, to: start)!.addingTimeInterval(9 * 3600)
            for index in 0..<4 {
                context.insert(FootprintPoint(draft: FootprintDraft(latitude: 31.23,
                    longitude: 121.47 + Double(index) * 0.0001,
                    timestamp: date.addingTimeInterval(Double(index) * 3), source: "gps",
                    sessionID: "map-time-\(day)", segmentID: "map-time-\(day):segment-v2:0",
                    horizontalAccuracy: 5, speed: 3)))
            }
            let photo = PhotoRecord(localIdentifier: "map-time-photo-\(day)", latitude: 31.23,
                longitude: 121.47, timestamp: date)
            photo.countryName = "中国"; photo.provinceName = "上海市"; photo.cityName = "上海市"
            photo.regionState = 1
            context.insert(photo)
        }
        try context.save()
    }

    static func seedStalePreview(container: ModelContainer) throws {
        let today = Calendar.current.startOfDay(for: Date())
        var old = try FootprintReadProjection.load(container: container).snapshots.filter { $0.t < today }
        if ProcessInfo.processInfo.environment["FP_MAP_WRONG_PREVIEW_FIXTURE"] == "1" {
            // A same-day cache may be obsolete even though its timestamps match Today.
            old = (0..<3).map { index in
                FootprintSnapshot(lat: 31.25, lon: 121.48 + Double(index) * 0.0001,
                    t: today.addingTimeInterval(3600 + Double(index) * 3), source: "gps",
                    sessionID: "obsolete-preview", segmentID: "obsolete-preview")
            }
        }
        let region = MKCoordinateRegion(center: .init(latitude: 31.23, longitude: 121.47),
            span: .init(latitudeDelta: 0.02, longitudeDelta: 0.02))
        _ = MapDisplaySnapshotStore.shared.save(points: old, months: [], region: region,
            stats: FootprintStats(), revision: DataRevisionStore.snapshot())
        if ProcessInfo.processInfo.environment["FP_MAP_FAST_DAY_FIXTURE"] == "1" {
            let interval = Calendar.current.dateInterval(of: .day, for: Date())!
            let result = try MapBootstrapSnapshotLoader.load(container: container, interval: interval)
            guard MapDaySnapshotStore.shared.save(result, revision: DataRevisionStore.snapshot(),
                safety: DataRevisionStore.displaySafetyRevision(), inputs: DataRevisionStore.mapDayInputRevision(), cursor: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
#endif
