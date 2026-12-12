import Foundation
import CoreLogic

private func tunnelNetwork(kind: String) -> TunnelNetwork? {
    let json = """
    {"tunnels":[{"n":"测试","k":"\(kind)","o":false,"m":1030,"c":[22.5,114.0,22.5,114.005,22.5,114.01]}]}
    """
    return TunnelNetwork(data: Data(json.utf8))
}

func runConnectorPolishChecks() {
    let t0 = 1_700_000_000.0
    let driving = MotionActivityInterval(start: t0, end: t0 + 900, kind: .automotive, confidence: 2)
    let walking = MotionActivityInterval(start: t0 + 900, end: t0 + 1000, kind: .walking, confidence: 2)
    let decision = StopTolerancePolicy.decide(
        StopToleranceInput(now: t0 + 1000, intervals: [driving, walking], lastFastSpeedAt: nil,
                           accuracy: 10, signalDistance: 10))
    check(decision.reason == "gotOut" && decision.exitedAt == t0 + 900, "出门-记录下车时刻")
    check(StopTolerancePolicy.sleepDwell(decision, stationarySince: t0 + 960) == 120,
          "出门-停留从下车时刻起算180秒")
    check(StopTolerancePolicy.sleepDwell(decision, stationarySince: t0 + 900) == 180, "出门-同时静止时仍为180秒")
    check(StopTolerancePolicy.sleepDwell(decision, stationarySince: nil) == nil, "出门-尚未静止时不覆盖")
    var sleep = StationarySleepPolicy()
    sleep.observe(stationary: true, moving: false, now: t0 + 960)
    sleep.dwellOverride = StopTolerancePolicy.sleepDwell(decision, stationarySince: sleep.stationarySince)
    check(sleep.nextDeadline(appIsActive: false) == t0 + 1080, "出门-休眠时刻为下车后180秒")
    let waiting = StopTolerancePolicy.decide(
        StopToleranceInput(now: t0 + 1000, intervals: [driving], lastFastSpeedAt: nil, accuracy: 10, signalDistance: 10))
    check(waiting.exitedAt == nil && StopTolerancePolicy.sleepDwell(waiting, stationarySince: t0 + 960) == 600,
          "出门-路口等待沿用600秒")

    guard let path = tunnelNetwork(kind: "path"), let road = tunnelNetwork(kind: "road") else {
        check(false, "步行隧道-合成数据可加载")
        return
    }
    let enter = GapFix(latitude: 22.5, longitude: 113.9995, accuracy: 20, time: t0)
    func leave(_ seconds: Double) -> GapFix {
        GapFix(latitude: 22.5, longitude: 114.0105, accuracy: 20, time: t0 + seconds)
    }
    check(TunnelGapInference.infer(network: path, from: enter, to: leave(1_000), mode: .walking) != nil,
          "步行隧道-步行可通过")
    check(TunnelGapInference.infer(network: path, from: enter, to: leave(1_000), mode: .automotive) == nil,
          "步行隧道-开车不走")
    check(TunnelGapInference.infer(network: path, from: enter, to: leave(70)) == nil, "步行隧道-速度超过8米每秒不走")
    check(TunnelGapInference.infer(network: road, from: enter, to: leave(70), mode: .automotive) != nil,
          "步行隧道-车行隧道仍可通过")

    let a = ConnectorGapKey(from: 100.4, to: 200.6)
    check(a == ConnectorGapKey(start: 100, end: 201), "补全-键按四舍五入的秒")
    var hidden = HiddenConnectorList()
    hidden.hide(a)
    hidden.hide(a)
    check(hidden.keys.count == 1 && hidden.contains(a), "补全-重复隐藏只记一次")
    for index in 0..<(HiddenConnectorList.limit + 10) { hidden.hide(ConnectorGapKey(start: Int64(index), end: Int64(index + 1))) }
    check(hidden.keys.count == HiddenConnectorList.limit && !hidden.contains(a), "补全-隐藏列表有上限并丢弃最旧")
    let decoded = (try? JSONEncoder().encode(hidden)).flatMap { try? JSONDecoder().decode(HiddenConnectorList.self, from: $0) }
    check(decoded == hidden, "补全-隐藏列表可编码解码")
    hidden.removeAll()
    check(hidden.isEmpty, "补全-可全部恢复")

    let keys = [ConnectorGapKey(start: 1, end: 2), ConnectorGapKey(start: 3, end: 4)]
    check(ConnectorGapFilter.visible(keys, hidden: [keys[0]], enabled: true, key: { $0 }) == [keys[1]], "补全-过滤已隐藏")
    check(ConnectorGapFilter.visible(keys, hidden: [], enabled: false, key: { $0 }).isEmpty, "补全-关闭后全部不显示")
    check(ConnectorGapFilter.visible(keys, hidden: [], enabled: true, key: { $0 }) == keys, "补全-无隐藏时原样")
    check(ConnectorGapFilter.splits([keys[0]], from: 1.2, to: 1.8) && !ConnectorGapFilter.splits([keys[0]], from: 3, to: 4)
          && !ConnectorGapFilter.splits([], from: 1, to: 2), "补全-实线补全处折线断开")
}
