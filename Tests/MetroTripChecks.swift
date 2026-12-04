import Foundation
import CoreLogic

private func loadMetroNetwork() -> MetroNetwork? {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let url = root.appendingPathComponent("LifeFootprints/Resources/metro-shenzhen.json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return MetroNetwork(data: data)
}

func runMetroTripChecks() {
    guard let network = loadMetroNetwork() else {
        check(false, "地铁-线路数据可加载")
        return
    }
    check(network.lines.count >= 17 && network.stationNames.count >= 300, "地铁-线路数据可加载")

    let zhangbei = (lat: 22.69547, lon: 114.24640)
    let pingshanwei = (lat: 22.69400, lon: 114.33802)
    let yanzihu = (lat: 22.69169, lon: 114.37253)

    let morningStart = MetroFix(latitude: zhangbei.lat, longitude: zhangbei.lon, time: 0)
    let morningTransfer = MetroFix(latitude: pingshanwei.lat, longitude: pingshanwei.lon, time: 981)
    let morningEnd = MetroFix(latitude: yanzihu.lat, longitude: yanzihu.lon, time: 1_780)

    let first = MetroTripInference.infer(network: network, from: morningStart, to: morningTransfer)
    check(first?.stationSequence == ["嶂背", "坪山围"] && first?.lineNames == ["14号线"],
          "地铁-早高峰嶂背到坪山围走14号线", "\(String(describing: first?.stationSequence))")
    let second = MetroTripInference.infer(network: network, from: morningTransfer,
                                          to: MetroFix(latitude: yanzihu.lat, longitude: yanzihu.lon, time: 1_694))
    check(second?.stationSequence == ["坪山围", "燕子湖"] && second?.lineNames == ["16号线"],
          "地铁-早高峰坪山围到燕子湖走16号线", "\(String(describing: second?.stationSequence))")

    let coarse = [
        MetroCoarseSample(latitude: 22.70, longitude: 114.28, accuracy: 1_414, time: 200),
        MetroCoarseSample(latitude: 22.69, longitude: 114.31, accuracy: 3_000, time: 500),
        MetroCoarseSample(latitude: 22.69, longitude: 114.34, accuracy: 5_560, time: 900)
    ]
    let whole = MetroTripInference.infer(network: network, from: morningStart, to: morningEnd, coarse: coarse)
    check(whole?.stationSequence == ["嶂背", "坪山围", "燕子湖"]
          && whole?.lineNames == ["14号线", "16号线"],
          "地铁-早高峰整段换乘还原", "\(String(describing: whole?.stationSequence))")
    check(whole.map { $0.legs.allSatisfy { $0.coordinates.count >= 2 } && $0.totalMeters > 14_000
        && $0.stationsPassed == $0.legs.reduce(0) { $0 + $1.stationsPassed } } == true,
          "地铁-线形坐标来自线路形状")
    let wholeStart = whole?.legs.first?.coordinates.first
    check(wholeStart.map {
        GeoMath.distanceMeters(from: ($0.latitude, $0.longitude), to: zhangbei) < 400
    } == true, "地铁-线形起点在入口站附近")

    let eveningStart = MetroFix(latitude: yanzihu.lat, longitude: yanzihu.lon, time: 0)
    let eveningEnd = MetroFix(latitude: 22.69552, longitude: 114.24642, time: 1_786)
    let evening = MetroTripInference.infer(network: network, from: eveningStart, to: eveningEnd)
    check(evening?.stationSequence == ["燕子湖", "坪山围", "嶂背"]
          && evening?.lineNames == ["16号线", "14号线"],
          "地铁-晚高峰反向还原", "\(String(describing: evening?.stationSequence))")

    let remote = MetroTripInference.infer(
        network: network,
        from: MetroFix(latitude: 22.80, longitude: 114.00, time: 0),
        to: MetroFix(latitude: 22.82, longitude: 114.05, time: 900))
    check(remote == nil, "地铁-远离站点不匹配")

    let tooFast = MetroTripInference.infer(
        network: network, from: morningStart,
        to: MetroFix(latitude: pingshanwei.lat, longitude: pingshanwei.lon, time: 240))
    check(tooFast == nil, "地铁-速度过快不匹配")
    let tooSlow = MetroTripInference.infer(
        network: network, from: morningStart,
        to: MetroFix(latitude: pingshanwei.lat, longitude: pingshanwei.lon, time: 7_000))
    check(tooSlow == nil, "地铁-速度过慢不匹配")
    let tooShort = MetroTripInference.infer(
        network: network, from: morningStart,
        to: MetroFix(latitude: pingshanwei.lat, longitude: pingshanwei.lon, time: 60))
    check(tooShort == nil, "地铁-间隔不足2分钟不匹配")
    let sameStation = MetroTripInference.infer(
        network: network, from: morningStart,
        to: MetroFix(latitude: 22.69552, longitude: 114.24642, time: 900))
    check(sameStation == nil, "地铁-进出同站不匹配")

    check(MetroTripInference.isPlausibleConnector(from: MetroFix(latitude: 30, longitude: 120, time: 0),
                                                  to: MetroFix(latitude: 30.1, longitude: 120, time: 900)),
          "地铁-不匹配但合理的行程使用直线连接")
    check(!MetroTripInference.isPlausibleConnector(from: MetroFix(latitude: 30, longitude: 120, time: 0),
                                                   to: MetroFix(latitude: 30.5, longitude: 120, time: 300)),
          "地铁-不合理速度不连接")
    check(!MetroTripInference.isPlausibleConnector(from: MetroFix(latitude: 30, longitude: 120, time: 0),
                                                   to: MetroFix(latitude: 30.0001, longitude: 120, time: 900)),
          "地铁-短距离不连接")

    check(UndergroundMovementEvidence.isMovement(
        latitude: 22.70, longitude: 114.28, accuracy: 1_414, goodAccuracyLimit: 150,
        lastGoodLatitude: zhangbei.lat, lastGoodLongitude: zhangbei.lon), "地下-远离末次良好定位计为移动证据")
    check(!UndergroundMovementEvidence.isMovement(
        latitude: 22.6956, longitude: 114.2466, accuracy: 1_414, goodAccuracyLimit: 150,
        lastGoodLatitude: zhangbei.lat, lastGoodLongitude: zhangbei.lon), "地下-原地粗定位不计为移动证据")
    check(!UndergroundMovementEvidence.isMovement(
        latitude: 22.70, longitude: 114.28, accuracy: 9_000, goodAccuracyLimit: 150,
        lastGoodLatitude: zhangbei.lat, lastGoodLongitude: zhangbei.lon), "地下-精度过差不计")
    check(!UndergroundMovementEvidence.isMovement(
        latitude: 22.70, longitude: 114.28, accuracy: 20, goodAccuracyLimit: 150,
        lastGoodLatitude: zhangbei.lat, lastGoodLongitude: zhangbei.lon), "地下-良好定位不是粗定位证据")
    check(!UndergroundMovementEvidence.isMovement(
        latitude: 22.70, longitude: 114.28, accuracy: 1_414, goodAccuracyLimit: 150,
        lastGoodLatitude: nil, lastGoodLongitude: nil), "地下-没有基准良好定位不计")

    var policy = StationarySleepPolicy()
    policy.observe(stationary: true, moving: false, now: 1_000)
    policy.noteMovementEvidence(now: 1_100)
    check(!policy.sleepDue(now: 1_500, appIsActive: false), "地下-5分钟内有移动证据不入睡")
    policy.observe(stationary: true, moving: false, now: 1_150)
    check(policy.stationarySince == nil, "地下-证据期内不按静止计时")
    policy.observe(stationary: true, moving: false, now: 1_400)
    check(policy.nextDeadline(appIsActive: false) == 1_580, "地下-证据过期后重新按静止计时")
    check(!policy.sleepDue(now: 1_579, appIsActive: false) && policy.sleepDue(now: 1_580, appIsActive: false),
          "地下-证据过期后恢复静止入睡")
    var wokenProbe = StationarySleepPolicy()
    wokenProbe.sleep()
    _ = wokenProbe.wake(source: .geofenceExit, now: 10)
    wokenProbe.noteMovementEvidence(now: 20)
    check(wokenProbe.phase == .awake, "地下-观察期内出现移动证据恢复清醒")
}
