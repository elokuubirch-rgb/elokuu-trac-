import Foundation
import CoreLogic

func runImportIntegrityChecks() {
    let parsed = CSVParser.parse("latitude,longitude,time\n31,121,2026-09-11 08:00:00\n31,121,nonsense\n31,121,\n999,121,2026-09-11\n")
    let mapped = parsed.validatedPoints(CSVParser.smartMapping(parsed))
    check(mapped.points.count == 1, "导入-无效时间不会伪造为今天")
    check(mapped.issues.map(\.row) == [2, 3, 4], "导入-无效行可定位且不包含表头")
    check(mapped.issues.map(\.reason) == [.invalidTime, .missingTime, .invalidCoordinate],
          "导入-日期与坐标错误分类")
    var missing = CSVParser.smartMapping(parsed)
    missing.timeIndex = nil
    check(parsed.mapPoints(missing).points.isEmpty, "导入-未选择时间列不能伪造记录")
    check(CSVParser.parseDate("2026-02-30") == nil, "导入-不存在的日期拒绝")
    check(CSVParser.parseDate("2026-13-11") == nil, "导入-无效月份拒绝")
    check(CSVParser.parseDate("2026-09-11 garbage") == nil, "导入-日期尾随垃圾拒绝")
    check(CSVParser.parse("latitude,longitude,time\n31,121,\"broken").error != nil,
          "导入-未闭合引号不能当作成功解析")
    let offset = CSVParser.parseDate("2026-09-11T08:00:00+08:00")
    check(offset == CSVParser.parseDate("2026-09-11T00:00:00Z"), "导入-原始时区对应同一时刻")
    let fractional = CSVParser.parseDate("2026-09-11T08:00:00.123Z")
    check(fractional != nil && abs(fractional!.timeIntervalSince1970 - 1_789_113_600.123) < 0.01,
          "导入-毫秒 ISO 时间可解析")
    let exported = CSVParser.parse("record_type,latitude,longitude,coordinate_system,time_utc,source\nfootprint,31.2,121.4,wgs84,2026-09-11T08:00:00.123Z,gps\n")
    let exportedMapped = exported.validatedPoints(CSVParser.smartMapping(exported))
    check(exportedMapped.points.count == 1 && exportedMapped.issues.isEmpty,
          "导入-应用自身导出的 CSV 可再次导入")
    let gbk = Data([0xBE, 0xAD, 0xB6, 0xC8])
    check(CSVParser.decode(gbk) == "经度", "导入-GBK 编码回退")
    check(CSVParser.decode(Data("经度".utf8)) == "经度", "导入-UTF-8 优先")
    for (name, lat, lon) in [("东京", 35.68, 139.69), ("首尔", 37.57, 126.98), ("曼谷", 13.75, 100.5),
                             ("台北", 25.03, 121.56), ("新加坡", 1.35, 103.82)] {
        check(!CoordinateTransform.isWithinApproximationBounds(latitude: lat, longitude: lon),
              "坐标-\(name)不套用 GCJ-02")
    }
    for (name, lat, lon) in [("北京", 39.9, 116.4), ("上海", 31.23, 121.47), ("乌鲁木齐", 43.8, 87.6),
                             ("拉萨", 29.65, 91.1), ("昆明", 25.04, 102.7), ("广州", 23.13, 113.26),
                             ("深圳", 22.54, 114.06), ("海口", 20.04, 110.2), ("哈尔滨", 45.8, 126.5),
                             ("天津", 39.1, 117.2), ("青岛", 36.07, 120.38), ("厦门", 24.48, 118.09),
                             ("香港九龙", 22.3, 114.17), ("香港西贡", 22.39, 114.35), ("香港大屿山", 22.26, 113.92),
                             ("澳门", 22.19, 113.54)] {
        check(CoordinateTransform.isWithinApproximationBounds(latitude: lat, longitude: lon),
              "坐标-\(name)套用 GCJ-02")
    }
    let p = FootprintDraft(latitude: 31, longitude: 121, timestamp: Date(timeIntervalSince1970: 10), source: "csv")
    var revisited = p
    revisited.timestamp = Date(timeIntervalSince1970: 20)
    var nearby = p
    nearby.longitude += 0.00001
    var segment = p
    segment.segmentID = "other"
    check(Set([p, p, revisited, nearby, segment].map(ImportPointIdentity.init)).count == 4,
          "导入-仅重复测量去重，折返近点和分段保留")
}
