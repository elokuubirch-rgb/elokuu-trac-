import Foundation
import CoreLocation
import SwiftData

enum GeocodeOutcome: Equatable {
    case success(RegionInfo)
    case noResult
    case failure
}

@MainActor
enum RegionService {

    static func reverseGeocode(_ coordinate: CLLocationCoordinate2D) async -> RegionInfo {
        if case .success(let region) = await geocodeOutcome(coordinate) {
            return region
        }
        return RegionInfo()
    }

    static func geocodeOutcome(_ coordinate: CLLocationCoordinate2D) async -> GeocodeOutcome {
        let key = gridKey(coordinate)
        if let cached = cache[key] {
            return .success(cached)
        }
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(
                CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                preferredLocale: Locale(identifier: "zh_CN"))
            let region = RegionInfo(from: placemarks.first)
            guard region.country != nil else {
                return .noResult
            }
            cache[key] = region
            return .success(region)
        } catch {
            appLog.error("[Region] 逆地理失败: \(error.localizedDescription)")
            return .failure
        }
    }

    static func geocodeNextBatch(in context: ModelContext) async -> Int {
        guard let token = LocalImportCoordinator.shared.capture() else { return 0 }
        let container = context.container
        let pending = await Task.detached(priority: .utility) {
            PhotoStore.pendingGeocodeInBackground(container: container, limit: 3000)
        }.value
        guard !pending.isEmpty else { return 0 }
        var gridMap: [String: [PendingGeocodePhoto]] = [:]
        for r in pending {
            gridMap[gridKey(CLLocationCoordinate2D(latitude: r.latitude, longitude: r.longitude)),
                    default: []].append(r)
        }
        let top = gridMap.sorted { $0.value.count > $1.value.count }.prefix(60)
        var processed = 0
        var consecutiveFailures = 0
        for (_, records) in top {
            guard let first = records.first else { continue }
            let outcome = await geocodeOutcome(CLLocationCoordinate2D(latitude: first.latitude,
                                                                      longitude: first.longitude))
            guard LocalImportCoordinator.shared.isCurrent(token) else { return processed }
            switch outcome {
            case .success(let region):
                await applyRegion(region, state: 1, ids: records.map(\.id), container: container)
                processed += records.count
                consecutiveFailures = 0
            case .noResult:
                await applyRegion(nil, state: 2, ids: records.map(\.id), container: container)
                processed += records.count
                consecutiveFailures = 0
            case .failure:
                consecutiveFailures += 1
                appLog.info("[Region] 网格失败（限速/网络）→ 退避 3s，保持待处理")
            }
            if consecutiveFailures >= 5 { break }
            try? await Task.sleep(nanoseconds: UInt64((outcome == .failure ? 3.0 : 0.4) * 1e9))
        }
        #if DEBUG
        MapDebugLog.log("逆地理批次：处理\(processed)条 网格\(top.count)个 失败\(consecutiveFailures)连")
        #endif
        appLog.info("[Region] 批量处理完成：\(processed) 条 / 本轮网格 \(top.count)")
        return processed
    }

    private static func applyRegion(_ region: RegionInfo?, state: Int, ids: [String],
                                    container: ModelContainer) async {
        let country = region?.country
        let province = region?.province
        let city = region?.city
        let district = region?.district
        await Task.detached(priority: .utility) {
            PhotoStore.applyRegionInBackground(country: country, province: province, city: city,
                                               district: district, state: state, ids: ids,
                                               container: container)
        }.value
    }

    private static func gridKey(_ c: CLLocationCoordinate2D) -> String {
        String(format: "%.2f_%.2f", (c.latitude * 20).rounded() / 20, (c.longitude * 20).rounded() / 20)
    }

    private static let geocoder = CLGeocoder()
    private static var cache: [String: RegionInfo] = [:]
}

extension Notification.Name {
    static let photoRegionsUpdated = Notification.Name("photoRegionsUpdated")
    static let dataImported = Notification.Name("dataImported")
}

extension RegionInfo {
    init(from placemark: CLPlacemark?) {
        let admin = placemark?.administrativeArea
        let sub = placemark?.subAdministrativeArea
        let locality = placemark?.locality
        let subLocality = placemark?.subLocality
        let municipalities = ["北京市", "上海市", "天津市", "重庆市"]
        if let admin = admin, municipalities.contains(admin),
           let loc = locality, loc != admin {
            self.init(country: placemark?.country,
                      province: admin,
                      city: admin,
                      district: subLocality ?? loc)
        } else if admin == nil, let loc = locality {
            self.init(country: placemark?.country,
                      province: loc,
                      city: loc,
                      district: subLocality ?? sub)
        } else {
            self.init(country: placemark?.country,
                      province: admin,
                      city: sub ?? locality ?? admin,
                      district: subLocality)
        }
    }
}
