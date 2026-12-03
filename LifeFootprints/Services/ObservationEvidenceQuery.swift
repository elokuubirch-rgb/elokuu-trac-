import Foundation
import SwiftData

struct ObservationEvidenceItem: Identifiable {
    let sample: RawLocationSample
    let decision: BackupProcessingDecision?
    var id: UUID { sample.observationID }
}

struct ObservationEvidencePage {
    let items: [ObservationEvidenceItem]
    let page: Int
    let totalCount: Int
    let gpsPointCount: Int
    let hasNext: Bool
}

enum ObservationEvidenceQuery {
    static func load(from container: ModelContainer, date: Date, page requestedPage: Int,
                     pageSize: Int = 100, calendar: Calendar = .current) throws -> ObservationEvidencePage {
        guard (1...500).contains(pageSize), requestedPage >= 0,
              date.timeIntervalSince1970.isFinite else { throw CocoaError(.coderInvalidValue) }
        let start = calendar.startOfDay(for: date)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            throw CocoaError(.coderInvalidValue)
        }
        let context = ModelContext(container)
        let predicate = #Predicate<LocationObservation> { $0.timestamp >= start && $0.timestamp < end }
        let total = try context.fetchCount(FetchDescriptor(predicate: predicate))
        let gps = try context.fetchCount(FetchDescriptor<FootprintPoint>(
            predicate: #Predicate { $0.sourceRaw == "gps" && $0.timestamp >= start && $0.timestamp < end }))
        let page = min(requestedPage, max(0, (total - 1) / pageSize))
        var request = FetchDescriptor(predicate: predicate,
                                      sortBy: [SortDescriptor(\LocationObservation.timestamp),
                                               SortDescriptor(\LocationObservation.observationID)])
        request.fetchLimit = pageSize + 1; request.fetchOffset = page * pageSize
        let observations = try context.fetch(request)
        let samples = observations.prefix(pageSize).compactMap(\.sample)
        guard samples.count == min(observations.count, pageSize) else { throw CocoaError(.fileReadCorruptFile) }
        let ids = samples.map { $0.observationID.uuidString }
        let decisions = try context.fetch(FetchDescriptor<LocationProcessingDecision>(
            predicate: #Predicate { ids.contains($0.observationID) }))
        let byID = Dictionary(decisions.map { ($0.observationID, BackupProcessingDecision($0)) }, uniquingKeysWith: { first, _ in first })
        return ObservationEvidencePage(
            items: samples.map { ObservationEvidenceItem(sample: $0, decision: byID[$0.observationID.uuidString]) },
            page: page, totalCount: total, gpsPointCount: gps, hasNext: observations.count > pageSize)
    }
}
