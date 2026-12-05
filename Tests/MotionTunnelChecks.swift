import Foundation
import CoreLogic

private func resourceData(_ name: String) -> Data? {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    return try? Data(contentsOf: root.appendingPathComponent("LifeFootprints/Resources/\(name)"))
}

private func syntheticTunnels(oneway: Bool) -> TunnelNetwork? {
    let json = """
    {"tunnels":[{"n":"测试隧道","k":"road","o":\(oneway),"m":1030,"c":[22.5,114.0,22.5,114.005,22.5,114.01]}]}
    """
    return TunnelNetwork(data: Data(json.utf8))
}

func runMotionTunnelChecks() {
    let t0 = 1_700_000_000.0
    let samples = [
        MotionActivitySample(time: t0, kind: .walking, confidence: 2),
        MotionActivitySample(time: t0 + 100, kind: .unknown, confidence: 1),
        MotionActivitySample(time: t0 + 110, kind: .walking, confidence: 1),
        MotionActivitySample(time: t0 + 200, kind: .automotive, confidence: 0),
        MotionActivitySample(time: t0 + 300, kind: .automotive, confidence: 2),
        MotionActivitySample(time: t0 + 310, kind: .stationary, confidence: 2),
        MotionActivitySample(time: t0 + 600, kind: .cycling, confidence: 2)
    ]
    let reduced = MotionActivityReducer.reduce(samples, until: t0 + 900)
    check(reduced.map(\.kind) == [.walking, .stationary, .cycling], "运动-归并合并同类并丢弃低置信与短暂片段",
          "\(reduced.map(\.kind))")
    check(reduced.first.map { $0.start == t0 && $0.end == t0 + 200 } == true, "运动-同类相邻片段首尾合并")
    check(reduced.last.map { $0.end == t0 + 900 } == true, "运动-最后一段延伸到截止时间")
    let replaced = MotionActivityReducer.replacing(reduced, with: [
        MotionActivityInterval(start: t0 + 500, end: t0 + 1000, kind: .automotive, confidence: 2)
    ], from: t0 + 500, now: t0 + 1000)
    check(replaced.last?.kind == .automotive && replaced.dropFirst().first.map { $0.end <= t0 + 500 } == true,
          "运动-用新数据替换时旧片段被截断")
    check(MotionActivityReducer.pruned(reduced, now: t0 + 30 * 24 * 3600).isEmpty, "运动-超过7天的片段被清理")
    let encoded = try? JSONEncoder().encode(reduced)
    check(encoded.flatMap { try? JSONDecoder().decode([MotionActivityInterval].self, from: $0) } == reduced,
          "运动-片段可编码解码")

    let index = TrafficSignalIndex(coordinates: [22.5, 114.0, 22.6, 114.1])
    check(index.count == 2, "路口-索引计数")
    check(index.nearestDistance(lat: 22.5003, lon: 114.0)! > 30 && index.nearestDistance(lat: 22.5003, lon: 114.0)! < 36,
          "路口-最近距离约33米")
    check(index.nearestDistance(lat: 22.5, lon: 114.0021) == nil, "路口-超过200米范围返回空")
    check(index.nearestDistance(lat: 95, lon: 0) == nil, "路口-非法坐标返回空")
    if let data = resourceData("signals-shenzhen.json"), let real = TrafficSignalIndex(data: data) {
        check(real.count > 9_000, "路口-深圳数据可加载", "\(real.count)")
        check(real.nearestDistance(lat: 22.40002, lon: 113.97446) == 0, "路口-深圳数据命中首个路口")
    } else {
        check(false, "路口-深圳数据可加载")
    }

    func decide(_ intervals: [MotionActivityInterval], fast: TimeInterval? = nil, signal: Double? = nil,
                accuracy: Double = 10, now: TimeInterval = t0 + 1000) -> StopToleranceDecision {
        StopTolerancePolicy.decide(StopToleranceInput(now: now, intervals: intervals, lastFastSpeedAt: fast,
                                                     accuracy: accuracy, signalDistance: signal))
    }
    let driving = MotionActivityInterval(start: t0, end: t0 + 1000, kind: .automotive, confidence: 2)
    check(decide([driving], signal: 30).dwell == 600, "红灯-开车在路口附近等待600秒")
    check(decide([driving], signal: 30, accuracy: 60).dwell == 600 && decide([driving], signal: 55, accuracy: 60).dwell == 600,
          "红灯-路口半径随精度放大")
    check(decide([driving], signal: 200).dwell == 300, "红灯-车内堵车且不在路口300秒")
    check(decide([driving]).dwell == 300, "红灯-无路口数据时仍按车内堵车")
    let cycling = MotionActivityInterval(start: t0, end: t0 + 1000, kind: .cycling, confidence: 2)
    check(decide([cycling], signal: 30).dwell == 600, "红灯-骑车在路口附近600秒")
    check(decide([cycling], signal: 200).dwell == 180, "红灯-骑车不在路口恢复180秒")
    check(decide([], fast: t0 + 900, signal: 20).dwell == 600, "红灯-只有速度证据也能在路口容忍")
    check(decide([], fast: t0 + 900, signal: nil).dwell == 180, "红灯-只有速度证据且不在路口为180秒")
    check(decide([], fast: t0 + 100, signal: 20).dwell == 180, "红灯-速度证据超过10分钟失效")
    check(decide([], signal: 10).dwell == 180 && decide([]).mode == .none, "红灯-没有车辆证据保持180秒")
    let walkingNow = MotionActivityInterval(start: t0 + 930, end: t0 + 1000, kind: .walking, confidence: 2)
    check(decide([MotionActivityInterval(start: t0, end: t0 + 930, kind: .automotive, confidence: 2), walkingNow],
                 signal: 10).dwell == 180, "红灯-下车步行满60秒后回到180秒")
    let justStopped = MotionActivityInterval(start: t0 + 960, end: t0 + 1000, kind: .stationary, confidence: 2)
    check(decide([MotionActivityInterval(start: t0, end: t0 + 960, kind: .automotive, confidence: 2), justStopped],
                 signal: 10).dwell == 600, "红灯-静止不足60秒仍按路口容忍")
    let parked = MotionActivityInterval(start: t0 + 900, end: t0 + 1000, kind: .stationary, confidence: 2)
    check(decide([MotionActivityInterval(start: t0, end: t0 + 900, kind: .automotive, confidence: 2), parked],
                 signal: 10).dwell == 600, "红灯-路口静止仍保持600秒")
    let walkedAway = MotionActivityInterval(start: t0 + 900, end: t0 + 1000, kind: .walking, confidence: 2)
    check(decide([MotionActivityInterval(start: t0, end: t0 + 900, kind: .automotive, confidence: 2), walkedAway],
                 signal: 10).dwell == 180, "红灯-下车步行满60秒回到180秒")
    check(decide([MotionActivityInterval(start: t0, end: t0 + 900, kind: .automotive, confidence: 2), parked],
                 signal: 500).dwell == 180, "红灯-远离路口静止满60秒回到180秒")

    var sleep = StationarySleepPolicy()
    sleep.observe(stationary: true, moving: false, now: 1_000)
    check(sleep.nextDeadline(appIsActive: false) == 1_180, "休眠-默认停留180秒")
    sleep.dwellOverride = 600
    check(sleep.nextDeadline(appIsActive: false) == 1_600 && !sleep.sleepDue(now: 1_200, appIsActive: false)
          && sleep.sleepDue(now: 1_600, appIsActive: false), "休眠-单次停留覆盖生效")
    check((try? JSONEncoder().encode(sleep)).flatMap { try? JSONDecoder().decode(StationarySleepPolicy.self, from: $0) }?
        .dwellOverride == nil, "休眠-停留覆盖不写入存档")

    var policy = BackgroundTrackingPolicy()
    let base = Date(timeIntervalSince1970: t0)
    check(policy.observe(source: .standard, motion: nil, now: base, appIsActive: false).travelMode == .unknown,
          "出行模式-无运动数据保持未知")
    policy.noteActivity(.automotive)
    check(policy.observe(source: .standard, motion: nil, now: base, appIsActive: false).travelMode == .automotive,
          "出行模式-运动识别开车")
    policy.noteActivity(.cycling)
    check(policy.observe(source: .standard, motion: nil, now: base, appIsActive: false).travelMode == .pedestrian,
          "出行模式-运动识别骑行按步行类")
    policy.noteActivity(.stationary)
    check(policy.observe(source: .standard, motion: nil, now: base, appIsActive: false).travelMode == .pedestrian,
          "出行模式-运动变静止后沿用速度判断")

    guard let tunnels = syntheticTunnels(oneway: true), let twoWay = syntheticTunnels(oneway: false) else {
        check(false, "隧道-合成数据可加载")
        return
    }
    let enter = GapFix(latitude: 22.5, longitude: 113.9995, accuracy: 20, time: t0)
    let leave = GapFix(latitude: 22.5, longitude: 114.0105, accuracy: 20, time: t0 + 70)
    let crossing = TunnelGapInference.infer(network: tunnels, from: enter, to: leave, mode: .automotive)
    check(crossing?.name == "测试隧道", "隧道-出入口附近的缺口被识别")
    check(crossing.map { $0.coordinates.count >= 5 && $0.coordinates.first == MetroCoordinate(latitude: 22.5, longitude: 113.9995)
        && $0.coordinates.last == MetroCoordinate(latitude: 22.5, longitude: 114.0105) } == true, "隧道-折线从入口前经隧道到出口后")
    check(crossing.map { abs($0.meters - 1_133) < 15 } == true, "隧道-路径长度含两端偏移", "\(String(describing: crossing?.meters))")
    check(TunnelGapInference.infer(network: tunnels, from: enter, to: leave, mode: .walking) == nil, "隧道-步行速度不可能时拒绝")
    check(TunnelGapInference.infer(network: tunnels, from: leave, to: GapFix(latitude: 22.5, longitude: 113.9995, time: t0 + 140),
                                   mode: .automotive) == nil, "隧道-单向隧道不允许反向通过")
    check(TunnelGapInference.infer(network: twoWay, from: GapFix(latitude: 22.5, longitude: 114.0105, time: t0),
                                   to: GapFix(latitude: 22.5, longitude: 113.9995, time: t0 + 70),
                                   mode: .automotive)?.coordinates.dropFirst().first.map { $0.longitude > 114.0 } == true,
          "隧道-双向隧道可反向通过")
    check(TunnelGapInference.infer(network: tunnels, from: enter,
                                   to: GapFix(latitude: 22.5, longitude: 114.0105, accuracy: 20, time: t0 + 5)) == nil,
          "隧道-缺口短于8秒不处理")
    check(TunnelGapInference.infer(network: tunnels, from: enter,
                                   to: GapFix(latitude: 22.5, longitude: 114.0105, accuracy: 20, time: t0 + 1_300)) == nil,
          "隧道-缺口长于20分钟不处理")
    check(TunnelGapInference.infer(network: tunnels, from: GapFix(latitude: 22.51, longitude: 113.9995, time: t0), to: leave) == nil,
          "隧道-入口偏离太远不匹配")
    check(TunnelGapInference.infer(network: tunnels, from: GapFix(latitude: 22.5, longitude: 113.9987, accuracy: 100, time: t0),
                                   to: leave, mode: .automotive) != nil, "隧道-低精度放宽入口半径")
    check(TunnelGapInference.infer(network: tunnels, from: GapFix(latitude: 22.5, longitude: 114.001, time: t0),
                                   to: GapFix(latitude: 22.5, longitude: 114.0105, time: t0 + 40), mode: .automotive)?.coordinates.count ?? 0 >= 4,
          "隧道-入口后一点的定位也能衔接")

    if let data = resourceData("tunnels-shenzhen.json"), let real = TunnelNetwork(data: data) {
        check(real.tunnels.count > 600, "隧道-深圳数据可加载", "\(real.tunnels.count)")
        let found = TunnelGapInference.infer(
            network: real, from: GapFix(latitude: 22.752054, longitude: 114.20208, time: t0),
            to: GapFix(latitude: 22.755033, longitude: 114.209914, time: t0 + 60), mode: .automotive)
        check(found?.name == "深圳外环高速", "隧道-真实数据外环高速隧道", "\(String(describing: found?.name))")
    } else {
        check(false, "隧道-深圳数据可加载")
    }

    let home = GapFix(latitude: 22.5, longitude: 114.0, time: t0)
    let taxi = GapFix(latitude: 22.5, longitude: 114.0015, time: t0 + 7_200)
    let walkOut = [MotionActivityInterval(start: t0 + 7_000, end: t0 + 7_200, kind: .walking, confidence: 2)]
    check(DepartureGapInference.infer(from: home, to: taxi, intervals: walkOut)?.kind == .walking, "出门-步行到打车点补一段连线")
    check(DepartureGapInference.infer(from: home, to: taxi, intervals: []) == nil, "出门-没有运动数据不补线")
    check(DepartureGapInference.infer(from: home, to: GapFix(latitude: 22.5, longitude: 114.0005, time: t0 + 7_200),
                                      intervals: walkOut) == nil, "出门-距离不足80米不补线")
    check(DepartureGapInference.infer(from: home, to: taxi, intervals: [
        MotionActivityInterval(start: t0 + 7_170, end: t0 + 7_200, kind: .walking, confidence: 2)]) == nil,
          "出门-移动不足60秒不补线")
    check(DepartureGapInference.infer(from: home, to: taxi, intervals: [
        MotionActivityInterval(start: t0 + 7_000, end: t0 + 7_200, kind: .stationary, confidence: 2)]) == nil,
          "出门-仅静止不补线")
    check(DepartureGapInference.infer(from: home, to: GapFix(latitude: 22.6, longitude: 114.0, time: t0 + 7_200),
                                      intervals: walkOut) == nil, "出门-步行速度不可能时不补线")
    check(DepartureGapInference.infer(from: home, to: taxi, intervals: [
        MotionActivityInterval(start: t0 + 7_150, end: t0 + 7_200, kind: .walking, confidence: 2),
        MotionActivityInterval(start: t0 + 6_900, end: t0 + 7_000, kind: .walking, confidence: 2)])?.movementStart == t0 + 6_900,
          "出门-取缺口内最早的移动起点")
    check(GapTravelMode(.running) == .walking && GapTravelMode(.stationary) == .unknown, "出行模式-运动类型映射")
}
