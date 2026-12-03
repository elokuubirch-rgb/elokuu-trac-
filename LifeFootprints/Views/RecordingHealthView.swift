import SwiftUI

struct RecordingHealthView: View {
    @State private var store = RecordingHealthStore.shared
    @State private var location = LocationService.shared
    var body: some View {
        Form {
            Section("记录状态") {
                LabeledContent("当前状态") { Text(status).multilineTextAlignment(.trailing).accessibilityIdentifier("recording-status-value") }
                LabeledContent("最近收到位置") { date(store.snapshot.lastReceiptAt) }
                LabeledContent("最近保存成功") { date(store.snapshot.lastSavedAt) }
                LabeledContent("等待清洗的点") { Text(store.snapshot.pendingWindow, format: .number) }
                LabeledContent("等待保存的点") { Text(store.snapshot.pendingWrites, format: .number) }
            }
            Section("自动记录时长") {
                RecordingDurationRows(summary: store.snapshot.durations)
            }
            Section("本次运行") {
                LabeledContent("已持久化收件") { Text(store.snapshot.rawCommitted, format: .number) }
                LabeledContent("恢复处理的样本") { Text(store.snapshot.replayed, format: .number) }
                LabeledContent("重复测量") { Text(store.snapshot.duplicateMeasurements, format: .number) }
                LabeledContent("成功交付的点") { Text(store.snapshot.materialized, format: .number) }
                LabeledContent("恢复尝试") { Text(store.snapshot.recoveryAttempts, format: .number) }
                if let delay = store.snapshot.callbackToCommitMilliseconds {
                    LabeledContent("最近收件耗时") { Text(delay, format: .number.precision(.fractionLength(1))) + Text(" ms") }
                }
            }
            Section("静止休眠与唤醒") {
                LabeledContent("进入休眠") { Text(store.sleepWake.sleepCount, format: .number) }
                LabeledContent("无移动后重新休眠") { Text(store.sleepWake.backToSleepCount, format: .number) }
                if let radius = store.sleepWake.lastSleepRadius {
                    LabeledContent("最近围栏半径") { Text(radius, format: .number.precision(.fractionLength(0))) + Text(" m") }
                }
                LabeledContent("唤醒：离开围栏") { Text(store.sleepWake.wakeCount(.geofenceExit), format: .number) }
                LabeledContent("唤醒：显著位置变化") { Text(store.sleepWake.wakeCount(.significantChange), format: .number) }
                LabeledContent("唤醒：到访离开") { Text(store.sleepWake.wakeCount(.visit), format: .number) }
                LabeledContent("唤醒：回到前台") { Text(store.sleepWake.wakeCount(.foreground), format: .number) }
                LabeledContent("唤醒：系统重新启动") { Text(store.sleepWake.wakeCount(.relaunch), format: .number) }
                LabeledContent("被忽略的唤醒") { Text(store.sleepWake.ignoredWakeCount, format: .number) }
                LabeledContent("移动中最长采样间隔") { Text(store.sleepWake.longestMovingGapSeconds, format: .number.precision(.fractionLength(0))) + Text(" s") }
            }
            Section {
                Text("关闭后台记录会保留已收到的数据。用户强制退出后，请重新打开 Trace 恢复记录；未收到的位置不会补成路线。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("recording-limit-note")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: 76).accessibilityHidden(true)
        }
        .navigationTitle("记录诊断")
    }
    @ViewBuilder private func date(_ value: Date?) -> some View {
        if let value { Text(value, format: .dateTime.month().day().hour().minute().second()) }
        else { Text("暂无记录") }
    }
    private var status: LocalizedStringKey {
        if store.modelError != nil { return "数据存储暂时不可用" }
        switch store.snapshot.storageIssue {
        case .diskFull: return "存储空间不足，请释放空间"
        case .protectedData: return "数据受保护，请解锁设备"
        case .database: return "保存暂时失败，正在重试"
        case .queueFull: return "收件暂存已满，记录可能不完整"
        case .modelUnavailable: return "数据存储暂时不可用"
        case .resetPending: return "正在清空本地数据"
        case nil: break
        }
        if !location.backgroundEnabled { return "后台记录已关闭" }
        if !location.isBackgroundLocationEnabled { return "需要始终位置权限" }
        if !location.hasFullAccuracy { return "大致定位，路线精度降低" }
        if location.systemLocationPaused || location.nextLocationRetryUptime != nil { return "正在恢复定位" }
        return store.snapshot.rawCommitted > 0 ? "本次运行已收到位置" : "等待位置更新"
    }
}
