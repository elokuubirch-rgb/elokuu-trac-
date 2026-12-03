import Foundation
import CoreLogic

func runStationarySleepChecks() {
    check(StationarySleepPolicy.radius(forAccuracy: 20) == 100, "睡眠-半径下限100米")
    check(StationarySleepPolicy.radius(forAccuracy: 65) == 130, "睡眠-半径为两倍精度")
    check(StationarySleepPolicy.radius(forAccuracy: 500) == 200, "睡眠-半径上限200米")
    check(StationarySleepPolicy.radius(forAccuracy: -1) == 100 && StationarySleepPolicy.radius(forAccuracy: .nan) == 100,
          "睡眠-无效精度取最小半径")
    check(StationarySleepPolicy.movingAccuracy(10) == 10 && StationarySleepPolicy.movingAccuracy(1000) == 100
          && StationarySleepPolicy.movingAccuracy(.nan) == 100, "睡眠-移动精度不差于100米")

    var policy = StationarySleepPolicy()
    policy.observe(stationary: true, moving: false, now: 1000)
    check(!policy.sleepDue(now: 1179, appIsActive: false), "睡眠-静止未满180秒不睡")
    check(policy.sleepDue(now: 1180, appIsActive: false), "睡眠-静止满180秒入睡")
    check(!policy.sleepDue(now: 1500, appIsActive: true), "睡眠-前台不入睡")
    check(policy.nextDeadline(appIsActive: false) == 1180, "睡眠-入睡期限")
    policy.observe(stationary: false, moving: true, now: 1100)
    check(policy.stationarySince == nil && !policy.sleepDue(now: 1500, appIsActive: false), "睡眠-移动重置静止计时")

    policy.observe(stationary: true, moving: false, now: 2000)
    policy.sleep()
    check(policy.isSleeping && policy.stopID == 1, "睡眠-入睡并记录停留编号")
    check(policy.nextDeadline(appIsActive: false) == nil, "睡眠-睡眠中无期限")

    check(policy.wake(source: .geofenceExit, now: 3000) && policy.phase == .probing, "睡眠-地理围栏离开唤醒")
    check(policy.nextDeadline(appIsActive: false) == 3120, "睡眠-唤醒后120秒观察窗")
    check(!policy.probeExpired(now: 3119, appIsActive: false) && policy.probeExpired(now: 3120, appIsActive: false),
          "睡眠-观察窗到期")
    check(!policy.probeExpired(now: 3500, appIsActive: true), "睡眠-前台不回睡")
    policy.sleep()
    check(policy.isSleeping && policy.stopID == 1, "睡眠-回睡不增加停留编号")

    check(!policy.wake(source: .significantChange, now: 3200), "睡眠-同一停留10分钟内显著变化不再唤醒")
    check(!policy.wake(source: .visit, now: 3500), "睡眠-同一停留10分钟内到访不再唤醒")
    check(!policy.wake(source: .relaunch, now: 3500), "睡眠-同一停留10分钟内重启不再唤醒")
    check(policy.isSleeping, "睡眠-被忽略的唤醒保持睡眠")
    check(policy.wake(source: .significantChange, now: 3600), "睡眠-满10分钟后显著变化可唤醒")
    policy.sleep()
    check(policy.wake(source: .geofenceExit, now: 3700), "睡眠-围栏离开不受退避限制")
    policy.sleep()
    check(policy.wake(source: .foreground, now: 3701), "睡眠-回到前台不受退避限制")

    policy.observe(stationary: false, moving: true, now: 3750)
    check(policy.phase == .awake && policy.stopID == 1, "睡眠-观察窗内出现移动恢复正常记录")
    policy.observe(stationary: true, moving: false, now: 4000)
    policy.sleep()
    check(policy.stopID == 2, "睡眠-新的停留重新编号")
    check(policy.wake(source: .significantChange, now: 4010), "睡眠-新停留不受上一次唤醒退避限制")

    var probing = StationarySleepPolicy()
    probing.sleep()
    check(probing.wake(source: .visit, now: 100), "睡眠-到访唤醒")
    check(!probing.wake(source: .significantChange, now: 110), "睡眠-观察中不重复唤醒")
    check(probing.wake(source: .geofenceExit, now: 150) && probing.probeDeadline == 270, "睡眠-观察中围栏离开延长观察窗")
    probing.resumeAwake(now: 300)
    check(probing.phase == .awake && probing.stationarySince == 300, "睡眠-放弃睡眠后重新计时")
    probing.reset()
    check(probing.phase == .awake && probing.stationarySince == nil, "睡眠-重置回到清醒")

    var saved = StationarySleepPolicy()
    saved.sleep()
    _ = saved.wake(source: .visit, now: 50)
    if let data = try? JSONEncoder().encode(saved), let restored = try? JSONDecoder().decode(StationarySleepPolicy.self, from: data) {
        check(restored == saved, "睡眠-状态可持久化还原")
    } else {
        check(false, "睡眠-状态可持久化还原")
    }

    var intent = RecordingIntent()
    check(!intent.shouldResume(alwaysAuthorized: true, recordingActive: false), "意图-默认不恢复")
    intent.userEnabled()
    check(intent.shouldResume(alwaysAuthorized: true, recordingActive: false), "意图-始终权限恢复后自动恢复记录")
    check(!intent.shouldResume(alwaysAuthorized: false, recordingActive: false), "意图-仅使用期间不恢复")
    check(!intent.shouldResume(alwaysAuthorized: true, recordingActive: true), "意图-已记录不重复恢复")
    intent.userDisabled()
    check(!intent.shouldResume(alwaysAuthorized: true, recordingActive: false), "意图-用户关闭后保持关闭")

    var stats = SleepWakeDiagnostics()
    let date = Date(timeIntervalSince1970: 10)
    stats.recordSleep(radius: 120, at: date)
    stats.recordWake(.geofenceExit, at: date)
    stats.recordWake(.visit, at: date)
    stats.recordWake(.visit, at: date)
    stats.recordBackToSleep(radius: 100, at: date)
    stats.recordIgnoredWake()
    check(stats.sleepCount == 1 && stats.backToSleepCount == 1 && stats.lastSleepRadius == 100, "诊断-睡眠计数与半径")
    check(stats.wakeCount(.visit) == 2 && stats.wakeCount(.geofenceExit) == 1 && stats.totalWakeCount == 3
          && stats.wakeCount(.relaunch) == 0 && stats.lastWakeSource == .visit && stats.ignoredWakeCount == 1,
          "诊断-按来源统计唤醒")
    stats.noteMovingReceipt(at: 100)
    stats.noteMovingReceipt(at: 101)
    stats.noteMovingReceipt(at: 160)
    stats.noteMovingReceipt(at: 165)
    check(stats.longestMovingGapSeconds == 59, "诊断-移动中最长采样间隔")
    stats.endMovingRun()
    stats.noteMovingReceipt(at: 1000)
    check(stats.longestMovingGapSeconds == 59, "诊断-移动段结束后不计入间隔")
}
