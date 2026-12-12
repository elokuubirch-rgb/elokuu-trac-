import Foundation
import SQLite3
import CoreLogic

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private func walk(count: Int, seed: UInt64, withOptionals: Bool) -> [RoutePointValue] {
    var rng = SeededGenerator(state: seed)
    var lat = 31.2304123456789
    var lon = 121.4737098765432
    var altitude = 12.3456
    var time = 1_700_000_000.123456
    var points: [RoutePointValue] = []
    for index in 0..<count {
        lat += Double.random(in: -0.00003...0.00003, using: &rng)
        lon += Double.random(in: -0.00003...0.00003, using: &rng)
        altitude += Double.random(in: -0.4...0.4, using: &rng)
        time += Double.random(in: 0.9...1.1, using: &rng)
        let optional = withOptionals && index % 7 != 3
        points.append(RoutePointValue(
            latitude: lat, longitude: lon, altitude: altitude,
            timestamp: Date(timeIntervalSince1970: time),
            horizontalAccuracy: optional ? Double.random(in: 3...12, using: &rng) : nil,
            verticalAccuracy: optional && index % 2 == 0 ? Double.random(in: 3...12, using: &rng) : nil,
            speed: optional ? Double.random(in: 0...3, using: &rng) : nil,
            course: optional && index % 5 != 0 ? Double.random(in: 0...359, using: &rng) : nil,
            segmentIndex: optional ? index / 400 : nil,
            pointIndex: optional ? index % 400 : nil))
    }
    return points
}

private func allMatch(_ lhs: [RoutePointValue], _ rhs: [RoutePointValue]) -> Bool {
    lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { WorkoutRouteCodec.matches($0, $1) }
}

private func exec(_ db: OpaquePointer?, _ sql: String) -> Bool {
    sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
}

func runWorkoutRouteCodecChecks() {
    let full = walk(count: 5_000, seed: 7, withOptionals: true)
    let fullData = WorkoutRouteCodec.encode(full)
    let fullDecoded = fullData.flatMap(WorkoutRouteCodec.decode)
    check(fullDecoded.map { allMatch($0, full) } == true, "路线编码-随机轨迹含可选字段往返一致")
    check(fullDecoded.map { zip($0, full).allSatisfy {
        abs($0.latitude - $1.latitude) <= 1e-7 && abs($0.longitude - $1.longitude) <= 1e-7
            && abs($0.timestamp.timeIntervalSince($1.timestamp)) <= 0.001
    } } == true, "路线编码-经纬度1e-7与时间1ms精度")
    if let fullData {
        let bytesPerPoint = Double(fullData.count) / Double(full.count)
        print("INFO  路线编码-含可选字段每点字节数 \(String(format: "%.2f", bytesPerPoint))")
        check(bytesPerPoint < 40, "路线编码-压缩后每点小于40字节", "\(bytesPerPoint)")
    } else {
        check(false, "路线编码-含可选字段可编码")
    }

    let plain = walk(count: 20_000, seed: 11, withOptionals: false)
    let plainData = WorkoutRouteCodec.encode(plain)
    check(plainData.flatMap(WorkoutRouteCodec.decode).map { allMatch($0, plain) } == true,
          "路线编码-仅必填字段往返一致")
    if let plainData {
        print("INFO  路线编码-仅必填字段每点字节数 \(String(format: "%.2f", Double(plainData.count) / Double(plain.count)))")
    }

    let optionalFields = [
        RoutePointValue(latitude: 1, longitude: 2, altitude: 3,
                        timestamp: Date(timeIntervalSince1970: 100)),
        RoutePointValue(latitude: -89.9999999, longitude: -179.9999999, altitude: -50.5,
                        timestamp: Date(timeIntervalSince1970: 101.001),
                        horizontalAccuracy: 0, verticalAccuracy: -1, speed: 0, course: 0,
                        segmentIndex: 0, pointIndex: 0),
        RoutePointValue(latitude: 90, longitude: 180, altitude: 8_848.86,
                        timestamp: Date(timeIntervalSince1970: 99.5),
                        horizontalAccuracy: nil, verticalAccuracy: 5, speed: nil, course: 359.9,
                        segmentIndex: nil, pointIndex: 12)
    ]
    let optionalDecoded = WorkoutRouteCodec.encode(optionalFields).flatMap(WorkoutRouteCodec.decode)
    check(optionalDecoded.map { allMatch($0, optionalFields) } == true
            && optionalDecoded?[0].horizontalAccuracy == nil
            && optionalDecoded?[0].segmentIndex == nil
            && optionalDecoded?[1].speed == 0
            && optionalDecoded?[2].pointIndex == 12,
          "路线编码-可选字段缺失与零值区分")

    check(WorkoutRouteCodec.encode([]).flatMap(WorkoutRouteCodec.decode)?.isEmpty == true,
          "路线编码-空路线往返")
    check(WorkoutRouteCodec.summary(of: []) == nil, "路线编码-空路线无摘要")
    let summary = WorkoutRouteCodec.summary(of: optionalFields)
    check(summary?.pointCount == 3 && summary?.minLatitude == -89.9999999
            && summary?.maxLongitude == 180 && abs((summary?.startTime.timeIntervalSince1970 ?? 0) - 99.5) < 1e-6
            && abs((summary?.endTime.timeIntervalSince1970 ?? 0) - 101.001) < 1e-6, "路线编码-摘要包含范围与时间")

    var nanPoint = optionalFields[0]
    nanPoint.latitude = .nan
    var infiniteMetric = optionalFields[0]
    infiniteMetric.speed = .infinity
    check(WorkoutRouteCodec.encode([nanPoint]) == nil && WorkoutRouteCodec.encode([infiniteMetric]) == nil,
          "路线编码-非有限数值拒绝编码")

    var rng = SeededGenerator(state: 99)
    let garbage = Data((0..<256).map { _ in UInt8.random(in: 0...255, using: &rng) })
    var badVersion = fullData ?? Data()
    if !badVersion.isEmpty { badVersion[badVersion.startIndex] = 9 }
    let truncated = fullData.map { Data($0.prefix($0.count / 2)) } ?? Data()
    var flipped = fullData ?? Data()
    if flipped.count > 40 { for offset in 10..<30 { flipped[flipped.startIndex + offset] ^= 0xFF } }
    check(WorkoutRouteCodec.decode(Data()) == nil && WorkoutRouteCodec.decode(Data([1])) == nil
            && WorkoutRouteCodec.decode(garbage) == nil && WorkoutRouteCodec.decode(Data([1] + garbage)) == nil
            && WorkoutRouteCodec.decode(badVersion) == nil && WorkoutRouteCodec.decode(truncated) == nil,
          "路线编码-损坏或版本不符数据返回nil")
    let flippedResult = WorkoutRouteCodec.decode(flipped)
    check(flippedResult == nil || flippedResult.map { !allMatch($0, full) } == true,
          "路线编码-位翻转不会被当作原数据")

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("route-vacuum-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = directory.appendingPathComponent("test.store")
    var db: OpaquePointer?
    var prepared = sqlite3_open(store.path, &db) == SQLITE_OK
    prepared = prepared && exec(db, "PRAGMA journal_mode=WAL")
    prepared = prepared && exec(db, "CREATE TABLE bulk(id INTEGER PRIMARY KEY, payload BLOB)")
        && exec(db, "CREATE TABLE keep(id INTEGER PRIMARY KEY, name TEXT)")
        && exec(db, "INSERT INTO keep(name) VALUES ('a'),('b')")
    prepared = prepared && exec(db, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2000) INSERT INTO bulk(payload) SELECT zeroblob(4096) FROM n")
    prepared = prepared && exec(db, "DELETE FROM bulk WHERE id > 100")
    sqlite3_close(db)
    check(prepared, "SQLite维护-准备测试库")
    let notWorthwhile = SQLiteStoreMaintenance.vacuumIfWorthwhile(
        at: store, availableBytes: 1 << 30, minimumReclaimableBytes: 1 << 40)
    var notWorthwhileOK = false
    if case .skippedNotWorthwhile = notWorthwhile { notWorthwhileOK = true }
    check(notWorthwhileOK, "SQLite维护-回收量不足时跳过")
    let noSpace = SQLiteStoreMaintenance.vacuumIfWorthwhile(
        at: store, availableBytes: 1_024, minimumReclaimableBytes: 1)
    var noSpaceOK = false
    if case .skippedInsufficientSpace = noSpace { noSpaceOK = true }
    check(noSpaceOK, "SQLite维护-磁盘空间不足时跳过")
    let outcome = SQLiteStoreMaintenance.vacuumIfWorthwhile(
        at: store, availableBytes: 1 << 30, minimumReclaimableBytes: 1)
    var shrunk = false
    if case let .vacuumed(before, after) = outcome {
        shrunk = after.fileBytes < before.fileBytes / 4 && after.freePages == 0
    }
    check(shrunk, "SQLite维护-清理后文件缩小", "\(outcome)")
    var verify: OpaquePointer?
    var survivors: Int32 = -1
    if sqlite3_open(store.path, &verify) == SQLITE_OK {
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(verify, "SELECT (SELECT count(*) FROM bulk) * 1000 + (SELECT count(*) FROM keep)",
                              -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW {
            survivors = sqlite3_column_int(statement, 0)
        }
        sqlite3_finalize(statement)
    }
    sqlite3_close(verify)
    check(survivors == 100_002, "SQLite维护-清理后数据保留", "\(survivors)")
    check(SQLiteStoreMaintenance.footprint(at: directory.appendingPathComponent("missing.store")) == nil,
          "SQLite维护-缺失文件不会被创建")
}
