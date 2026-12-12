import Foundation
import UIKit
import CoreLocation
import MapKit

struct PhotoCluster: Identifiable {
    enum Level: Int, Comparable, CustomStringConvertible {
        case province, city, district, town, block, spot, single
        static func < (l: Level, r: Level) -> Bool { l.rawValue < r.rawValue }
        var description: String {
            switch self {
            case .province: return "省"
            case .city: return "市"
            case .district: return "区"
            case .town: return "乡镇"
            case .block: return "街区"
            case .spot: return "点"
            case .single: return "照片"
            }
        }
    }

    let id: String
    let level: Level
    let name: String
    let count: Int
    let visits: Int
    let lat: Double
    let lon: Double
    let isCountryLevel: Bool
    let thumbPath: String?
    let sampleIds: [String]?
    var locationEvidence: String? = nil
    var includesToday = false

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }

    func hasSameContent(as other: PhotoCluster) -> Bool {
        id == other.id && level == other.level && name == other.name
            && count == other.count && visits == other.visits
            && lat == other.lat && lon == other.lon
            && isCountryLevel == other.isCountryLevel
            && thumbPath == other.thumbPath
            && locationEvidence == other.locationEvidence
            && includesToday == other.includesToday
    }
}

private struct ClusterCell {
    var count = 0
    var latSum = 0.0
    var lonSum = 0.0
    var visitDays: Set<Int> = []
    var samples: [String] = []
    var thumb: String?
    var thumbTimestamp = Date.distantPast
    var isCountry = false
    var nameCounts: [String: Int] = [:]
    var routeAnchors: [(latitude: Double, longitude: Double)] = []
    var hasTimeInference = false
    var includesToday = false
    var densityCells: [Int: (count: Int, latSum: Double, lonSum: Double)] = [:]

    mutating func addDensity(lat: Double, lon: Double) {
        let key = (Int((lat / 0.5).rounded(.down)) << 16) ^ Int((lon / 0.5).rounded(.down))
        var cell = densityCells[key] ?? (0, 0, 0)
        cell.count += 1
        cell.latSum += lat
        cell.lonSum += lon
        densityCells[key] = cell
    }

    var densestCenter: (latitude: Double, longitude: Double)? {
        guard let best = densityCells.values.max(by: { $0.count < $1.count }), best.count > 0 else { return nil }
        return (best.latSum / Double(best.count), best.lonSum / Double(best.count))
    }
}

struct ClusterIndex {
    let province: [PhotoCluster]
    let city: [PhotoCluster]
    let district: [PhotoCluster]
    let town: [PhotoCluster]
    let block: [PhotoCluster]
    let spot: [PhotoCluster]
    let single: [PhotoCluster]

    func all(at level: PhotoCluster.Level) -> [PhotoCluster] {
        switch level {
        case .province: return province
        case .city: return city
        case .district: return district
        case .town: return town
        case .block: return block
        case .spot: return spot
        case .single: return single
        }
    }

    private static var empty: ClusterIndex {
        ClusterIndex(province: [], city: [], district: [], town: [], block: [], spot: [], single: [])
    }

    static func buildCancellable(records: [PhotoRecord], trails: TrailIndex? = nil,
                                 associations: [String: TrailSnapResult] = [:],
                                 onSnap: ((TrailSnapResult) -> Void)? = nil,
                                 onAssociation: ((String, TrailSnapResult) -> Void)? = nil) throws -> ClusterIndex {
        try Task.checkCancellation()
        let index = build(records: records, trails: trails, associations: associations,
                          onSnap: onSnap, onAssociation: onAssociation,
                          shouldContinue: { !Task.isCancelled })
        try Task.checkCancellation()
        return index
    }

    static func build(records: [PhotoRecord], trails: TrailIndex? = nil,
                      associations: [String: TrailSnapResult] = [:],
                      onSnap: ((TrailSnapResult) -> Void)? = nil,
                      onAssociation: ((String, TrailSnapResult) -> Void)? = nil,
                      shouldContinue: () -> Bool = { true }) -> ClusterIndex {
        let municipalities = Set(["北京市", "上海市", "天津市", "重庆市"])
        var pBuckets: [String: ClusterCell] = [:]
        var cBuckets: [String: ClusterCell] = [:]
        var dBuckets: [String: ClusterCell] = [:]
        var tBuckets: [String: ClusterCell] = [:]
        var bBuckets: [String: ClusterCell] = [:]
        var sBuckets: [String: ClusterCell] = [:]
        var siBuckets: [String: ClusterCell] = [:]
        var trailQueryContext = TrailSnapQueryContext()
        let todayStart = Calendar.current.startOfDay(for: Date())
        #if DEBUG
        var photoMatchingMilliseconds = 0.0
        var temporalQueryCount = 0
        var temporalIndexedCandidates = 0
        var temporalContainingCandidates = 0
        var temporalAvoidedCandidates = 0
        #endif

        func add(_ cell: inout [String: ClusterCell], _ key: String, _ r: PhotoRecord,
                 lat: Double, lon: Double,
                 isCountry: Bool = false, nameForSpot: String? = nil,
                 attachedToRoute: Bool = false, timeInferred: Bool = false,
                 tracksDensity: Bool = false) {
            var c = cell[key] ?? ClusterCell()
            c.count += 1
            c.hasTimeInference = c.hasTimeInference || timeInferred
            c.includesToday = c.includesToday || r.timestamp >= todayStart
            c.latSum += lat
            c.lonSum += lon
            if tracksDensity { c.addDensity(lat: lat, lon: lon) }
            c.isCountry = c.isCountry || isCountry
            if attachedToRoute {
                c.routeAnchors.append((lat, lon))
            }
            c.visitDays.insert(Int(r.timestamp.timeIntervalSince1970 / 86_400))
            if let n = nameForSpot {
                c.nameCounts[n, default: 0] += 1
                c.samples.append(r.localIdentifier)
            } else if c.samples.count < 8 {
                c.samples.append(r.localIdentifier)
            }
            if let path = r.thumbnailPath, r.timestamp >= c.thumbTimestamp {
                c.thumb = path
                c.thumbTimestamp = r.timestamp
            }
            cell[key] = c
        }

        for (offset, r) in records.enumerated() {
            if offset.isMultiple(of: 256), !shouldContinue() { return empty }
            guard r.regionState == 1, ReviewLocationLogic.canNavigate(
                hasLocation: r.hasLocation, latitude: r.latitude, longitude: r.longitude) else { continue }
            let province = r.provinceName ?? r.cityName ?? r.countryName ?? "未知"
            let isCountry = r.provinceName == nil && r.cityName == nil && r.countryName != nil
            var city = r.cityName ?? province
            var district = r.districtName
            if municipalities.contains(province), let c = r.cityName,
               c != province, c.hasSuffix("区") || c.hasSuffix("县") {
                district = c
                city = province
            }
            if district == nil { district = city == province ? nil : city }

            #if DEBUG
            let matchingStarted = PerformanceDiagnostics.isEnabled ? CACurrentMediaTime() : 0
            #endif
            #if DEBUG
            let snapResult = associations[r.localIdentifier] ?? snapPhotoToTrailResult(
                lat: r.latitude, lon: r.longitude,
                time: r.timestamp.timeIntervalSince1970, trails: trails,
                queryContext: &trailQueryContext,
                onTemporalQuery: { stats in
                    temporalQueryCount += 1
                    temporalIndexedCandidates += stats.indexedCandidateCount
                    temporalContainingCandidates += stats.containingCandidateCount
                    temporalAvoidedCandidates += max(
                        0, stats.totalSegmentCount - stats.indexedCandidateCount)
                })
            if PerformanceDiagnostics.isEnabled {
                photoMatchingMilliseconds += (CACurrentMediaTime() - matchingStarted) * 1_000
            }
            #else
            let snapResult = associations[r.localIdentifier] ?? snapPhotoToTrailResult(
                lat: r.latitude, lon: r.longitude,
                time: r.timestamp.timeIntervalSince1970, trails: trails,
                queryContext: &trailQueryContext)
            #endif
            onSnap?(snapResult)
            onAssociation?(r.localIdentifier, snapResult)
            let snapped = (snapResult.lat, snapResult.lon)
            let attachedToRoute = snapResult.kind != .kept
            add(&pBuckets, province, r, lat: r.latitude, lon: r.longitude, isCountry: isCountry,
                tracksDensity: true)
            let cityKey = "\(province)|\(city)"
            add(&cBuckets, cityKey, r, lat: r.latitude, lon: r.longitude, tracksDensity: true)
            let districtKey = String(format: "%.1f_%.1f",
                                     (snapped.0 * 10).rounded() / 10,
                                     (snapped.1 * 10).rounded() / 10)
            add(&dBuckets, districtKey, r, lat: snapped.0, lon: snapped.1,
                nameForSpot: district ?? city, attachedToRoute: attachedToRoute,
                timeInferred: snapResult.kind == .interpolated)
            let townKey = String(format: "%.2f_%.2f",
                                 (snapped.0 * 20).rounded() / 20,
                                 (snapped.1 * 20).rounded() / 20)
            add(&tBuckets, townKey, r, lat: snapped.0, lon: snapped.1,
                nameForSpot: district ?? city, attachedToRoute: attachedToRoute,
                timeInferred: snapResult.kind == .interpolated)
            let blockKey = String(format: "%.2f_%.2f",
                                  (snapped.0 * 50).rounded() / 50,
                                  (snapped.1 * 50).rounded() / 50)
            add(&bBuckets, blockKey, r, lat: snapped.0, lon: snapped.1,
                nameForSpot: district ?? city, attachedToRoute: attachedToRoute,
                timeInferred: snapResult.kind == .interpolated)
            let spotKey = String(format: "%.3f_%.3f",
                                 (snapped.0 * 200).rounded() / 200,
                                 (snapped.1 * 200).rounded() / 200)
            add(&sBuckets, spotKey, r, lat: snapped.0, lon: snapped.1,
                nameForSpot: district ?? city, attachedToRoute: attachedToRoute,
                timeInferred: snapResult.kind == .interpolated)
            let singleFactor = attachedToRoute ? 750.0 : 2000.0
            let singleKey = String(format: "%@_%.4f_%.4f", attachedToRoute ? "route" : "place",
                                   (snapped.0 * singleFactor).rounded() / singleFactor,
                                   (snapped.1 * singleFactor).rounded() / singleFactor)
            add(&siBuckets, singleKey, r, lat: snapped.0, lon: snapped.1,
                nameForSpot: district ?? city, attachedToRoute: attachedToRoute,
                timeInferred: snapResult.kind == .interpolated)
        }

        guard shouldContinue() else { return empty }
        func cluster(_ buckets: [String: ClusterCell], level: PhotoCluster.Level,
                     nameOf: (String, ClusterCell) -> String) -> [PhotoCluster] {
            buckets.map { key, cell in
                let meanLatitude = cell.latSum / Double(max(cell.count, 1))
                let meanLongitude = cell.lonSum / Double(max(cell.count, 1))
                let anchor = cell.densestCenter ?? PhotoMapLogic.routeAwareAnchor(
                    meanLatitude: meanLatitude,
                    meanLongitude: meanLongitude,
                    routeAnchors: cell.routeAnchors,
                    totalCount: cell.count)
                return PhotoCluster(
                    id: "\(level.rawValue)|\(key)",
                    level: level,
                    name: nameOf(key, cell),
                    count: cell.count,
                    visits: cell.visitDays.count,
                    lat: anchor.latitude,
                    lon: anchor.longitude,
                    isCountryLevel: level == .province && cell.isCountry,
                    thumbPath: cell.thumb,
                    sampleIds: cell.samples.isEmpty ? nil : cell.samples,
                    locationEvidence: cell.hasTimeInference ? "时间推断" :
                        (cell.routeAnchors.isEmpty ? nil : "轨迹参考"),
                    includesToday: cell.includesToday)
            }
        }

        func modeName(_ cell: ClusterCell) -> String {
            cell.nameCounts.max { $0.value < $1.value }?.key ?? "附近"
        }
        #if DEBUG
        PerformanceDiagnostics.recordDuration(
            "TrailIndex.photoMatching", milliseconds: photoMatchingMilliseconds)
        PerformanceDiagnostics.count("TrailIndex.temporalQuery", by: temporalQueryCount)
        PerformanceDiagnostics.count(
            "TrailIndex.temporalIndexedCandidates", by: temporalIndexedCandidates)
        PerformanceDiagnostics.count(
            "TrailIndex.temporalContainingCandidates", by: temporalContainingCandidates)
        PerformanceDiagnostics.count(
            "TrailIndex.temporalAvoidedCandidates", by: temporalAvoidedCandidates)
        PerformanceDiagnostics.count(
            "TrailIndex.spatialCacheHit", by: trailQueryContext.spatialCacheHits)
        PerformanceDiagnostics.count(
            "TrailIndex.spatialCacheMiss", by: trailQueryContext.spatialCacheMisses)
        #endif
        return ClusterIndex(
            province: cluster(pBuckets, level: .province) { key, _ in key },
            city: cluster(cBuckets, level: .city) { key, _ in
                String(key.split(separator: "|").last ?? "")
            },
            district: cluster(dBuckets, level: .district) { _, cell in modeName(cell) },
            town: cluster(tBuckets, level: .town) { _, cell in modeName(cell) },
            block: cluster(bBuckets, level: .block) { _, cell in modeName(cell) },
            spot: cluster(sBuckets, level: .spot) { _, cell in modeName(cell) },
            single: cluster(siBuckets, level: .single) { _, cell in modeName(cell) })
    }
}

extension PhotoCluster.Level {
    static func level(for span: Double) -> PhotoCluster.Level {
        PhotoCluster.Level(rawValue: PhotoMapLogic.preferredLevel(latitudeSpan: span).rawValue) ?? .province
    }

    static func stableLevel(for span: Double, current: PhotoCluster.Level) -> PhotoCluster.Level {
        let coreCurrent = PhotoMapZoomLevel(rawValue: current.rawValue) ?? .province
        let stable = PhotoMapLogic.stableLevel(latitudeSpan: span, current: coreCurrent)
        return PhotoCluster.Level(rawValue: stable.rawValue) ?? current
    }
}

extension ClusterIndex {
    static func visible(_ index: ClusterIndex, level: PhotoCluster.Level,
                        region: MKCoordinateRegion) -> [PhotoCluster] {
        return index.all(at: level).filter {
            PhotoMapLogic.contains(latitude: $0.lat, longitude: $0.lon,
                                   centerLatitude: region.center.latitude,
                                   centerLongitude: region.center.longitude,
                                   latitudeSpan: region.span.latitudeDelta,
                                   longitudeSpan: region.span.longitudeDelta)
        }
    }

    static func adaptiveVisible(_ index: ClusterIndex, preferred: PhotoCluster.Level,
                                region: MKCoordinateRegion, maximumCount: Int = 72)
        -> (level: PhotoCluster.Level, clusters: [PhotoCluster]) {
        var level = preferred
        var result = visible(index, level: level, region: region)
        while result.count > maximumCount, level.rawValue > PhotoCluster.Level.province.rawValue {
            level = PhotoCluster.Level(rawValue: level.rawValue - 1) ?? .province
            result = visible(index, level: level, region: region)
        }
        return (level, result)
    }
}
