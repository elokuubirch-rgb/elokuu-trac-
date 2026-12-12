import Foundation
import CoreGraphics
import CoreLogic

private func line(speed: Double, count: Int, start: TimeInterval = 1_000_000) -> [TravelPoint] {
    let step = speed / 111_320
    return (0..<count).map { TravelPoint(t: start + Double($0), lat: 30 + Double($0) * step, lon: 120) }
}

private func fogAlpha(_ context: CGContext, x: Int, y: Int) -> Double {
    guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return -1 }
    return Double(data[y * context.bytesPerRow + x * 4 + 3]) / 255
}

func runTravelModeChecks() {
    check(TravelModeClassifier.mode(speed: 1.2, motion: nil) == .walk
          && TravelModeClassifier.mode(speed: 3, motion: nil) == .walk
          && TravelModeClassifier.mode(speed: 3, motion: .running) == .run
          && TravelModeClassifier.mode(speed: 6, motion: nil) == .cycle
          && TravelModeClassifier.mode(speed: 20, motion: nil) == .car
          && TravelModeClassifier.mode(speed: 80, motion: .automotive) == .flight,
          "出行方式-按速度分类步行跑步骑行开车飞行")
    check(TravelModeClassifier.mode(speed: 15, motion: .automotive) == .car
          && TravelModeClassifier.mode(speed: 15, motion: .walking) == .car
          && TravelModeClassifier.mode(speed: 5, motion: .cycling) == .cycle,
          "出行方式-运动传感器优先但与速度矛盾时回退速度")

    let walking = line(speed: 1.4, count: 30)
    check(TravelModeClassifier.spans(walking, intervals: []).map(\.mode) == [.walk],
          "出行方式-匀速步行只有一段")
    let intervals = [MotionActivityInterval(start: 1_000_000, end: 1_000_015, kind: .running, confidence: 2),
                     MotionActivityInterval(start: 1_000_015, end: 1_000_040, kind: .cycling, confidence: 2)]
    let motionModes = TravelModeClassifier.segmentModes(line(speed: 3, count: 30), intervals: intervals)
    check(motionModes.first == .run && motionModes[20] == .cycle,
          "出行方式-运动区间覆盖时采用传感器类型")

    var mixed = line(speed: 1.4, count: 20)
    let last = mixed[mixed.count - 1]
    for index in 1...20 {
        mixed.append(TravelPoint(t: last.t + Double(index), lat: last.lat + Double(index) * 15 / 111_320, lon: 120))
    }
    let spans = TravelModeClassifier.spans(mixed, intervals: [])
    check(spans.map(\.mode) == [.walk, .car] && spans.first?.start == 0 && spans.last?.end == 1
          && spans[0].end == spans[1].start && spans[0].end > 0.05 && spans[0].end < 0.2,
          "出行方式-模式变化处拆段且分数首尾相接", "\(spans)")

    let jump = [TravelPoint(t: 0, lat: 22.3, lon: 114.0), TravelPoint(t: 7_200, lat: 39.9, lon: 116.4)]
    check(TravelModeClassifier.segmentModes(jump, intervals: []) == [.flight],
          "出行方式-超长跳变判飞行")
    check(TravelModeClassifier.segmentModes(walking, intervals: [], fixed: .cycle).allSatisfy { $0 == .cycle },
          "出行方式-指定运动类型直接采用")
    check(TravelMode(activityType: "HKWorkoutActivityTypeRunning") == .run
          && TravelMode(activityType: "cycling") == .cycle && TravelMode(activityType: nil) == nil,
          "出行方式-运动类型名映射")
    check(TravelModeClassifier.segmentModes([walking[0]], intervals: []).isEmpty
          && TravelModeClassifier.spans([], intervals: []).isEmpty, "出行方式-点数不足为空")

    let totals = TravelModeClassifier.totals(mixed + [TravelPoint(t: 9_000_000, lat: 30.5, lon: 120),
                                                      TravelPoint(t: 9_000_001, lat: 30.5, lon: 120.00001)],
                                             intervals: [])
    check((totals.seconds[.walk] ?? 0) > 15 && (totals.seconds[.car] ?? 0) > 15
          && (totals.meters[.car] ?? 0) > 200 && (totals.seconds[.flight] ?? 0) == 0,
          "出行方式-按模式累计时长与距离且跳过大空档", "\(totals)")

    let base = Date(timeIntervalSince1970: 1_000_000)
    func snap(_ seconds: Double, _ lat: Double, trajectory: String) -> FootprintSnapshot {
        FootprintSnapshot(lat: lat, lon: 120, t: base.addingTimeInterval(seconds),
                          source: FootprintSource.gps.rawValue, trajectoryID: trajectory,
                          sessionID: trajectory, segmentID: trajectory)
    }
    let stats = TravelModeClassifier.totals(snapshots: [
        snap(0, 30, trajectory: "a"), snap(10, 30.0001, trajectory: "a"),
        snap(20, 30.0002, trajectory: "a"), snap(30, 30.5, trajectory: "b"),
        snap(40, 30.5001, trajectory: "b"),
        FootprintSnapshot(lat: 31, lon: 120, t: base.addingTimeInterval(50),
                          source: FootprintSource.photo.rawValue)
    ], intervals: [])
    check((stats.seconds[.walk] ?? 0) == 30 && stats.seconds.values.reduce(0, +) == 30,
          "出行方式-统计只用轨迹点并在轨迹边界断开", "\(stats)")

    let points = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)]
    let lengths = RouteSlicer.cumulativeLengths(points)
    let first = RouteSlicer.slice(points, lengths: lengths, from: 0, to: 0.25)
    let second = RouteSlicer.slice(points, lengths: lengths, from: 0.25, to: 1)
    check(lengths == [0, 10, 20] && first == [CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0)]
          && second == [CGPoint(x: 5, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 10)],
          "折线切片-按长度比例切段并保留拐点", "\(first) \(second)")

    let aurora = TrackColorPreset.aurora
    check(aurora.hasGradient && aurora.gradientColor(at: 0) == aurora.historyStops[0]
          && aurora.gradientColor(at: 1) == aurora.historyStops[2]
          && aurora.gradientColor(at: 0.5) == aurora.historyStops[1]
          && aurora.gradientColor(at: .nan) == aurora.historyStops[0]
          && !TrackColorPreset.lavender.hasGradient && !TrackColorPreset.byMode.hasGradient,
          "渐变预设-沿线取色与端点")
    let byMode = TrackColorPreset.byMode
    check(TrackColorPreset.all.contains(byMode) && byMode.isByMode
          && byMode.lineColor == TrackColorPreset.lavender.lineColor
          && TrackColorPreset.preset(id: "bymode") == byMode
          && TrackStyle(mode: .lines, presetID: "bymode", size: 0.5, opacity: 0.5).usesModeColors,
          "出行方式配色-作为预设并保持基础色")

    var hidden = TrackStyle()
    hidden.hiddenModes = [.car, .flight]
    check(TrackStyle.decoded(hidden.encoded()) == hidden
          && TrackStyle.decoded(Data("{\"mode\":\"lines\"}".utf8)).hiddenModes.isEmpty,
          "出行方式筛选-存取一致且旧存档为空")

    var book = TrackStyleRecipeBook()
    check(!book.add(name: "   ", style: hidden) && book.recipes.isEmpty, "配方-空名称被拒绝")
    check(book.add(name: "  夜景  ", style: hidden) && book.recipes.first?.name == "夜景"
          && book.recipes.first?.style.hiddenModes.isEmpty == true, "配方-保存去除空白且不含筛选")
    for index in 1..<TrackStyleRecipeBook.maximumCount { book.add(name: "r\(index)", style: TrackStyle()) }
    check(book.recipes.count == 20 && book.isFull && !book.add(name: "多余", style: TrackStyle())
          && book.recipes.count == 20, "配方-最多20个")
    let restored = TrackStyleRecipeBook.decoded(book.encoded())
    check(restored == book && restored.recipes.first?.name == "r19", "配方-编码后解码一致且新的在前")
    let removedID = book.recipes[3].id
    book.remove(id: removedID)
    check(book.recipes.count == 19 && !book.recipes.contains { $0.id == removedID } && !book.isFull,
          "配方-删除后可再添加")
    check(TrackStyleRecipeBook.decoded(Data("garbage".utf8)).recipes.isEmpty
          && TrackStyleRecipeBook.decoded(nil).recipes.isEmpty, "配方-损坏存档为空")
    let suite = UserDefaults(suiteName: "TravelModeChecks")!
    suite.removePersistentDomain(forName: "TravelModeChecks")
    book.save(to: suite)
    check(TrackStyleRecipeBook.load(from: suite) == book, "配方-写入UserDefaults后读回一致")
    suite.removePersistentDomain(forName: "TravelModeChecks")

    let space = CGColorSpaceCreateDeviceRGB()
    if let context = CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8, bytesPerRow: 480,
                               space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        TrackFogRaster.paint(in: context, rect: CGRect(x: 0, y: 0, width: 120, height: 60),
                             fogColor: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
                             polylines: [[CGPoint(x: 10, y: 30), CGPoint(x: 110, y: 30)]], dots: [],
                             clearWidth: 24)
        let center = fogAlpha(context, x: 60, y: 30)
        let rim = fogAlpha(context, x: 60, y: 30 + 11)
        let between = fogAlpha(context, x: 60, y: 30 + 9)
        let far = fogAlpha(context, x: 60, y: 5)
        check(center < 0.02 && far > 0.98 && rim > 0.6 && rim < 1 && between > center && between < rim,
              "迷雾-孔洞边缘羽化渐变", "center=\(center) between=\(between) rim=\(rim) far=\(far)")
    } else {
        check(false, "迷雾-无法创建位图上下文")
    }
}
