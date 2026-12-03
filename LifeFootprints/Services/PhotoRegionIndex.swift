import Foundation

/// Immutable IDs and aggregates may cross actors; PhotoRecord instances may not.
struct PhotoRegionIndex: Sendable {
    struct Region: Sendable {
        let name: String
        let count: Int
        let latitude: Double
        let longitude: Double
    }
    let photoIDs: [String: [String: [String]]]
    let regions: [String: [Region]]

    static func build(records: [PhotoRecord], hidden: Set<String>) throws -> Self {
        var ids: [String: [String: [String]]] = [:]
        var totals: [String: [String: (count: Int, lat: Double, lon: Double)]] = [:]
        // One sort serves every level, preserving timestamp order within regions.
        let ordered = records.filter { !hidden.contains($0.localIdentifier) }
            .sorted { $0.timestamp < $1.timestamp }
        for (offset, record) in ordered.enumerated() {
            if offset.isMultiple(of: 256) { try Task.checkCancellation() }
            for level in [RegionLevel.country, RegionLevel.province, RegionLevel.city, RegionLevel.district] {
                guard let name = record.regionName(at: level) else { continue }
                ids[level, default: [:]][name, default: []].append(record.localIdentifier)
                let old = totals[level]?[name] ?? (0, 0, 0)
                totals[level, default: [:]][name] = (old.count + 1, old.lat + record.latitude, old.lon + record.longitude)
            }
        }
        return Self(photoIDs: ids, regions: totals.mapValues { groups in
            groups.map { name, total in
                Region(name: name, count: total.count,
                       latitude: total.lat / Double(total.count), longitude: total.lon / Double(total.count))
            }.sorted { $0.count > $1.count }
        })
    }
}
