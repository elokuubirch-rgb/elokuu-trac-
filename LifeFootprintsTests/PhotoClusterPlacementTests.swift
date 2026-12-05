import XCTest
@testable import LifeFootprints

@MainActor
final class PhotoClusterPlacementTests: XCTestCase {
    private func photo(_ id: String, lat: Double, lon: Double, province: String?, city: String?,
                       district: String?) -> PhotoRecord {
        let record = PhotoRecord(localIdentifier: id, latitude: lat, longitude: lon,
                                 timestamp: Date(timeIntervalSince1970: 1_700_000_000), hasLocation: true)
        record.regionState = 1
        record.countryName = "中国"
        record.provinceName = province
        record.cityName = city
        record.districtName = district
        return record
    }

    func testMunicipalitiesWithoutProvinceStayInTheirOwnCity() {
        var records: [PhotoRecord] = []
        for i in 0..<20 {
            records.append(photo("cq\(i)", lat: 29.56, lon: 106.46, province: nil, city: "重庆市", district: "沙坪坝区"))
            records.append(photo("tj\(i)", lat: 39.05, lon: 117.33, province: nil, city: "天津市", district: "津南区"))
        }
        let index = ClusterIndex.build(records: records)
        let chongqing = index.province.first { $0.name == "重庆市" }
        let tianjin = index.province.first { $0.name == "天津市" }
        XCTAssertEqual(index.province.count, 2)
        XCTAssertEqual(chongqing?.count, 20)
        XCTAssertEqual(chongqing?.lat ?? 0, 29.56, accuracy: 0.01)
        XCTAssertEqual(chongqing?.lon ?? 0, 106.46, accuracy: 0.01)
        XCTAssertEqual(tianjin?.lat ?? 0, 39.05, accuracy: 0.01)
    }

    func testProvinceMarkerSitsWherePhotosAreDensest() {
        var records: [PhotoRecord] = []
        for i in 0..<30 {
            records.append(photo("a\(i)", lat: 25.04, lon: 102.71, province: "云南省", city: "昆明市", district: nil))
        }
        for i in 0..<10 {
            records.append(photo("b\(i)", lat: 27.83, lon: 99.71, province: "云南省", city: "迪庆藏族自治州", district: nil))
        }
        let yunnan = ClusterIndex.build(records: records).province.first { $0.name == "云南省" }
        XCTAssertEqual(yunnan?.count, 40)
        XCTAssertEqual(yunnan?.lat ?? 0, 25.04, accuracy: 0.01)
        XCTAssertEqual(yunnan?.lon ?? 0, 102.71, accuracy: 0.01)
    }
}
