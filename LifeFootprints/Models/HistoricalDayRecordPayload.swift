import Foundation

// Frozen archive payload definitions for records already stored by V5.
// No day-review UI or editing service is exposed by these compatibility types.
struct TrackUserEdit: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case hide, restore }
    let action: Action
    /// A segment operation snapshots exact measurement IDs, never a mutable segment label.
    let targetIDs: [String]
    var undone: Bool = false
    var operationID: String? = nil
}

struct VisitUserDecision: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case confirmed, rejected }
    let visitID: String
    let latitude: Double
    let longitude: Double
    let evidenceStart: Date
    let evidenceEnd: Date
    var status: Status
    var placeID: String
    var name: String
    var arrival: Date
    var departure: Date
    static func == (a: Self, b: Self) -> Bool {
        a.visitID == b.visitID && a.latitude == b.latitude && a.longitude == b.longitude
            && a.evidenceStart.timeIntervalSince1970 == b.evidenceStart.timeIntervalSince1970
            && a.evidenceEnd.timeIntervalSince1970 == b.evidenceEnd.timeIntervalSince1970
            && a.status == b.status && a.placeID == b.placeID && a.name == b.name
            && a.arrival.timeIntervalSince1970 == b.arrival.timeIntervalSince1970
            && a.departure.timeIntervalSince1970 == b.departure.timeIntervalSince1970
    }
}

struct SystemVisitEvidence: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let arrival: Date?
    let departure: Date?
    static func == (a: Self, b: Self) -> Bool {
        a.latitude == b.latitude && a.longitude == b.longitude && a.accuracy == b.accuracy
            && a.arrival?.timeIntervalSince1970 == b.arrival?.timeIntervalSince1970
            && a.departure?.timeIntervalSince1970 == b.departure?.timeIntervalSince1970
    }
}

struct DayRecordValue: Codable, Equatable, Sendable, Identifiable {
    enum Content: Codable, Equatable, Sendable {
        case edit(TrackUserEdit)
        case visit(VisitUserDecision)
        case systemVisit(SystemVisitEvidence)
    }
    let id: String
    let start: Date
    let end: Date
    let createdAt: Date
    var content: Content
    // Compare at the archive's UTC-double precision. Reference-date arithmetic can
    // differ by one binary ULP after JSON/SQLite conversion without changing UTC time.
    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.start.timeIntervalSince1970 == b.start.timeIntervalSince1970
            && a.end.timeIntervalSince1970 == b.end.timeIntervalSince1970
            && a.createdAt.timeIntervalSince1970 == b.createdAt.timeIntervalSince1970 && a.content == b.content
    }

    var isValid: Bool {
        guard UUID(uuidString: id) != nil, start <= end,
              [start, end, createdAt].allSatisfy({ $0.timeIntervalSince1970.isFinite }) else { return false }
        switch content {
        case .edit(let edit):
            return !edit.targetIDs.isEmpty && edit.targetIDs.count <= 5_000
                && (edit.operationID.map { UUID(uuidString: $0) != nil } ?? true)
                && Set(edit.targetIDs).count == edit.targetIDs.count
                && edit.targetIDs.allSatisfy {
                    if $0.hasPrefix("observation:") { return UUID(uuidString: String($0.dropFirst(12))) != nil }
                    if $0.hasPrefix("fact:") || $0.hasPrefix("workout:") {
                        let hash = String($0.split(separator: ":").last ?? "")
                        return hash.count == 64 && hash.allSatisfy(\.isHexDigit)
                    }
                    return false
                }
        case .visit(let visit):
            return !visit.visitID.isEmpty && visit.visitID.utf8.count <= 256
                && UUID(uuidString: visit.placeID) != nil && visit.name.utf8.count <= 512
                && GeoMath.isValid(latitude: visit.latitude, longitude: visit.longitude)
                && visit.evidenceStart <= visit.evidenceEnd && visit.arrival <= visit.departure
                && [visit.arrival, visit.departure, visit.evidenceStart, visit.evidenceEnd]
                    .allSatisfy { $0.timeIntervalSince1970.isFinite }
                && start == min(visit.evidenceStart, visit.arrival)
                && end == max(visit.evidenceEnd, visit.departure)
        case .systemVisit(let visit):
            return GeoMath.isValid(latitude: visit.latitude, longitude: visit.longitude)
                && visit.accuracy.isFinite && visit.accuracy >= 0
                && (visit.arrival != nil || visit.departure != nil)
                && [visit.arrival, visit.departure].compactMap { $0 }
                    .allSatisfy { $0.timeIntervalSince1970.isFinite }
                && (visit.arrival == nil || visit.departure == nil || visit.arrival! <= visit.departure!)
        }
    }
}


enum HistoricalRecordFailure: Error { case invalidRecord }
