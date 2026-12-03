import Foundation
import SwiftData

@Model
final class PhotoRecord {
    var localIdentifier: String
    var latitude: Double
    var longitude: Double
    var timestamp: Date
    var altitude: Double
    var hasLocation: Bool = true

    var countryName: String?
    var provinceName: String?
    var cityName: String?
    var districtName: String?
    var regionState: Int

    var thumbnailPath: String?
    var thumbState: Int

    init(localIdentifier: String, latitude: Double, longitude: Double, timestamp: Date,
         altitude: Double = 0, thumbnailPath: String? = nil, hasLocation: Bool = true) {
        self.localIdentifier = localIdentifier
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
        self.altitude = altitude
        self.hasLocation = hasLocation
        self.thumbnailPath = thumbnailPath
        self.regionState = hasLocation ? 0 : 2
        self.thumbState = thumbnailPath == nil ? 0 : 1
    }

    func regionName(at level: String) -> String? {
        switch level {
        case RegionLevel.country: return countryName
        case RegionLevel.province: return provinceName
        case RegionLevel.city: return cityName
        case RegionLevel.district: return districtName
        default: return nil
        }
    }
}
