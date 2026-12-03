import SwiftUI
import SwiftData

/// Bounded measurement inspection with explicit derived-decision replay. User edits
/// and measured/map geometry remain unavailable until their persistent layer exists.
struct ObservationEvidenceView: View {
    @Environment(\.modelContext) private var context
    @State private var date: Date = Date()
    @State private var page = 0
    @State private var rows: [ObservationEvidenceItem] = []
    @State private var hasNext = false
    @State private var totalCount = 0
    @State private var acceptedCount = 0
    @State private var failure = false
    @State private var loading = false
    @State private var reprocessor: ObservationReprocessingService?
    @State private var reprocessingTask: Task<Void, Never>?
    @State private var stage: ObservationReprocessingService.Stage?
    @State private var reprocessingMessage: LocalizedStringKey?
    @State private var confirmReprocessing = false
    @State private var reprocessingID = UUID()
    private let pageSize = 100

    var body: some View {
        List {
            Section {
                // Native iOS calendar ownership, inherited app locale, device timezone.
                VStack(alignment: .leading, spacing: 8) {
                    Text("日期")
                    DatePicker("日期", selection: $date, displayedComponents: .date)
                        .labelsHidden()
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .accessibilityIdentifier("evidence-date-picker")
                        .disabled(stage != nil)
                }
                LabeledContent("原始观测", value: failure ? "—" : totalCount.formatted())
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("evidence-total-count")
                LabeledContent("GPS 实测点", value: failure ? "—" : acceptedCount.formatted())
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("evidence-gps-count")
                Text("原始观测与实测轨迹分开计数。旧记录没有过滤前样本，不会补造历史证据。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            reprocessingSection
            Section("观测与处理原因") {
                if failure {
                    Text("定位证据读取失败，已有数据未被修改。")
                    Button("重试") { load() }
                } else if rows.isEmpty && !loading {
                    Text("这一天没有留存原始观测。开启留存后，只记录新的定位回调。")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(row.sample.timestamp, format: .dateTime.hour().minute().second())
                                .monospacedDigit()
                            Spacer()
                            Text(disposition(row.decision?.dispositionRaw))
                        }
                        Text("精度") + Text(" ±\(row.sample.horizontalAccuracy.formatted(.number.precision(.fractionLength(0)))) m")
                        Text(channel(row.sample.source)).font(.caption).foregroundStyle(.secondary)
                        if let decision = row.decision {
                            Text(reason(decision.reason)).font(.footnote)
                            if let boundary = decision.segmentBreakReasonRaw {
                                Text(boundaryReason(boundary)).font(.footnote).foregroundStyle(.secondary)
                            }
                            Text(decision.algorithmVersion).font(.caption).foregroundStyle(.secondary)
                        } else { Text("处理状态未知").font(.footnote) }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("evidence-row-\(row.decision?.dispositionRaw ?? "unknown")")
                }
            }
            Section {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) {
                        previousPage
                        pageNumber
                        nextPage
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 12) {
                        pageNumber
                        previousPage
                        nextPage
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .safeAreaPadding(.bottom, 80) // Keep final controls above the root's floating tab bar.
        .navigationTitle("定位证据")
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if loading { ProgressView() } }
        .onAppear {
            if reprocessor == nil { reprocessor = ObservationReprocessingService(container: context.container) }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["FP_EVIDENCE_REPROCESS_FIXTURE"] == "1" {
                date = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? date
            }
            #endif
            load()
        }
        .onDisappear { cancelReprocessing(announce: false) }
        .onChange(of: date) { _, _ in
            cancelReprocessing(announce: false); reprocessingMessage = nil; page = 0; load()
        }
        .alert("重新计算处理决定？", isPresented: $confirmReprocessing) {
            Button("取消", role: .cancel) { }
            Button("开始重算") { startReprocessing() }
        } message: {
            Text("将使用当前算法重新计算所选日期的留存样本。只更新算法决定，不修改原始观测、GPS 实测点、地图线路或里程。没有留存的定位不会补造。")
        }
        .onReceive(NotificationCenter.default.publisher(for: .dataRevisionChanged)) { notification in
            guard let change = notification.object as? DataRevisionChange,
                  !change.domains.intersection([.evidence, .trajectory]).isEmpty else { return }
            load()
        }
    }

    private var dayIsClosed: Bool {
        let start = Calendar.current.startOfDay(for: date)
        return Calendar.current.date(byAdding: .day, value: 1, to: start).map { $0 <= Date() } ?? false
    }

    private var reprocessingSection: some View {
        Section {
            Button("重新计算处理决定") { confirmReprocessing = true }
                .frame(minHeight: 44)
                .disabled(stage != nil || failure || totalCount == 0 || !dayIsClosed)
                .accessibilityIdentifier("evidence-reprocess")
            if let stage {
                HStack {
                    ProgressView()
                    Text(stageLabel(stage))
                }.accessibilityElement(children: .combine)
                Button("取消重算") { cancelReprocessing(announce: true) }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("evidence-reprocess-cancel")
            }
            if let reprocessingMessage {
                Text(reprocessingMessage).font(.footnote)
                    .accessibilityIdentifier("evidence-reprocess-status")
            }
            if !dayIsClosed {
                Text("仅支持已结束的日期。今天仍在采集，暂不重算。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("本批重算仅更新算法决定；完整地图重建与编辑撤销尚未开放。")
        }
    }

    private func stageLabel(_ stage: ObservationReprocessingService.Stage) -> LocalizedStringKey {
        switch stage {
        case .preparing: "正在读取留存样本…"
        case .replaying: "正在重新计算…"
        case .publishing: "正在校验并保存…"
        }
    }

    private func startReprocessing() {
        guard stage == nil, let reprocessor else { return }
        let token = UUID(); reprocessingID = token
        let selectedDate = date
        stage = .preparing; reprocessingMessage = nil
        reprocessingTask = Task { @MainActor in
            do {
                _ = try await reprocessor.submit(date: selectedDate, onStage: { next in
                    if reprocessingID == token { stage = next }
                })
                guard reprocessingID == token else { return }
                reprocessingMessage = "处理决定已更新；原始观测与实测轨迹未修改。"
                load()
            } catch is CancellationError {
                if reprocessingID == token { reprocessingMessage = "重算已取消，旧结果保持不变。" }
            } catch {
                if reprocessingID == token { reprocessingMessage = reprocessingError(error) }
            }
            if reprocessingID == token { stage = nil; reprocessingTask = nil }
        }
    }

    private func cancelReprocessing(announce: Bool) {
        let wasRunning = stage != nil
        reprocessingID = UUID()
        reprocessor?.cancel(); reprocessingTask?.cancel(); reprocessingTask = nil; stage = nil
        if announce && wasRunning { reprocessingMessage = "重算已取消，旧结果保持不变。" }
    }

    private func reprocessingError(_ error: Error) -> LocalizedStringKey {
        switch error as? ObservationReprocessingService.Failure {
        case .inputChanged: "重算期间数据发生变化，旧结果未覆盖新数据。请重新计算。"
        case .missingReceptionTime: "样本缺少接收时间，无法准确重放，未发布重算结果。"
        case .invalidEvidence: "定位证据不完整或已损坏，未发布重算结果。"
        case .invalidConfiguration: "重算配置无效，未发布新结果。"
        case .capacity: "重算范围超出容量上限，未发布新结果。"
        case .dayNotClosed: "仅支持已结束的日期。今天仍在采集，暂不重算。"
        case .noObservations: "这一天没有留存原始观测。开启留存后，只记录新的定位回调。"
        case nil: "重算保存失败，旧结果未修改。请重试。"
        }
    }

    private var previousPage: some View {
        Button("上一页") { page -= 1; load() }.disabled(page == 0 || loading)
            .frame(minHeight: 44)
            .accessibilityIdentifier("evidence-previous-page")
    }
    private var nextPage: some View {
        Button("下一页") { page += 1; load() }.disabled(!hasNext || loading)
            .frame(minHeight: 44)
            .accessibilityIdentifier("evidence-next-page")
    }
    private var pageNumber: some View {
        Text((page + 1).formatted()).monospacedDigit()
            .accessibilityLabel(Text("页码") + Text(" \(page + 1)"))
    }

    private func load() {
        loading = true
        defer { loading = false }
        do {
            let result = try ObservationEvidenceQuery.load(from: context.container, date: date,
                                                           page: page, pageSize: pageSize)
            rows = result.items; page = result.page
            totalCount = result.totalCount; acceptedCount = result.gpsPointCount
            hasNext = result.hasNext
            failure = false
        } catch { failure = true; rows = []; hasNext = false; totalCount = 0; acceptedCount = 0 }
    }

    private func disposition(_ raw: String?) -> LocalizedStringKey {
        switch raw {
        case "accepted": "算法接受"
        case "excluded": "算法排除"
        case "pending": "待定"
        default: "处理状态未知"
        }
    }
    private func channel(_ source: LocationSampleSource) -> LocalizedStringKey {
        switch source {
        case .standard: "标准定位"
        case .significantChange: "显著位置变化"
        case .visit: "系统到访回调"
        }
    }
    private func reason(_ value: String) -> LocalizedStringKey {
        switch value {
        case "finalized": "窗口校正已完成；是否入库以实测轨迹为准"
        case "recomputedFinalized": "重算已完成；仅更新算法决定，不改变实测轨迹"
        case "awaitingProcessing", "awaitingWindow": "等待处理；中断后保持待定，不自动当作已接受"
        case "quality:poorAccuracy", "quality:invalidAccuracy": "定位精度不足"
        case "quality:staleTimestamp": "定位时间过旧"
        case "quality:futureTimestamp": "定位时间在未来"
        case "quality:outOfOrder": "定位时间乱序或重复"
        case "quality:invalidCoordinate": "无效坐标"
        case "realtime:duplicate": "与前一点重复或过近"
        case "realtime:stationaryJitter": "静止漂移"
        case "realtime:obviousTeleport", "realtime:accelerationDiscontinuity": "位移或加速度异常"
        case "window:triSpike", "window:quadSpike", "window:isolated": "窗口中的异常偏移"
        case "window:redundant": "窗口中的冗余点"
        case "auxiliaryWakeOnly": "标准定位正常；辅助回调只作唤醒证据，不打断轨迹"
        default: "处理状态未知"
        }
    }
    private func boundaryReason(_ value: String) -> LocalizedStringKey {
        switch value {
        case "timeGap", "sessionBoundary": "断段：时间间隔过长"
        case "distanceGap": "断段：距离间隔过大"
        case "sourceBoundary": "断段：采集通道变化"
        case "locationRestart": "断段：定位重新启动"
        case "unreliableGap", "insufficientConnectionEvidence": "断段：连续路径证据不足"
        default: "处理状态未知"
        }
    }
}
