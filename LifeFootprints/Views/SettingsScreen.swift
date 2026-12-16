import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import UIKit

struct SettingsScreen: View {
    @Environment(\.modelContext) private var context
    @AppStorage("theme") private var themeRaw = AppTheme.crimson.rawValue
    @AppStorage("appLanguage") private var appLanguageRaw = AppLanguage.simplifiedChinese.rawValue
    @AppStorage("reviewRecentDedupEnabled") private var reviewRecentDedupEnabled = true
    @AppStorage(LocationService.islandIndicatorKey) private var islandIndicator = false
    @AppStorage(HealthKitSyncCoordinator.automaticSyncEnabledKey)
    private var healthAutomaticSync = false

    @State private var busyText: String?
    @State private var scanProgress: Double?
    @State private var resultAlert: SettingsResultAlert?
    @State private var showImporter = false
    @State private var csvImport: CSVImportPresentation?
    @State private var showClearConfirm = false
    @State private var showClearTrajectoryCacheConfirm = false
    @State private var showEvidenceConsent = false
    @AppStorage(ObservationEvidenceStore.enabledKey) private var rawEvidenceEnabled = false
    @State private var evidenceCount = 0
    @State private var evidenceFailure: ObservationEvidenceStore.Failure?
    @State private var exportDocument: ExportDocument?
    @State private var temporaryExportURL: URL?
    @State private var exportTask: Task<Void, Never>?
    @State private var customMapSources: [CustomMapSource] = []
    @State private var locationService = LocationService.shared
    @State private var routeCompletion = RouteCompletionStore.shared
    @State private var motionPrompt = MotionPermissionPrompt.shared
    @State private var trajectoryCacheSnapshot =
        TrajectoryCacheDiskSnapshot(bytes: 0, budgetState: .normal)

    private var theme: AppTheme { AppTheme(rawValue: themeRaw) ?? .crimson }
    private var language: AppLanguage {
        AppLanguage(rawValue: appLanguageRaw) ?? .simplifiedChinese
    }

    var body: some View {
        #if DEBUG
        let _ = PerformanceDiagnostics.event("SettingsScreen.body")
        #endif
        NavigationStack {
            Form {
                automaticRecordingSection
                reviewSection
                mapSection
                dataBackupSection
                cacheSection
                generalSection
                dataManagementSection
            }
            .navigationTitle("设置")
            .listSectionSpacing(.custom(26))
            .overlay { operationOverlay }
            .alert(item: $resultAlert) { result in
                Alert(title: Text(result.title), message: Text(result.message),
                      dismissButton: .default(Text("好")))
            }
            .alert("清除所有本地数据？", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) {}
                Button("清除所有数据", role: .destructive) { resetAllLocalData() }
            } message: {
                Text("这会删除 Trace 保存在本机的照片索引、足迹、运动路线、回顾记录、导入数据、原始定位证据与处理原因，以及相关缓存。\n\n不会删除系统相册中的原始照片，也不会删除 Apple 健康中的原始数据。")
            }
            .alert("清理轨迹缓存？", isPresented: $showClearTrajectoryCacheConfirm) {
                Button("取消", role: .cancel) {}
                Button("清理", role: .destructive) { clearTrajectoryCache() }
            } message: {
                Text("不会删除足迹、照片或运动记录。下次打开地图时可能需要重新生成轨迹缓存。")
            }
            .alert("保留原始定位证据？", isPresented: $showEvidenceConsent) {
                Button("取消", role: .cancel) {}
                Button("开启留存") { rawEvidenceEnabled = true }
            } message: {
                Text("将保留被过滤的定位样本，包含位置、时间和精度。最多 5 万条或 32 MiB 样本载荷；达到上限停止新增并提示，不自动过期或删除。关闭只停止新增，已保存样本仍保留，并包含在完整备份中。")
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.commaSeparatedText, .plainText, .data],
                          allowsMultipleSelection: false,
                          onCompletion: handleImport)
            .sheet(item: $csvImport) { presentation in
                CSVImportView(result: presentation.result, importToken: presentation.token) { saved, skipped in
                    resultAlert = SettingsResultAlert(
                        title: ImportFeedback.title(saved),
                        message: ImportFeedback.summary(saved, skipped: skipped))
                    csvImport = nil
                }
            }
            .sheet(item: $exportDocument, onDismiss: {
                if let temporaryExportURL {
                    try? FileManager.default.removeItem(at: temporaryExportURL)
                    self.temporaryExportURL = nil
                }
            }) { document in
                ActivityShareSheet(items: [document.url])
            }
        }
        .preferredColorScheme(.dark)
        .task {
            while !Task.isCancelled {
                evidenceCount = ObservationEvidenceStore.shared.recordCount
                evidenceFailure = ObservationEvidenceStore.shared.failure
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onAppear {
            #if DEBUG
            PerformanceDiagnostics.event("SettingsScreen.onAppear")
            PerformanceDiagnostics.endTransition("Stats->Settings")
            #endif
            customMapSources = MapSourceStore.load()
            refreshTrajectoryCacheSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .mapSourcesChanged)) { _ in
            customMapSources = MapSourceStore.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: .regionDataChanged)) { _ in
            customMapSources = MapSourceStore.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: .localDataReset)) { _ in
            csvImport = nil
        }
        .onDisappear {
            #if DEBUG
            PerformanceDiagnostics.event("SettingsScreen.onDisappear")
            PerformanceDiagnostics.endTransition("Settings->Stats")
            #endif
        }
    }

    @ViewBuilder
    private var automaticRecordingSection: some View {
        Section("自动记录") {
            Toggle(isOn: Binding(
                get: { locationService.isBackgroundLocationEnabled },
                set: { locationService.setBackgroundFootprints($0) }
            )) {
                SettingsLabel(
                    "后台位置",
                    subtitle: locationService.isBackgroundLocationEnabled
                        ? "已开启，持续记录；移动时自动提高精度" : "关闭")
            }
            .accessibilityIdentifier("background-location-toggle")

            Toggle(isOn: Binding(
                get: { locationService.highPerformanceEnabled },
                set: { locationService.setHighPerformance($0) }
            )) {
                SettingsLabel("高性能模式", subtitle: highPerformanceSubtitle)
            }
            .disabled(!locationService.isBackgroundLocationEnabled)
            .accessibilityIdentifier("high-performance-toggle")

            Toggle(isOn: Binding(
                get: { islandIndicator },
                set: { islandIndicator = $0; locationService.setIslandIndicator($0) }
            )) {
                SettingsLabel("灵动岛显示定位", subtitle: "关闭后后台记录照常，只是不显示蓝色标记")
            }
            .accessibilityIdentifier("island-indicator-toggle")

            SettingsLabel(
                "定位精度", subtitle: "系统位置授权状态",
                value: LocationService.shared.hasFullAccuracy ? "精确" : "大致")

            Button { motionPrompt.openFromSettings() } label: {
                SettingsLabel("运动与健身", subtitle: "用来分清走路、骑车和坐车", value: motionPermissionText)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("motion-permission-row")

            SettingsLabel("运行状态", value: backgroundRuntimeText)

            SettingsLabel("后台刷新", value: backgroundRefreshText)

            SettingsLabel("最近位置回调", value: lastLocationCallbackText)

            NavigationLink { RecordingHealthView() } label: {
                SettingsLabel("记录诊断", subtitle: "查看收件、保存和异常状态")
            }
            .accessibilityIdentifier("recording-health-link")

            Toggle(isOn: Binding(get: { rawEvidenceEnabled }, set: { enabled in
                if enabled { showEvidenceConsent = true } else { rawEvidenceEnabled = false }
            })) {
                SettingsLabel("原始定位证据", subtitle: "包括被过滤样本；仅本机留存，不自动删除")
            }
            .accessibilityIdentifier("raw-evidence-toggle")
            SettingsLabel("已留存观测", value: evidenceCount.formatted())
            if let evidenceFailure {
                Text(evidenceFailureText(evidenceFailure))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            NavigationLink { ObservationEvidenceView() } label: {
                Label("按日期检查定位证据", systemImage: "list.bullet.clipboard")
            }
            .accessibilityIdentifier("observation-evidence-link")
            Text("轨迹 CSV 只导出已保存实测点；原始观测和过滤原因包含在完整备份中。")
                .font(.footnote).foregroundStyle(.secondary)

            Toggle(isOn: Binding(
                get: { healthAutomaticSync },
                set: { updateHealthAutomaticSync($0) }
            )) {
                SettingsLabel("自动同步 Apple 健康", subtitle: "自动同步运动路线")
            }
            .disabled(!HealthKitService.isAvailable || busyText != nil)
            .accessibilityIdentifier("health-auto-sync-toggle")
        }
    }

    private func evidenceFailureText(_ error: ObservationEvidenceStore.Failure) -> LocalizedStringKey {
        switch error {
        case .capacity: "原始观测已达容量上限，停止新增；已有观测和实测轨迹仍保留"
        case .invalidSample: "无效数值样本未留存；实测轨迹仍独立处理"
        case .unavailable, .writeFailed, .identityConflict: "原始观测留存异常；请重试或先创建完整备份"
        }
    }

    private var highPerformanceSubtitle: LocalizedStringKey {
        if !locationService.highPerformanceEnabled { return "停下时省电休眠；打开后 GPS 一直工作，更准但更费电" }
        if locationService.systemLowPowerMode { return "系统低电量模式中，已暂时回到省电" }
        return "GPS 一直工作，不休眠，最高精度"
    }

    private var motionPermissionText: String {
        _ = motionPrompt.statusVersion
        switch MotionPermissionState.current {
        case .allowed: return String(localized: "已允许")
        case .denied: return String(localized: "未允许")
        case .notAsked: return String(localized: "未询问")
        }
    }

    private var backgroundRuntimeText: String {
        switch locationService.backgroundRuntimeState {
        case .disabled:
            return String(localized: "已关闭")
        case .permissionRequired:
            return String(localized: "需要“始终”位置权限")
        case .foreground:
            return String(localized: "前台定位")
        case .backgroundHighAccuracy:
            return String(localized: "后台高精度")
        case .backgroundLowPower:
            return String(localized: "后台低功耗")
        case .recovering:
            return String(localized: "正在恢复")
        }
    }

    private var backgroundRefreshText: String {
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available:
            return String(localized: "允许")
        case .denied:
            return String(localized: "关闭")
        case .restricted:
            return String(localized: "受限")
        @unknown default:
            return String(localized: "受限")
        }
    }

    private var lastLocationCallbackText: String {
        guard let date = locationService.lastLocationCallbackAt else {
            return String(localized: "尚未收到")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder
    private var reviewSection: some View {
        Section("回顾") {
            Toggle(isOn: $reviewRecentDedupEnabled) {
                SettingsLabel("近期不重复回顾", subtitle: "减少近期已经看过的照片再次出现")
            }
        }
    }

    private var regionCityCount: Int { RegionCatalog.shared.snapshot().cities.count }

    @ViewBuilder
    private var mapSection: some View {
        Section {
            NavigationLink {
                MapSourceManagementView()
            } label: {
                SettingsLabel("自定义地图源", subtitle: "添加或管理自定义地图样式",
                              value: "\(customMapSources.count) 个")
            }
            NavigationLink {
                RegionDataView()
            } label: {
                SettingsLabel("城市数据", subtitle: "下载所在城市的地铁、隧道与路口数据",
                              value: "\(regionCityCount) 个")
            }
            Toggle(isOn: $routeCompletion.enabled) {
                SettingsLabel("自动补全路线", subtitle: "隧道、地铁和出门那段，按地图补上")
            }
            .accessibilityIdentifier("route-completion-toggle")
            if routeCompletion.hiddenCount > 0 {
                Button("恢复已删除的补全路线") { routeCompletion.restoreAll() }
                    .accessibilityIdentifier("route-completion-restore")
            }
        } header: {
            Text("地图")
        } footer: {
            if TopographicMapConfiguration.apiKey != nil {
                Text("地铁、隧道与路口数据 © OpenStreetMap 贡献者\n地图瓦片 © MapTiler · © OpenStreetMap 贡献者")
            } else {
                Text("地铁、隧道与路口数据 © OpenStreetMap 贡献者")
            }
        }
    }

    @ViewBuilder
    private var dataBackupSection: some View {
        Section {
            Button { rescan() } label: {
                SettingsLabel("重新扫描相册", subtitle: "更新 Trace 中的照片索引",
                              showsChevron: true)
            }
            .disabled(busyText != nil)
            .accessibilityIdentifier("rescan-photos")

            Button { chooseImportFile() } label: {
                SettingsLabel("导入 CSV 文件", subtitle: "从其他服务导入足迹数据",
                              showsChevron: true)
            }
            .disabled(busyText != nil)
            .accessibilityIdentifier("import-csv")

            Button { exportCSV() } label: {
                SettingsLabel("导出轨迹 CSV", subtitle: "从本机数据库导出足迹与运动路线",
                              showsChevron: true)
            }
            .disabled(busyText != nil)
            .accessibilityIdentifier("export-tracks-csv")

            Button { exportBackup() } label: {
                SettingsLabel("创建 Trace 备份", subtitle: "保存记录、偏好与回顾状态",
                              showsChevron: true)
            }
            .disabled(busyText != nil)
            .accessibilityIdentifier("export-trace-backup")

            NavigationLink {
                RestoreBackupView()
            } label: {
                SettingsLabel("恢复 Trace 备份", subtitle: "校验备份并替换本机数据", showsChevron: true)
            }
            .disabled(busyText != nil)
            .accessibilityIdentifier("restore-trace-backup")
        } header: {
            Text("数据与备份")
        } footer: {
            Text("备份不含相册原图，且未加密；请保存到可信位置。")
        }
    }

    @ViewBuilder
    private var cacheSection: some View {
        Section("缓存") {
            NavigationLink { StorageUsageView() } label: {
                SettingsLabel("存储空间", subtitle: "查看各部分占用，快满时提醒")
            }
            .accessibilityIdentifier("storage-usage-link")

            SettingsLabel(
                "轨迹缓存",
                subtitle: trajectoryCacheSubtitle,
                value: ByteCountFormatter.string(
                    fromByteCount: trajectoryCacheSnapshot.bytes,
                    countStyle: .file))

            Button {
                showClearTrajectoryCacheConfirm = true
            } label: {
                SettingsLabel(
                    "清理轨迹缓存",
                    subtitle: "只清理可重新生成的地图轨迹数据",
                    showsChevron: true)
            }
            .disabled(trajectoryCacheSnapshot.bytes == 0)
            .accessibilityIdentifier("clear-trajectory-cache")
        }
    }

    private var trajectoryCacheSubtitle: LocalizedStringKey {
        switch trajectoryCacheSnapshot.budgetState {
        case .normal:
            return "用于加快地图和轨迹加载"
        case .aboveSoftBudget:
            return "已超过 96 MB 软预算，可安全清理"
        case .aboveHardBudget:
            return "已超过 128 MB 硬预算，可安全清理"
        }
    }

    @ViewBuilder
    private var generalSection: some View {
        Section("通用") {
            NavigationLink {
                AppearanceSettingsView(themeRaw: $themeRaw)
            } label: {
                SettingsLabel("外观", value: theme.name)
            }
            NavigationLink {
                LanguageSettingsView(appLanguageRaw: $appLanguageRaw)
            } label: {
                SettingsLabel("语言", value: language.nativeName)
            }
            NavigationLink { AppVersionView() } label: {
                SettingsLabel("版本信息", value: AppBuildInfo.current.versionText)
            }
            .accessibilityIdentifier("app-version-link")
        }
    }

    @ViewBuilder
    private var dataManagementSection: some View {
        Section("数据管理") {
            Button("清除所有本地数据", role: .destructive) {
                showClearConfirm = true
            }
            .accessibilityIdentifier("reset-all-local-data")
        }
    }

    @ViewBuilder
    private var operationOverlay: some View {
        if let busyText {
            ZStack {
                Color.black.opacity(0.5).ignoresSafeArea()
                VStack(spacing: 12) {
                    if let scanProgress {
                        ProgressView(value: scanProgress)
                            .frame(width: 150)
                        Text("\(Int(scanProgress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                    Text(busyText)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    if exportTask != nil {
                        Button("取消导出") { exportTask?.cancel() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private func rescan() {
        guard busyText == nil, let token = LocalImportCoordinator.shared.capture() else { return }
        busyText = "正在扫描相册…"
        scanProgress = 0
        let container = context.container
        Task.detached(priority: .userInitiated) {
            let status = await PhotoScanner.requestAccess()
            guard status == .authorized || status == .limited else {
                await MainActor.run {
                    guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                    busyText = nil
                    scanProgress = nil
                    resultAlert = SettingsResultAlert(
                        title: "无法扫描相册", message: "请在系统设置中允许 Trace 访问照片。")
                }
                return
            }
            guard LocalImportCoordinator.shared.isCurrent(token) else { return }
            let sync = await PhotoIndexSyncService.forContainer(container)
            let saved = await sync.synchronize { done, total in
                guard total > 0 else { return }
                Task { @MainActor in
                    guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                    scanProgress = min(1, Double(done) / Double(total))
                }
            }
            await MainActor.run {
                guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                busyText = nil
                scanProgress = nil
                resultAlert = SettingsResultAlert(
                    title: ImportFeedback.title(saved), message: ImportFeedback.summary(saved))
            }
            Task { @MainActor in
                guard LocalImportCoordinator.shared.isCurrent(token), saved.status == .completed else { return }
                await PhotoThumbnailGenerator.generateForPending(
                    in: context, progress: { _, _ in })
                for _ in 0..<2 {
                    guard LocalImportCoordinator.shared.isCurrent(token) else { break }
                    if await RegionService.geocodeNextBatch(in: context) == 0 { break }
                }
            }
        }
    }

    private func updateHealthAutomaticSync(_ enabled: Bool) {
        healthAutomaticSync = enabled
        if enabled {
            importHealthForAutomaticSync()
        } else {
            Task { await HealthKitSyncCoordinator.shared.disableAutomaticSync() }
        }
    }

    private func importHealthForAutomaticSync() {
        guard HealthKitService.isAvailable else {
            healthAutomaticSync = false
            return
        }
        busyText = "正在请求健康权限…"
        let container = context.container
        Task.detached(priority: .userInitiated) {
            _ = await HealthKitService.requestAndImport(
                container: container, enableAutomaticSync: true) { text in
                    Task { @MainActor in busyText = text }
                }
            await MainActor.run { busyText = nil }
        }
    }

    private func exportCSV() {
        beginExport(status: String(localized: "正在导出轨迹…")) {
            try FootprintExportService.exportCSV(from: $0)
        }
    }

    private func exportBackup() {
        beginExport(status: String(localized: "正在创建备份…")) {
            try TraceBackupService.create(from: $0)
        }
    }

    private func beginExport(
        status: String,
        operation: @escaping @Sendable (ModelContainer) throws -> URL
    ) {
        guard busyText == nil else { return }
        busyText = status
        let container = context.container
        exportTask = Task.detached(priority: .userInitiated) {
            let result = Result { try operation(container) }
            await MainActor.run {
                exportTask = nil
                busyText = nil
                switch result {
                case .success(let url):
                    temporaryExportURL = url
                    exportDocument = ExportDocument(url: url)
                case .failure(is CancellationError):
                    break
                case .failure(let error):
                    resultAlert = SettingsResultAlert(
                        title: String(localized: "导出失败"),
                        message: error.localizedDescription)
                }
            }
        }
    }

    private func refreshTrajectoryCacheSnapshot() {
        Task {
            trajectoryCacheSnapshot = await Task.detached(priority: .utility) {
                PersistentTrajectoryCache.shared.diskSnapshot(
                    additionalDerivedBytes: PersistentRouteLODCache.shared.diskBytes())
            }.value
        }
    }

    private func clearTrajectoryCache() {
        PersistentTrajectoryCache.shared.clear()
        MapDisplaySnapshotStore.shared.clear()
        StatsSnapshotStore.shared.clear()
        PhotoTrajectoryAssociationStore.shared.clear()
        PersistentRouteLODCache.shared.clear()
        TrajectoryResolutionCache.shared.invalidate()
        refreshTrajectoryCacheSnapshot()
        resultAlert = SettingsResultAlert(
            title: "轨迹缓存已清理",
            message: "足迹、照片和运动记录均未删除。")
    }

    private func resetAllLocalData() {
        busyText = "正在清除本地数据…"
        scanProgress = nil
        Task {
            do {
                try await DataManagementService.resetAllLocalData(in: context)
                customMapSources = []
                busyText = nil
                resultAlert = SettingsResultAlert(
                    title: "已清除", message: "Trace 保存在本机的数据已清除。")
            } catch {
                busyText = nil
                resultAlert = SettingsResultAlert(
                    title: "清除失败", message: error.localizedDescription)
            }
        }
    }

    private func chooseImportFile() {
        guard busyText == nil else { return }
        #if DEBUG && targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if env["FP_UI_TEST"] == "1", env["FP_ISOLATED_REVIEW_STORE"] == "1",
           let scenario = env["FP_CSV_MAPPING_TEST"],
           let token = LocalImportCoordinator.shared.capture() {
            let csv = scenario == "missing-time"
                ? "latitude,longitude\n31,121\n31.001,121.001\n"
                : "latitude,longitude,time\n31,121,2026-09-11 08:00:00\n31,121,2026-09-11 08:00:01\n31,121,bad-date\n31,121,2026-09-11 08:00:00\n"
            csvImport = CSVImportPresentation(result: CSVParser.parse(csv), token: token)
            return
        }
        #endif
        showImporter = true
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard busyText == nil, case .success(let urls) = result, let url = urls.first,
              let token = LocalImportCoordinator.shared.capture() else { return }
        busyText = "正在解析文件…"
        Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let text = CSVParser.decode(data) else {
                await MainActor.run {
                    guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                    busyText = nil
                    resultAlert = SettingsResultAlert(
                        title: "导入失败", message: "无法读取所选文件。")
                }
                return
            }
            let parsed = CSVParser.parse(text)
            await MainActor.run {
                guard LocalImportCoordinator.shared.isCurrent(token) else { return }
                busyText = nil
                guard parsed.error == nil, !parsed.rows.isEmpty else {
                    resultAlert = SettingsResultAlert(
                        title: ImportFeedback.text("Import incomplete"),
                        message: ImportFeedback.text("No valid CSV rows. Check the file and quoted fields."))
                    return
                }
                csvImport = CSVImportPresentation(result: parsed, token: token)
            }
        }
    }
}

private struct SettingsLabel: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    let value: String?
    let showsChevron: Bool

    init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil,
         value: String? = nil, showsChevron: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.showsChevron = showsChevron
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let value {
                Text(value).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct AppearanceSettingsView: View {
    @Binding var themeRaw: String

    var body: some View {
        Form {
            Section("足迹主题") {
                ForEach(AppTheme.allCases) { theme in
                    Button { themeRaw = theme.rawValue } label: {
                        HStack(spacing: 12) {
                            Circle().fill(theme.color).frame(width: 24, height: 24)
                            Text(theme.name).foregroundStyle(.primary)
                            Spacer()
                            if theme.rawValue == themeRaw {
                                Image(systemName: "checkmark").foregroundStyle(theme.color)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LanguageSettingsView: View {
    @Binding var appLanguageRaw: String

    var body: some View {
        Form {
            Section("语言") {
                ForEach(AppLanguage.allCases) { language in
                    Button {
                        appLanguageRaw = language.rawValue
                        AppLanguage.syncAppleLanguages(language.rawValue)
                    } label: {
                        HStack {
                            Text(language.nativeName).foregroundStyle(.primary)
                            Spacer()
                            if language.rawValue == appLanguageRaw {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("语言")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsResultAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct CSVImportPresentation: Identifiable {
    let id = UUID()
    let result: CSVParseResult
    let token: LocalImportCoordinator.Token
}

private struct ExportDocument: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
