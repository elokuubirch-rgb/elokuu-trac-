import Foundation
import CoreLogic

func runRecordedActivityContinuityChecks() {
    let radius = 600.0
    func sample(_ id: String, seconds: Double, x: Double, y: Double,
                segment: String, speed: Double?, activity: String? = nil) -> TrajectorySample {
        TrajectorySample(
            id: id, source: .coreLocation, sessionID: "synthetic-turn",
            segmentID: segment, activityType: activity,
            latitude: 22.68 + y / 111_195,
            longitude: 113.99 + x / (111_195 * cos(22.68 * .pi / 180)),
            timestamp: Date(timeIntervalSince1970: 1_795_000_000 + seconds),
            horizontalAccuracy: 5, speed: speed)
    }
    let before = (-2...0).map {
        sample("before-\($0)", seconds: Double($0) * 10,
               x: radius, y: Double($0) * 15, segment: "slow", speed: 1.5)
    }
    let turn = (0..<6).map { index in
        let seconds = 45.0 + Double(index) * 5
        let angle = seconds * 12 / radius
        return sample("turn-\(index)", seconds: seconds,
                      x: radius * cos(angle), y: radius * sin(angle),
                      segment: "curve", speed: 12)
    }
    let plan = RecordedActivityPlanner.plan(
        trajectories: TrajectoryBuilder.build(samples: before + turn))
    check(plan.activities.count == 1,
          "行程-低速通过路口后连续大半径车辆转弯不拆行程",
          "activities=\(plan.activities.count) reasons=\(plan.boundaryDecisions.map(\.reason.rawValue))")
    check(plan.activities.first?.segmentIDs.count == 2,
          "行程-同一活动仍保留定位缺口的两个原始段")
    check(plan.roadBridges.count == 1 && plan.roadBridges.first?.activityType == "vehicle",
          "行程-转弯的短缺口只请求车辆道路几何验证")

    let fastStart = sample("fast-start", seconds: 0, x: 0, y: 0,
                           segment: "start", speed: nil)
    let fast = (0..<5).map {
        sample("fast-\($0)", seconds: 40 + Double($0) * 5,
               x: 1_200 + Double($0) * 150, y: 0, segment: "fast", speed: nil)
    }
    let fastPlan = RecordedActivityPlanner.plan(
        trajectories: TrajectoryBuilder.build(samples: [fastStart] + fast))
    check(fastPlan.activities.count == 1,
          "行程-无系统速度的连续大巴点用段内几何支持同一活动")
    check(fastPlan.roadBridges.isEmpty,
          "行程-1200米未知路程不因活动合并而虚构道路")

    let jump = sample("jump", seconds: 40, x: 1_500, y: 0,
                      segment: "jump", speed: 30)
    let jumpPlan = RecordedActivityPlanner.plan(
        trajectories: TrajectoryBuilder.build(samples: before + [jump]))
    check(jumpPlan.activities.count == 2 && jumpPlan.roadBridges.isEmpty,
          "行程-单个高速点不覆盖步行证据合并跳跃")

    let walkingAfterJump = (0..<3).map {
        sample("walk-after-\($0)", seconds: 40 + Double($0) * 5,
               x: 1_500 + Double($0) * 7.5, y: 0, segment: "walk-after",
               speed: $0 == 0 ? 15 : 1.5)
    }
    let outlierPlan = RecordedActivityPlanner.plan(
        trajectories: TrajectoryBuilder.build(samples: before + walkingAfterJump))
    check(outlierPlan.activities.count == 2 && outlierPlan.roadBridges.isEmpty,
          "行程-三个步行点中一个错误15米每秒速度不提升为车辆")

    for (elapsed, distance) in [(601.0, 1_000.0), (40.0, 3_000.0)] {
        let start = sample("vehicle-start", seconds: 0, x: 0, y: 0,
                           segment: "start", speed: 12, activity: "vehicle")
        let end = sample("vehicle-end", seconds: elapsed, x: distance, y: 0,
                         segment: "end", speed: 12, activity: "vehicle")
        let rejected = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: [start, end]))
        check(rejected.activities.count == 2 && rejected.roadBridges.isEmpty,
              "行程-车辆仍拒绝长停顿或极端跳跃 \(Int(elapsed))秒")
    }

    let walking = sample("walk", seconds: 0, x: 0, y: 0,
                         segment: "walk", speed: 1.5, activity: "walking")
    let cycling = sample("cycle", seconds: 40, x: 100, y: 0,
                         segment: "cycle", speed: 4, activity: "cycling")
    // Separate explicit sessions carry independent explicit modes.
    let modeChange = RecordedActivityPlanner.plan(trajectories:
        TrajectoryBuilder.build(samples: [walking]) + TrajectoryBuilder.build(samples: [cycling]))
    check(modeChange.activities.count == 2
          && modeChange.boundaryDecisions.first?.reason == .activityChanged,
          "行程-明确步行骑行切换仍分开活动")
}
