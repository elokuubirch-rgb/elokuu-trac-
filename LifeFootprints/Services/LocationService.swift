import Foundation
import CoreLocation
import UIKit

enum BackgroundLocationRuntimeState {
    case disabled
    case permissionRequired
    case foreground
    case backgroundHighAccuracy
    case backgroundLowPower
    case recovering
}

enum CurrentLocationRequestState: Equatable {
    case idle, waiting, ready, permissionRequired, unavailable
}

@Observable
@MainActor
final class LocationService: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared: LocationService = {
        #if DEBUG && targetEnvironment(simulator)
        if let fixture = StartupLocationFixture.makeService() { return fixture }
        #endif
        return LocationService(wakeupManager: CLLocationManager(), recording: RecordingServices.coordinator,
                               diagnostics: .shared,
                               activitySession: RecordingLocationSession(defaults: .standard, diagnostics: .shared),
                               geofence: SystemStopGeofence(),
                               motion: .shared,
                               regionData: .shared)
    }()

    private let manager: LocationManaging
    private let wakeupManager: LocationManaging?
    private let defaults: UserDefaults
    private let writer: TrackPointBatchWriter
    private let configuration: LocationFilterConfiguration
    private let recording: RecordingRecoveryCoordinator?
    @ObservationIgnored private let diagnostics: RecordingDiagnostics?
    @ObservationIgnored private let executionMonitor: RecordingExecutionMonitor?
    private var recordingProgressRevision: UInt64 = 0
    private var durablePendingCount = 0
    private(set) var recordingStorageError: String?
    private(set) var liveTrackSnapshot = LiveTrackSnapshot.empty
    private var pipeline = CoreLocationPipeline()
    private var recorder = AutomaticTrajectoryRecorder()
    private var backgroundPolicy = BackgroundTrackingPolicy()
    private let geofence: StopGeofenceMonitoring?
    private let sleepConfiguration: StationarySleepConfiguration
    private let wallClock: () -> TimeInterval
    private var sleepPolicy = StationarySleepPolicy()
    private var recordingIntent = RecordingIntent()
    private(set) var sleepWakeDiagnostics = SleepWakeDiagnostics()
    private var sleepTask: Task<Void, Never>?
    private var sleepGeneration = 0
    private var sleepArming = false
    private var relaunchWakePending = false
    private var lastGoodFix: (latitude: Double, longitude: Double)?
    private let motion: MotionActivityService?
    private let regionData: RegionDataService?
    private var lastFastSpeedAt: TimeInterval?
    private var lastSleepBeganAt: TimeInterval?
    private var lastStopToleranceKey = ""
    private var geofenceHeld = true
    private static let sleepPolicyKey = "recordingSleepPolicyV1"
    private static let intentKey = "recordingIntentV1"
    static let highPerformanceKey = "recordingHighPerformanceV1"
    static let islandIndicatorKey = "recordingIslandIndicatorV1"
    private var showsIslandIndicator: Bool { defaults.bool(forKey: Self.islandIndicatorKey) }

    func setIslandIndicator(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.islandIndicatorKey)
        manager.showsBackgroundLocationIndicator = isBackgroundLocationEnabled && enabled
    }
    private(set) var highPerformanceEnabled: Bool
    private(set) var systemLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservationIgnored private var powerStateObserver: NSObjectProtocol?
    var highPerformanceActive: Bool { highPerformanceEnabled && !systemLowPowerMode }
    private let modernAdapter: ModernLocationAdapter
    private let activitySession: RecordingLocationSession?
    private var modernStreamFailed = false
    private var altitudeSmoother = AltitudeSmoother(windowSize: 5)
    private var standardUpdatesActive = false
    private var appIsActive: Bool
    private var monitoringActive = false
    private var serviceDenied = false
    private var requestedAlwaysUpgrade = false
    private var backgroundAuthorizationRequestInProgress = false
    private var pendingAuthorizationCompletion: ((Bool) -> Void)?
    private var precisionBurstStopTask: Task<Void, Never>?
    private var recovery = LocationRecoveryPolicy()
    private var recoveryTask: Task<Void, Never>?
    private var recoveryGeneration = 0
    private var tailFlushTask: Task<Void, Never>?
    private var tailFlushGeneration = 0
    private var latestStandardSample: RawLocationSample?
    private var standardUpdatesStartedAt: TimeInterval?
    private var lastStandardReceiptAt: TimeInterval?
    private var lastStandardMeasurementAt: Date?
    private var currentLocationTimeoutTask: Task<Void, Never>?
    private let currentLocationTimeout: TimeInterval
    private let standardUptime: () -> TimeInterval
    private let continuity: LocationContinuityPolicy
    private var continuityTask: Task<Void, Never>?
    private var continuityDeadline: TimeInterval?
    private var continuityGeneration = 0
    private var lastContinuityAcquisitionAt: TimeInterval?
    private var continuityAcquisitionTask: Task<Void, Never>?
    private var continuityAcquisitionGeneration = 0
    private var continuityAcquisitionActive = false
    private var lastRuntimeDiagnosticUptime = -Double.infinity
    private var lastRuntimeDiagnosticFlags = ""
    private enum ContinuityRecoveryReason: Int { case foreground = 1, wakeup = 2, timer = 3, manual = 4 }
    private(set) var currentLocationRequestState: CurrentLocationRequestState = .idle

    var hasFreshCurrentLocation: Bool {
        guard let location else { return false }
        let age = Date().timeIntervalSince(location.timestamp)
        return age >= -configuration.futureTimestampTolerance && age <= 15
            && location.horizontalAccuracy <= configuration.displayMaxAccuracy
    }

    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
    private(set) var locationServicesAvailable = true
    private(set) var location: CLLocation?
    private(set) var mapCalibrationLocations: [MapLocationObservation] = []
    private(set) var smoothedAltitude: Double = 0
    private(set) var altitudeHistory: [Double] = []
    private(set) var trackingState: BackgroundTrackingState = .lowPower
    private(set) var backgroundEnabled: Bool
    private(set) var lastLocationCallbackAt: Date?
    private(set) var systemLocationPaused = false
    var nextLocationRetryUptime: TimeInterval? { recovery.nextRetryUptime }
    var pendingTrackPointCount: Int { recording == nil ? pipeline.pendingTrackPointCount : durablePendingCount }

    var isAuthorized: Bool {
        isBackgroundLocationEnabled
    }
    var hasFullAccuracy: Bool { accuracyAuthorization == .fullAccuracy }
    var isBackgroundLocationEnabled: Bool {
        authorization == .authorizedAlways && backgroundEnabled
            && locationServicesAvailable && !serviceDenied
    }
    var backgroundRuntimeState: BackgroundLocationRuntimeState {
        guard backgroundEnabled else { return .disabled }
        guard authorization == .authorizedAlways, locationServicesAvailable, !serviceDenied else {
            return .permissionRequired
        }
        if appIsActive { return .foreground }
        if sleepPolicy.isSleeping { return .backgroundLowPower }
        if systemLocationPaused || !standardUpdatesActive || nextLocationRetryUptime != nil {
            return .recovering
        }
        return .backgroundHighAccuracy
    }

    init(manager: LocationManaging = CLLocationManager(),
         wakeupManager: LocationManaging? = nil,
         defaults: UserDefaults = .standard,
         writer: TrackPointBatchWriter = .shared,
         appIsActive: Bool? = nil,
         recoveryConfiguration: LocationRecoveryPolicy.Configuration = .init(),
         configuration: LocationFilterConfiguration = .init(),
         recording: RecordingRecoveryCoordinator? = nil,
         modernAdapter: ModernLocationAdapter? = nil,
         currentLocationTimeout: TimeInterval = 20,
         standardUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         continuityConfiguration: LocationContinuityPolicy.Configuration = .init(),
         diagnostics: RecordingDiagnostics? = nil,
         activitySession: RecordingLocationSession? = nil,
         geofence: StopGeofenceMonitoring? = nil,
         motion: MotionActivityService? = nil,
         regionData: RegionDataService? = nil,
         sleepConfiguration: StationarySleepConfiguration = .init(),
         wallClock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.manager = manager
        self.wakeupManager = wakeupManager
        self.defaults = defaults
        self.writer = writer
        self.configuration = configuration
        self.recording = recording
        self.diagnostics = diagnostics
        self.executionMonitor = diagnostics.map { RecordingExecutionMonitor(diagnostics: $0) }
        self.currentLocationTimeout = currentLocationTimeout
        self.standardUptime = standardUptime
        self.continuity = LocationContinuityPolicy(configuration: continuityConfiguration)
        self.activitySession = activitySession
        self.modernAdapter = modernAdapter ?? (activitySession == nil
            ? ModernLocationAdapter() : ModernLocationAdapter(sessionFactory: { {} }))
        self.appIsActive = appIsActive ?? (UIApplication.shared.applicationState == .active)
        self.geofence = geofence
        self.motion = motion
        self.regionData = regionData
        self.sleepConfiguration = sleepConfiguration
        self.wallClock = wallClock
        backgroundEnabled = defaults.bool(forKey: "bgFootprints")
        highPerformanceEnabled = defaults.bool(forKey: Self.highPerformanceKey)
        recordingIntent = RecordingIntent(wanted: defaults.bool(forKey: "bgFootprints") || defaults.bool(forKey: Self.intentKey))
        if geofence != nil, let data = defaults.data(forKey: Self.sleepPolicyKey),
           var stored = try? JSONDecoder().decode(StationarySleepPolicy.self, from: data) {
            stored.configuration = sleepConfiguration
            sleepPolicy = stored
        } else {
            sleepPolicy = StationarySleepPolicy(configuration: sleepConfiguration)
        }
        recovery = LocationRecoveryPolicy(configuration: recoveryConfiguration)
        super.init()
        recording?.setProgressObserver { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, progress.revision > self.recordingProgressRevision else { return }
                self.recordingProgressRevision = progress.revision
                self.durablePendingCount = progress.pendingCount
                self.recordingStorageError = progress.error
                if progress.liveTrack != self.liveTrackSnapshot {
                    self.liveTrackSnapshot = progress.liveTrack
                }
                RecordingHealthStore.shared.apply(progress.health)
                if let motion = progress.motion, self.isBackgroundLocationEnabled {
                    let health = progress.health
                    let speed = health.latestAccuracy.map { $0 <= 35 } == true ? health.latestDerivedSpeed : nil
                    self.apply(self.backgroundPolicy.observe(source: .standard, motion: motion,
                        now: Date(), appIsActive: self.appIsActive, speed: speed))
                }
            }
        }
        manager.delegate = self
        wakeupManager?.delegate = self
        updateAuthorizationDiagnostics()
        if sleepPolicy.phase == .probing {
            sleepPolicy.resumeAwake(now: wallClock())
            persistSleepPolicy()
        }
        relaunchWakePending = sleepPolicy.isSleeping
        geofence?.onExit = { [weak self] in self?.wakeFromSleep(.geofenceExit) }
        geofence?.start()
        motion?.onChange = { [weak self] kind in self?.motionChanged(kind) }
        powerStateObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerStateChanged() }
        }
        manager.pausesLocationUpdatesAutomatically = !isBackgroundLocationEnabled
        manager.showsBackgroundLocationIndicator = isBackgroundLocationEnabled && showsIslandIndicator
        configureForegroundDisplay()
        for key in ["bgLastLat", "bgLastLon", "bgLastTime", "bgLastSpeed",
                    "bgLastAltitude", "bgLastAccuracy"] {
            defaults.removeObject(forKey: key)
        }
    }

    func start() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["FP_SKIP_LOCATION"] == "1" {
            appLog.info("[Loc] 自动化测试跳过定位权限请求")
            return
        }
        #endif
        updateAuthorizationDiagnostics()
        resumeIntentIfPossible()
        reconcileRuntime()
        appLog.info("[Loc] start：授权=\(self.authorization.rawValue)，精确定位=\(self.hasFullAccuracy)")
    }

    func restoreBackgroundMonitoring(appIsActive: Bool? = nil) {
        if let appIsActive { self.appIsActive = appIsActive }
        backgroundEnabled = defaults.bool(forKey: "bgFootprints")
        updateAuthorizationDiagnostics()
        resumeIntentIfPossible()
        performRelaunchWake()
        reconcileRuntime()
    }

    func setAppActive(_ active: Bool) {
        let changed = appIsActive != active
        appIsActive = active
        updateAuthorizationDiagnostics()
        if active {
            serviceDenied = false
            sleepGeneration += 1
            wakeFromSleep(.foreground)
            motion?.refresh()
            noteRegion(latitude: latestStandardSample?.latitude ?? location?.coordinate.latitude,
                       longitude: latestStandardSample?.longitude ?? location?.coordinate.longitude, force: true)
        }
        if changed { recording?.recordEvent(active ? .foreground : .background) }
        if !active, changed {
            cancelCurrentLocationRequest()
            flushCleanTrack(reason: "lifecycle", holdingBackgroundLease: true)
        }
        if active, changed {
            pipeline.resetDisplayState()
            if !hasFreshCurrentLocation { location = nil }
        }
        reconcileRuntime()
        if active { restoreStandardStreamIfSilent(reason: .foreground) }
        if active { publishRecentStandardSample() }
        evaluateSleep()
        if active, isBackgroundLocationEnabled,
           recovery.takeForegroundRetry(at: ProcessInfo.processInfo.systemUptime) {
            cancelRecoveryTask()
            restartStandardUpdates()
        }
    }

    private func reconcileRuntime() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["FP_SKIP_LOCATION"] != "1" else { return }
        #endif
        activitySession?.reconcile(recordingEnabled: backgroundEnabled,
            authorized: authorization == .authorizedAlways && locationServicesAvailable && !serviceDenied,
            appIsActive: appIsActive)
        motion?.reconcile(recordingEnabled: isBackgroundLocationEnabled, appIsActive: appIsActive)
        manager.showsBackgroundLocationIndicator = isBackgroundLocationEnabled && showsIslandIndicator
        defer {
            executionMonitor?.setEnabled(isBackgroundLocationEnabled)
            recordRuntimeDiagnostic("reconcile")
        }
        let foregroundAuthorized = appIsActive && locationServicesAvailable && !serviceDenied
            && (authorization == .authorizedAlways || authorization == .authorizedWhenInUse)
        guard isBackgroundLocationEnabled || foregroundAuthorized else {
            precisionBurstStopTask?.cancel()
            resetSleep()
            stopStandardUpdates()
            stopBackgroundMonitoring()
            cancelRecovery()
            return
        }
        if isBackgroundLocationEnabled { startBackgroundMonitoring() }
        else { stopBackgroundMonitoring(); cancelRecovery() }
        if appIsActive {
            configureForegroundDisplay()
            startStandardUpdates()
        } else {
            apply(BackgroundTrackingPolicy.directive(for: trackingState))
        }
    }

    private func configureForegroundDisplay() {
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = currentLocationRequestState == .waiting || continuityAcquisitionActive || isBackgroundLocationEnabled
            ? kCLDistanceFilterNone : 8
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = !isBackgroundLocationEnabled
        manager.allowsBackgroundLocationUpdates = isBackgroundLocationEnabled
        applyContinuityAcquisitionSampling()
    }

    func requestCurrentLocation() {
        updateAuthorizationDiagnostics()
        guard appIsActive else { return }
        currentLocationTimeoutTask?.cancel()
        currentLocationTimeoutTask = nil
        if authorization == .notDetermined {
            currentLocationRequestState = .waiting
            manager.requestWhenInUseAuthorization()
        } else if !locationServicesAvailable || serviceDenied
                    || (authorization != .authorizedAlways && authorization != .authorizedWhenInUse) {
            currentLocationRequestState = .permissionRequired
            return
        } else {
            currentLocationRequestState = .waiting
            pipeline.resetDisplayState()
            publishRecentStandardSample()
            if hasFreshCurrentLocation { finishCurrentLocationRequest(); return }
            let lastActivity = [lastStandardReceiptAt, standardUpdatesStartedAt].compactMap { $0 }.max()
            if standardUpdatesActive, let lastActivity, standardUptime() - lastActivity > 30 {
                if isBackgroundLocationEnabled {
                    restoreStandardStreamIfSilent(reason: .manual)
                } else {
                    restartStandardUpdates()
                }
            }
            reconcileRuntime()
        }
        currentLocationTimeoutTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: .seconds(self.currentLocationTimeout)) } catch { return }
            guard self.currentLocationRequestState == .waiting else { return }
            self.currentLocationRequestState = .unavailable
            self.reconcileRuntime()
        }
    }

    func cancelCurrentLocationRequest() {
        currentLocationTimeoutTask?.cancel()
        currentLocationTimeoutTask = nil
        currentLocationRequestState = .idle
        if appIsActive { configureForegroundDisplay() }
    }

    private func finishCurrentLocationRequest() {
        currentLocationTimeoutTask?.cancel()
        currentLocationTimeoutTask = nil
        currentLocationRequestState = .ready
        if appIsActive { configureForegroundDisplay() }
    }

    private func publishRecentStandardSample() {
        guard appIsActive, authorization == .authorizedAlways || authorization == .authorizedWhenInUse,
              locationServicesAvailable, !serviceDenied, let sample = latestStandardSample else { return }
        let output = pipeline.process(sample, wantsDisplay: true, wantsTrack: false,
                                      configuration: configuration)
        if let display = output.displayLocation { publishDisplay(display) }
    }

    func setBackgroundFootprints(_ enabled: Bool) {
        if enabled {
            requestBackgroundLocationAuthorization(completion: nil)
        } else {
            disableBackgroundLocation()
        }
    }

    func setHighPerformance(_ enabled: Bool) {
        guard enabled != highPerformanceEnabled else { return }
        highPerformanceEnabled = enabled
        defaults.set(enabled, forKey: Self.highPerformanceKey)
        diagnostics?.record("recordingMode", flags: ["highPerformance": enabled,
                                                     "systemLowPower": systemLowPowerMode])
        if highPerformanceActive { resetSleep() }
        reconcileRuntime()
        evaluateSleep()
    }

    private func powerStateChanged() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard lowPower != systemLowPowerMode else { return }
        systemLowPowerMode = lowPower
        guard highPerformanceEnabled else { return }
        diagnostics?.record("recordingMode", flags: ["highPerformance": true,
                                                     "systemLowPower": lowPower])
        reconcileRuntime()
        evaluateSleep()
    }

    func requestBackgroundLocationAuthorization(completion: ((Bool) -> Void)?) {
        updateAuthorizationDiagnostics()
        backgroundAuthorizationRequestInProgress = true
        pendingAuthorizationCompletion = completion
        switch authorization {
        case .authorizedAlways:
            enableBackgroundLocation()
            finishAuthorizationRequest(enabled: true)
        case .notDetermined:
            backgroundEnabled = false
            defaults.set(false, forKey: "bgFootprints")
            requestedAlwaysUpgrade = false
            rememberRecordingIntent(true)
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            backgroundEnabled = false
            defaults.set(false, forKey: "bgFootprints")
            requestedAlwaysUpgrade = false
            rememberRecordingIntent(true)
            requestAlwaysAuthorizationIfNeeded()
            finishAuthorizationRequest(enabled: false)
        case .denied, .restricted:
            disableBackgroundLocation()
            finishAuthorizationRequest(enabled: false)
        @unknown default:
            disableBackgroundLocation()
            finishAuthorizationRequest(enabled: false)
        }
    }

    func disableBackgroundLocation() {
        recording?.recordEvent(.recordingDisabled)
        backgroundEnabled = false
        rememberRecordingIntent(false)
        resetSleep()
        activitySession?.stop()
        manager.showsBackgroundLocationIndicator = false
        executionMonitor?.setEnabled(false)
        modernAdapter.stop()
        defaults.set(false, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        backgroundAuthorizationRequestInProgress = false
        cancelRecovery()
        precisionBurstStopTask?.cancel()
        stopBackgroundMonitoring()
        manager.allowsBackgroundLocationUpdates = false
        stopStandardUpdates()
        flushCleanTrack(reason: "tracking-disabled", resetTrackState: true)
        recordRuntimeDiagnostic("disabled", force: true)
        appLog.info("[Loc] 后台位置已关闭")
    }

    private func enableBackgroundLocation() {
        recording?.recordEvent(.recordingEnabled)
        backgroundEnabled = true
        rememberRecordingIntent(true)
        defaults.set(true, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        reconcileRuntime()
        appLog.info("[Loc] 后台位置已开启")
    }

    private func finishAuthorizationRequest(enabled: Bool) {
        backgroundAuthorizationRequestInProgress = false
        let completion = pendingAuthorizationCompletion
        pendingAuthorizationCompletion = nil
        completion?(enabled)
    }

    func prepareForLocalDataReset() async {
        activitySession?.stop()
        manager.showsBackgroundLocationIndicator = false
        modernAdapter.stop()
        backgroundEnabled = false
        rememberRecordingIntent(false)
        resetSleep()
        executionMonitor?.setEnabled(false)
        defaults.set(false, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        backgroundAuthorizationRequestInProgress = false
        pendingAuthorizationCompletion = nil
        precisionBurstStopTask?.cancel()
        cancelRecovery()
        cancelTailFlush()
        stopBackgroundMonitoring()
        manager.allowsBackgroundLocationUpdates = false
        stopStandardUpdates()
        await writer.discardPendingAndWait()
        pipeline.reset()
        liveTrackSnapshot = .empty
        recorder.reset()
        backgroundPolicy = .init()
        trackingState = .lowPower
        location = nil
        latestStandardSample = nil
        lastStandardMeasurementAt = nil
        lastStandardReceiptAt = nil
        cancelCurrentLocationRequest()
        altitudeHistory.removeAll()
    }

    private func startBackgroundMonitoring() {
        guard isBackgroundLocationEnabled, !monitoringActive else { return }
        let receiver = wakeupManager ?? manager
        receiver.startMonitoringVisits()
        if CLLocationManager.significantLocationChangeMonitoringAvailable() {
            receiver.startMonitoringSignificantLocationChanges()
        }
        monitoringActive = true
        appLog.info("[Loc] 后台低功耗唤醒已开启（visit + significant-change）")
    }

    private func stopBackgroundMonitoring() {
        guard monitoringActive else { return }
        let receiver = wakeupManager ?? manager
        receiver.stopMonitoringVisits()
        receiver.stopMonitoringSignificantLocationChanges()
        monitoringActive = false
    }

    private func requestAlwaysAuthorizationIfNeeded() {
        guard authorization == .authorizedWhenInUse,
              !requestedAlwaysUpgrade else { return }
        requestedAlwaysUpgrade = true
        manager.requestAlwaysAuthorization()
    }

    private func startStandardUpdates() {
        guard !standardUpdatesActive else { scheduleContinuityCheck(); return }
        if #available(iOS 18.0, *), defaults.bool(forKey: "recordingModernSessions"), !modernStreamFailed,
           isBackgroundLocationEnabled {
            manager.stopUpdatingLocation()
            modernAdapter.reconcile(enabled: true, authorized: true, onLocation: { [weak self] location in
                self?.handleLocations([location], source: .standard)
            }, onFailure: { [weak self] error in
                guard let self else { return }
                self.modernStreamFailed = true
                self.standardUpdatesActive = false
                self.recording?.recordEvent(.serviceFailure, detail: (error as NSError).code)
                if self.isBackgroundLocationEnabled { self.startStandardUpdates() }
            }, onDiagnostic: { [weak diagnostics] scope, flags in
                diagnostics?.record("sessionDiagnostic", flags: flags, labels: ["scope": scope])
            })
        } else { manager.startUpdatingLocation() }
        standardUpdatesActive = true
        standardUpdatesStartedAt = standardUptime()
        systemLocationPaused = false
        scheduleContinuityCheck()
    }

    private func stopStandardUpdates() {
        cancelContinuityCheck()
        cancelContinuityAcquisition()
        lastContinuityAcquisitionAt = nil
        modernAdapter.stop()
        guard standardUpdatesActive else { return }
        manager.stopUpdatingLocation()
        standardUpdatesActive = false
        standardUpdatesStartedAt = nil
        manager.allowsBackgroundLocationUpdates = false
    }

    private func apply(_ directive: BackgroundSamplingDirective) {
        guard isBackgroundLocationEnabled, !sleepPolicy.isSleeping else { return }
        defer { recordRuntimeDiagnostic("sampling") }
        let directive = BackgroundTrackingPolicy.adaptiveDirective(for: directive.state,
            speed: RecordingHealthStore.shared.snapshot.latestDerivedSpeed,
            travelMode: directive.travelMode)
        trackingState = directive.state
        observeSleep()
        defer { evaluateSleep() }
        if appIsActive {
            configureForegroundDisplay()
            startStandardUpdates()
            precisionBurstStopTask?.cancel()
            return
        }
        manager.desiredAccuracy = highPerformanceActive ? kCLLocationAccuracyBest
            : StationarySleepPolicy.movingAccuracy(directive.desiredAccuracy,
                                                   configuration: sleepConfiguration)
        manager.distanceFilter = kCLDistanceFilterNone
        switch directive.travelMode {
        case .automotive: manager.activityType = .otherNavigation
        case .pedestrian: manager.activityType = .fitness
        case .unknown: manager.activityType = directive.state == .moving ? .fitness : .other
        }
        let backgroundPrecision = !appIsActive && backgroundEnabled
            && authorization == .authorizedAlways && directive.wantsStandardUpdates
        manager.pausesLocationUpdatesAutomatically = !backgroundPrecision
        manager.allowsBackgroundLocationUpdates = backgroundPrecision
        applyContinuityAcquisitionSampling()
        if directive.wantsStandardUpdates { startStandardUpdates() }
        else if !appIsActive { stopStandardUpdates() }
        if highPerformanceActive {
            precisionBurstStopTask?.cancel()
        } else if directive.state == .confirmingMovement, !appIsActive {
            precisionBurstStopTask?.cancel()
            precisionBurstStopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled, let self,
                      !self.appIsActive, self.trackingState == .confirmingMovement else { return }
                self.apply(.init(state: .lowPower, wantsStandardUpdates: true,
                                 desiredAccuracy: kCLLocationAccuracyHundredMeters,
                                 distanceFilter: 100))
            }
        } else if directive.state != .confirmingMovement {
            precisionBurstStopTask?.cancel()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        updateAuthorizationDiagnostics()
        recording?.recordEvent(.authorization, detail: Int(authorization.rawValue))
        serviceDenied = false
        appLog.info("[Loc] 授权状态=\(self.authorization.rawValue)，精度授权=\(String(describing: self.accuracyAuthorization))")
        switch authorization {
        case .authorizedAlways:
            if pendingAuthorizationCompletion != nil || requestedAlwaysUpgrade {
                enableBackgroundLocation()
            }
            resumeIntentIfPossible()
            reconcileRuntime()
            if appIsActive { publishRecentStandardSample() }
            finishAuthorizationRequest(enabled: isBackgroundLocationEnabled)
        case .authorizedWhenInUse:
            suspendForPermissionLoss()
            reconcileRuntime()
            if backgroundAuthorizationRequestInProgress {
                requestAlwaysAuthorizationIfNeeded()
                finishAuthorizationRequest(enabled: false)
            }
        case .denied, .restricted:
            suspendForPermissionLoss()
            finishAuthorizationRequest(enabled: false)
        case .notDetermined:
            break
        @unknown default:
            suspendForPermissionLoss()
            finishAuthorizationRequest(enabled: false)
        }
    }

    private func suspendForPermissionLoss() {
        resetSleep()
        activitySession?.stop()
        manager.showsBackgroundLocationIndicator = false
        modernAdapter.stop()
        cancelRecovery()
        precisionBurstStopTask?.cancel()
        stopBackgroundMonitoring()
        stopStandardUpdates()
        flushCleanTrack(reason: "permission-lost", resetTrackState: true)
        if authorization == .denied || authorization == .restricted {
            location = nil
            latestStandardSample = nil
            currentLocationTimeoutTask?.cancel()
            currentLocationRequestState = .permissionRequired
        }
    }

    private func updateAuthorizationDiagnostics() {
        authorization = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
        locationServicesAvailable = manager.locationServicesAvailable
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let source: LocationSampleSource
        if let wakeupManager, manager === (wakeupManager as AnyObject) { source = .significantChange }
        else if wakeupManager != nil, manager !== (self.manager as AnyObject) { source = .unknownWakeup }
        else { source = .standard }
        handleLocations(locations, source: modernAdapter.active && source == .standard ? .unknownWakeup : source)
    }

    private func handleLocations(_ locations: [CLLocation], source: LocationSampleSource) {
        let receiptDate = Date()
        let receiptUptime = ProcessInfo.processInfo.systemUptime
        let diagnosticBatch = diagnostics?.beginBatch(source: source.rawValue, count: locations.count,
            newestMeasurement: locations.map(\.timestamp).max())
        if source != .standard, !locations.isEmpty {
            wakeFromSleep(.significantChange)
            restoreStandardStreamIfSilent(reason: .wakeup)
        }
        lastLocationCallbackAt = Date()
        if locations.contains(where: { $0.speed >= StopTolerancePolicy.fastSpeed && $0.horizontalAccuracy >= 0
            && $0.horizontalAccuracy <= 50 }) {
            lastFastSpeedAt = wallClock()
        }
        if let previous = lastStandardMeasurementAt,
           previous.timeIntervalSince(receiptDate) > configuration.futureTimestampTolerance {
            lastStandardMeasurementAt = nil
        }
        let advancingStandardFixes = source == .standard ? locations.filter { value in
            GeoMath.isValid(latitude: value.coordinate.latitude, longitude: value.coordinate.longitude)
                && value.horizontalAccuracy.isFinite && value.horizontalAccuracy >= 0
                && value.horizontalAccuracy <= configuration.displayMaxAccuracy
                && receiptDate.timeIntervalSince(value.timestamp) <= configuration.maximumDisplayAge
                && value.timestamp.timeIntervalSince(receiptDate) <= configuration.futureTimestampTolerance
                && value.timestamp > (lastStandardMeasurementAt ?? .distantPast)
        } : []
        if let newest = advancingStandardFixes.max(by: { $0.timestamp < $1.timestamp }) {
            systemLocationPaused = false
            lastStandardReceiptAt = standardUptime()
            lastStandardMeasurementAt = newest.timestamp
            if trackingState == .moving || trackingState == .confirmingMovement {
                updateSleepWakeDiagnostics { $0.noteMovingReceipt(at: standardUptime()) }
            } else {
                updateSleepWakeDiagnostics { $0.endMovingRun() }
            }
            recovery.succeeded(at: ProcessInfo.processInfo.systemUptime)
            cancelRecoveryTask()
            if continuityAcquisitionActive, receiptDate.timeIntervalSince(newest.timestamp) <= 15 {
                cancelContinuityAcquisition()
                reconcileRuntime()
            }
        }
        let samples = locations.sorted(by: { $0.timestamp < $1.timestamp })
            .map { RawLocationSample($0, source: source) }
        if source == .standard {
            let now = Date()
            if appIsActive {
                let recent = locations.filter {
                    $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 25
                        && $0.timestamp.timeIntervalSince(now) <= 1
                        && now.timeIntervalSince($0.timestamp) <= NativeMapCoordinateCalibration.maximumObservationAge
                        && GeoMath.isValid(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                }.sorted { $0.timestamp < $1.timestamp }.suffix(12)
                for value in recent where value.timestamp > (mapCalibrationLocations.last?.timestamp ?? .distantPast) {
                    mapCalibrationLocations.append(.init(latitude: value.coordinate.latitude,
                        longitude: value.coordinate.longitude, timestamp: value.timestamp,
                        horizontalAccuracy: value.horizontalAccuracy))
                }
                mapCalibrationLocations = Array(mapCalibrationLocations.filter {
                    now.timeIntervalSince($0.timestamp) <= NativeMapCoordinateCalibration.maximumObservationAge
                }.suffix(12))
            }
            for sample in samples where GeoMath.isValid(latitude: sample.latitude, longitude: sample.longitude)
                && sample.horizontalAccuracy.isFinite && sample.horizontalAccuracy >= 0
                && sample.horizontalAccuracy <= configuration.displayMaxAccuracy
                && now.timeIntervalSince(sample.timestamp) <= configuration.maximumDisplayAge
                && sample.timestamp.timeIntervalSince(now) <= configuration.futureTimestampTolerance {
                if sample.timestamp > (latestStandardSample?.timestamp ?? .distantPast) {
                    latestStandardSample = sample
                }
            }
        }
        if isBackgroundLocationEnabled {
            if let recording, !samples.isEmpty {
                recording.ingest(samples, receivedAt: receiptDate, receivedUptime: receiptUptime,
                    configuration: configuration,
                    lease: BackgroundExecutionLease.begin(name: "LocationJournalReceipt",
                        onExpiration: { [weak recording] in recording?.flush() }),
                    diagnosticBatch: diagnosticBatch)
            }
        }
        noteUndergroundMovementEvidence(in: samples)
        if source == .standard, isBackgroundLocationEnabled || appIsActive, let fix = advancingStandardFixes.last {
            noteRegion(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, force: false)
        }
        for sample in samples { process(sample, wantsDisplay: appIsActive && source == .standard) }
        scheduleContinuityCheck()
        recordRuntimeDiagnostic(source == .standard ? "standardReceipt" : "wakeupReceipt")
        if let diagnosticBatch {
            diagnostics?.record("callbackHandled", batchID: diagnosticBatch.id,
                values: ["callbackDurationSeconds": max(0, ProcessInfo.processInfo.systemUptime - receiptUptime)],
                flags: ["recordingEnabled": isBackgroundLocationEnabled, "appIsActive": appIsActive])
        }
    }

    private func noteUndergroundMovementEvidence(in samples: [RawLocationSample]) {
        var sawEvidence = false
        for sample in samples {
            guard sample.horizontalAccuracy.isFinite, sample.horizontalAccuracy >= 0 else { continue }
            if sample.horizontalAccuracy <= configuration.displayMaxAccuracy {
                if GeoMath.isValid(latitude: sample.latitude, longitude: sample.longitude) {
                    lastGoodFix = (sample.latitude, sample.longitude)
                }
            } else if UndergroundMovementEvidence.isMovement(
                latitude: sample.latitude, longitude: sample.longitude,
                accuracy: sample.horizontalAccuracy,
                goodAccuracyLimit: configuration.displayMaxAccuracy,
                lastGoodLatitude: lastGoodFix?.latitude, lastGoodLongitude: lastGoodFix?.longitude) {
                sawEvidence = true
            }
        }
        guard sawEvidence, isBackgroundLocationEnabled, geofence != nil else { return }
        sleepPolicy.noteMovementEvidence(now: wallClock())
        scheduleSleepCheck()
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard isBackgroundLocationEnabled else { return }
        if visit.departureDate != .distantFuture { wakeFromSleep(.visit) }
        restoreStandardStreamIfSilent(reason: .wakeup)
        lastLocationCallbackAt = Date()
        let timestamp: Date
        if visit.departureDate != .distantFuture { timestamp = visit.departureDate }
        else if visit.arrivalDate != .distantPast { timestamp = visit.arrivalDate }
        else { timestamp = Date() }
        let sample = RawLocationSample(
            latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude,
            timestamp: timestamp, horizontalAccuracy: visit.horizontalAccuracy, source: .visit)
        if let recording {
            recording.ingest([sample], configuration: configuration,
                             lease: BackgroundExecutionLease.begin(name: "LocationJournalReceipt",
                                onExpiration: { [weak recording] in recording?.flush() }),
                             eventKind: visit.departureDate != .distantFuture ? .visitDeparture : .visitArrival)
        }
        process(sample, wantsDisplay: false)
    }

    private func process(_ sample: RawLocationSample, wantsDisplay: Bool) {
        let output = pipeline.process(sample, wantsDisplay: wantsDisplay,
                                      wantsTrack: recording == nil && isBackgroundLocationEnabled,
                                      configuration: configuration)
        if let display = output.displayLocation {
            publishDisplay(display)
        }
        publishLocalLiveTrack()
        enqueueFinalized(output.finalizedTrackPoints)
        if recording == nil { scheduleTailFlush() }
        if let reason = output.segmentBreakReason {
            if reason == .sessionBoundary || reason == .locationRestart {
                writer.flush(reason: reason.rawValue)
            }
            recorder.beginNewSegment(reason)
        }
        if isBackgroundLocationEnabled, recording == nil || sample.source != .standard {
            let directive = backgroundPolicy.observe(
                source: sample.source, motion: output.motion?.state,
                now: Date(), appIsActive: appIsActive)
            apply(directive)
        }
        #if DEBUG
        appLog.debug("[Location.Raw] t=\(sample.timestamp.timeIntervalSince1970) lat=\(sample.latitude) lon=\(sample.longitude) acc=\(sample.horizontalAccuracy)m systemSpeed=\(sample.speed)m/s source=\(sample.source.rawValue)")
        if let reason = output.displayRejection {
            appLog.debug("[Loc.Display] reject=\(reason.rawValue)")
        } else if let decision = output.displayDecision {
            appLog.debug("[Loc.Display] decision=\(decision.rawValue)")
        }
        if let reason = output.trackQualityRejection {
            appLog.debug("[Loc.Track] qualityReject=\(reason.rawValue)")
        }
        if let decision = output.realtimeDecision {
            switch decision {
            case .reject(let reason):
                appLog.debug("[Loc.Realtime] reject=\(reason.rawValue) motion=\(output.motion?.state.rawValue ?? "none")")
            case .candidate(let point):
                appLog.debug("[Loc.Realtime] candidate=\(point.id) derivedSpeed=\(point.derivedSpeed)m/s acceleration=\(point.acceleration.map(String.init(describing:)) ?? "nil") motion=\(point.motionState.rawValue) confidence=\(point.realtimeConfidence)")
            case .newSegmentCandidate(let point, let reason):
                appLog.debug("[Loc.Realtime] newSegmentCandidate=\(reason.rawValue) id=\(point.id) derivedSpeed=\(point.derivedSpeed)m/s")
            }
        }
        if let correction = output.postFilterOutput {
            let removed = correction.removedCandidates
                .map { "\($0.candidateID):\($0.reason.rawValue)" }.joined(separator: ",")
            appLog.debug("[Loc.Post] finalized=\(correction.finalizedPoints.count) removed=[\(removed)]")
        }
        if !output.finalizedTrackPoints.isEmpty {
            appLog.debug("[Loc.Final] persistedCandidates=\(output.finalizedTrackPoints.map(\.candidateID))")
        }
        let metrics = pipeline.metrics
        if metrics.rawCount.isMultiple(of: 50) {
            appLog.info("[Loc.Metrics] raw=\(metrics.rawSampleCount) qualityReject=\(metrics.qualityRejectedCount) displayHeld=\(metrics.displayHeldCount) realtimeReject=\(metrics.realtimeRejectedCount) candidates=\(metrics.candidateCount) postTri=\(metrics.postTriSpikeRemovedCount) postQuad=\(metrics.postQuadSpikeRemovedCount) postIsolated=\(metrics.postIsolatedRemovedCount) postRedundant=\(metrics.postRedundantRemovedCount) finalized=\(metrics.finalizedCount) segments=\(metrics.newSegmentCount) stationaryTransitions=\(metrics.stationaryTransitionCount) movingTransitions=\(metrics.movingTransitionCount)")
        }
        #endif
    }

    private func publishLocalLiveTrack() {
        guard recording == nil else { return }
        let snapshot = pipeline.liveTrackSnapshot
        if snapshot.revision != liveTrackSnapshot.revision { liveTrackSnapshot = snapshot }
    }

    private func publishDisplay(_ display: DisplayLocation) {
        location = CLLocation(coordinate: .init(latitude: display.latitude, longitude: display.longitude),
            altitude: display.altitude, horizontalAccuracy: display.horizontalAccuracy,
            verticalAccuracy: -1, course: -1, speed: -1, timestamp: display.timestamp)
        smoothedAltitude = altitudeSmoother.push(display.altitude)
        altitudeHistory.append(display.altitude)
        if altitudeHistory.count > 200 { altitudeHistory.removeFirst(altitudeHistory.count - 200) }
        if currentLocationRequestState == .waiting, hasFreshCurrentLocation {
            finishCurrentLocationRequest()
        }
    }

    private func enqueueFinalized(_ points: [FinalizedTrackPoint]) {
        for point in points {
            let draft = recorder.draft(for: point)
            writer.append(draft)
            #if DEBUG
            appLog.debug("[Location.Segment] session=\(draft.sessionID ?? "nil") segment=\(draft.segmentID ?? "nil") candidate=\(point.candidateID)")
            #endif
        }
    }

    private func flushCleanTrack(reason: String, resetTrackState: Bool = false,
                                 holdingBackgroundLease: Bool = false) {
        cancelTailFlush()
        if let recording {
            recording.flush(reason: resetTrackState ? .locationRestart : nil,
                            lease: holdingBackgroundLease
                                ? BackgroundExecutionLease.begin(name: "LocationLifecycleFlush") : nil)
        } else {
            enqueueFinalized(pipeline.flushTrack())
            publishLocalLiveTrack()
            writer.flush(reason: reason)
        }
        if resetTrackState {
            pipeline.resetTrackState()
            recorder.reset()
            backgroundPolicy = .init()
            trackingState = .lowPower
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if isWakeupManager(manager), (error as? CLError)?.code != .denied {
            recordRuntimeDiagnostic("wakeupFailure:\((error as NSError).code)")
            appLog.warning("[Loc.Wakeup] 辅助监听失败，保留标准定位: \((error as NSError).code)")
            return
        }
        defer { recordRuntimeDiagnostic("failure:\((error as NSError).code)") }
        recording?.recordEvent(.serviceFailure, detail: (error as NSError).code)
        appLog.error("[Loc] 定位失败: \(error.localizedDescription)")
        if let locationError = error as? CLError, locationError.code == .denied {
            serviceDenied = true
            updateAuthorizationDiagnostics()
            suspendForPermissionLoss()
            return
        }
        guard isBackgroundLocationEnabled else { return }
        recovery.failed(at: ProcessInfo.processInfo.systemUptime)
        scheduleRecovery()
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        guard !isWakeupManager(manager) else {
            recordRuntimeDiagnostic("wakeupPaused")
            return
        }
        defer { recordRuntimeDiagnostic("paused", force: true) }
        recording?.recordEvent(.paused)
        systemLocationPaused = true
        appLog.warning("[Loc] 系统暂停定位，尝试恢复低功耗后台采样")
        guard isBackgroundLocationEnabled else { return }
        recovery.failed(at: ProcessInfo.processInfo.systemUptime)
        scheduleRecovery()
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        guard !isWakeupManager(manager) else {
            recordRuntimeDiagnostic("wakeupResumed")
            return
        }
        recording?.recordEvent(.resumed)
        systemLocationPaused = false
        recordRuntimeDiagnostic("resumed", force: true)
        appLog.info("[Loc] 系统已恢复定位")
    }

    private func cancelRecoveryTask() {
        recoveryGeneration += 1
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func cancelRecovery() {
        cancelRecoveryTask()
        recovery.cancel()
    }

    private func scheduleRecovery() {
        cancelRecoveryTask()
        guard let deadline = recovery.nextRetryUptime else { return }
        let generation = recoveryGeneration
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        appLog.info("[Loc.Recovery] attempt=\(self.recovery.failureCount) delay=\(delay)s")
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, generation == self.recoveryGeneration else { return }
            self.recoveryTask = nil
            self.updateAuthorizationDiagnostics()
            guard self.isBackgroundLocationEnabled else { self.cancelRecovery(); return }
            if self.recovery.takeRetryIfDue(at: ProcessInfo.processInfo.systemUptime) {
                self.restartStandardUpdates()
            } else if self.recovery.nextRetryUptime != nil {
                self.scheduleRecovery()
            }
        }
    }

    private func restartStandardUpdates() {
        cancelContinuityCheck()
        cancelContinuityAcquisition()
        lastContinuityAcquisitionAt = nil
        flushCleanTrack(reason: "location-restart", resetTrackState: true)
        recorder.markLocationRestart()
        modernAdapter.stop()
        manager.stopUpdatingLocation()
        standardUpdatesActive = false
        systemLocationPaused = false
        reconcileRuntime()
    }

    private func restoreStandardStreamIfSilent(reason: ContinuityRecoveryReason) {
        guard isBackgroundLocationEnabled, standardUpdatesActive, !sleepPolicy.isSleeping,
              !modernAdapter.active, !continuityAcquisitionActive,
              recovery.nextRetryUptime == nil,
              (reason == .manual || continuity.needsRecovery(now: standardUptime(), state: trackingState,
                  lastReceipt: lastStandardReceiptAt, startedAt: standardUpdatesStartedAt,
                  lastAcquisition: lastContinuityAcquisitionAt)) else { return }
        recording?.recordEvent(.continuityRecovery, detail: reason.rawValue)
        lastContinuityAcquisitionAt = standardUptime()
        continuityAcquisitionActive = true
        cancelContinuityCheck()
        applyContinuityAcquisitionSampling()
        manager.startUpdatingLocation()
        appLog.info("[Loc.Continuity] acquire reason=\(reason.rawValue) state=\(self.trackingState.rawValue)")
        recordRuntimeDiagnostic("continuityAcquisition:\(reason.rawValue)", force: true)
        let generation = continuityAcquisitionGeneration
        let duration = continuity.configuration.acquisitionDuration
        continuityAcquisitionTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            guard let self, generation == self.continuityAcquisitionGeneration else { return }
            self.cancelContinuityAcquisition()
            self.reconcileRuntime()
        }
        scheduleContinuityCheck()
    }

    private func isWakeupManager(_ receiver: CLLocationManager) -> Bool {
        guard let wakeupManager else { return false }
        return receiver === (wakeupManager as AnyObject)
    }

    private func applyContinuityAcquisitionSampling() {
        guard continuityAcquisitionActive, isBackgroundLocationEnabled else { return }
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
    }

    private func cancelContinuityAcquisition() {
        continuityAcquisitionGeneration += 1
        continuityAcquisitionTask?.cancel()
        continuityAcquisitionTask = nil
        continuityAcquisitionActive = false
    }

    private func cancelContinuityCheck() {
        continuityGeneration += 1
        continuityTask?.cancel()
        continuityTask = nil
        continuityDeadline = nil
    }

    private func scheduleContinuityCheck() {
        guard isBackgroundLocationEnabled, standardUpdatesActive, !modernAdapter.active,
              recovery.nextRetryUptime == nil,
              let deadline = continuity.deadline(state: trackingState,
                  lastReceipt: lastStandardReceiptAt, startedAt: standardUpdatesStartedAt,
                  lastAcquisition: lastContinuityAcquisitionAt) else {
            cancelContinuityCheck()
            return
        }
        if let scheduled = continuityDeadline, scheduled <= deadline { return }
        cancelContinuityCheck()
        continuityDeadline = deadline
        let generation = continuityGeneration
        let delay = max(0.01, deadline - standardUptime())
        continuityTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.continuityGeneration == generation else { return }
            self.continuityTask = nil
            self.continuityDeadline = nil
            self.updateAuthorizationDiagnostics()
            self.restoreStandardStreamIfSilent(reason: .timer)
            self.scheduleContinuityCheck()
        }
    }

    private func cancelTailFlush() {
        tailFlushGeneration += 1
        tailFlushTask?.cancel()
        tailFlushTask = nil
    }

    private func scheduleTailFlush() {
        cancelTailFlush()
        guard let deadline = pipeline.pendingTrackDeadline(configuration: configuration) else { return }
        let generation = tailFlushGeneration
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        tailFlushTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, generation == self.tailFlushGeneration else { return }
            self.tailFlushTask = nil
            let points = self.pipeline.expirePendingTrack(
                at: ProcessInfo.processInfo.systemUptime, configuration: self.configuration)
            self.enqueueFinalized(points)
            if !points.isEmpty { self.writer.flush(reason: "tail-deadline") }
            self.scheduleTailFlush()
        }
    }

    private func rememberRecordingIntent(_ wanted: Bool) {
        if wanted { recordingIntent.userEnabled() } else { recordingIntent.userDisabled() }
        defaults.set(recordingIntent.wanted, forKey: Self.intentKey)
    }

    private func resumeIntentIfPossible() {
        guard recordingIntent.shouldResume(
            alwaysAuthorized: authorization == .authorizedAlways && locationServicesAvailable && !serviceDenied,
            recordingActive: backgroundEnabled) else { return }
        appLog.info("[Loc] 始终位置权限已恢复，自动恢复后台记录")
        enableBackgroundLocation()
    }

    private func persistSleepPolicy() {
        guard let data = try? JSONEncoder().encode(sleepPolicy) else { return }
        defaults.set(data, forKey: Self.sleepPolicyKey)
    }

    private func updateSleepWakeDiagnostics(_ change: (inout SleepWakeDiagnostics) -> Void) {
        change(&sleepWakeDiagnostics)
        RecordingHealthStore.shared.applySleepWake(sleepWakeDiagnostics)
    }

    private func performRelaunchWake() {
        guard relaunchWakePending else { return }
        relaunchWakePending = false
        guard isBackgroundLocationEnabled else { return }
        wakeFromSleep(appIsActive ? .foreground : .relaunch)
    }

    private func observeSleep() {
        guard geofence != nil else { return }
        let before = sleepPolicy
        sleepPolicy.observe(stationary: trackingState == .stationary, moving: trackingState == .moving,
                            now: wallClock())
        if sleepPolicy != before { persistSleepPolicy() }
        if geofenceHeld, sleepPolicy.phase == .awake, trackingState == .moving, let geofence {
            geofenceHeld = false
            Task { await geofence.disarm() }
        }
    }

    private func wakeFromSleep(_ source: SleepWakeSource) {
        if sleepArming { sleepGeneration += 1 }
        guard geofence != nil, isBackgroundLocationEnabled, sleepPolicy.phase != .awake else { return }
        if sleepPolicy.phase == .probing, let last = sleepPolicy.lastWakeAt,
           abs(wallClock() - last) < 5 { return }
        let wasSleeping = sleepPolicy.isSleeping
        guard sleepPolicy.wake(source: source, now: wallClock()) else {
            if wasSleeping {
                updateSleepWakeDiagnostics { $0.recordIgnoredWake() }
                diagnostics?.record("sleepWake", labels: ["event": "wakeIgnored", "source": source.rawValue])
            }
            return
        }
        sleepGeneration += 1
        persistSleepPolicy()
        updateSleepWakeDiagnostics { $0.recordWake(source, at: Date()) }
        diagnostics?.record("sleepWake", labels: ["event": "wake", "source": source.rawValue])
        geofenceHeld = true
        if wasSleeping {
            motion?.refresh(from: Date(timeIntervalSince1970: lastSleepBeganAt ?? wallClock() - 12 * 3600))
            let origin: LocationSampleSource = source == .visit ? .visit : .significantChange
            apply(backgroundPolicy.observe(source: origin, motion: nil, now: Date(), appIsActive: appIsActive))
        }
        recordRuntimeDiagnostic("wake:\(source.rawValue)", force: true)
        scheduleSleepCheck()
    }

    private func evaluateSleep() {
        guard geofence != nil, isBackgroundLocationEnabled, !sleepArming else { return }
        refreshStopTolerance()
        guard !highPerformanceActive else {
            sleepTask?.cancel()
            sleepTask = nil
            if sleepPolicy.phase != .awake {
                resetSleep()
                reconcileRuntime()
            }
            return
        }
        let now = wallClock()
        if sleepPolicy.probeExpired(now: now, appIsActive: appIsActive) {
            beginSleep(backToSleep: true)
        } else if sleepPolicy.sleepDue(now: now, appIsActive: appIsActive) {
            beginSleep(backToSleep: false)
        } else {
            scheduleSleepCheck()
        }
    }

    private func scheduleSleepCheck() {
        sleepTask?.cancel()
        sleepTask = nil
        refreshStopTolerance()
        guard geofence != nil, let deadline = sleepPolicy.nextDeadline(appIsActive: appIsActive) else { return }
        let delay = max(0.01, deadline - wallClock())
        sleepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.sleepTask = nil
            self.evaluateSleep()
        }
    }

    private func beginSleep(backToSleep: Bool) {
        guard let geofence, !highPerformanceActive else { return }
        guard let sample = latestStandardSample,
              Date().timeIntervalSince(sample.timestamp) <= 120 else {
            sleepPolicy.resumeAwake(now: wallClock())
            persistSleepPolicy()
            scheduleSleepCheck()
            return
        }
        let radius = StationarySleepPolicy.radius(forAccuracy: sample.horizontalAccuracy,
                                                  configuration: sleepConfiguration)
        sleepTask?.cancel()
        sleepTask = nil
        flushCleanTrack(reason: "stationary-sleep")
        sleepArming = true
        sleepGeneration += 1
        let generation = sleepGeneration
        Task { [weak self] in
            let armed = await geofence.arm(latitude: sample.latitude, longitude: sample.longitude, radius: radius)
            guard let self else { return }
            self.sleepArming = false
            guard armed, generation == self.sleepGeneration, self.isBackgroundLocationEnabled,
                  !self.appIsActive else {
                await geofence.disarm()
                if generation == self.sleepGeneration {
                    self.sleepPolicy.resumeAwake(now: self.wallClock())
                    self.persistSleepPolicy()
                }
                self.scheduleSleepCheck()
                return
            }
            self.sleepPolicy.sleep()
            self.lastSleepBeganAt = self.wallClock()
            self.geofenceHeld = true
            self.persistSleepPolicy()
            let now = Date()
            self.updateSleepWakeDiagnostics {
                if backToSleep { $0.recordBackToSleep(radius: radius, at: now) }
                else { $0.recordSleep(radius: radius, at: now) }
            }
            self.diagnostics?.record("sleepWake", values: ["radiusMeters": radius],
                labels: ["event": backToSleep ? "backToSleep" : "sleep"])
            self.precisionBurstStopTask?.cancel()
            self.stopStandardUpdates()
            self.trackingState = .stationary
            self.recordRuntimeDiagnostic("sleep", force: true)
        }
    }

    private func noteRegion(latitude: Double?, longitude: Double?, force: Bool) {
        guard let regionData, let latitude, let longitude else { return }
        regionData.noteLocation(latitude: latitude, longitude: longitude, force: force)
    }

    private func motionChanged(_ kind: MotionActivityKind) {
        backgroundPolicy.noteActivity(kind)
        guard geofence != nil, isBackgroundLocationEnabled, sleepPolicy.phase == .awake else { return }
        scheduleSleepCheck()
    }

    private func refreshStopTolerance() {
        guard sleepPolicy.phase == .awake else { return }
        let now = wallClock()
        let sample = latestStandardSample
        let distance = sample.flatMap {
            RegionAssets.shared.signals.value(latitude: $0.latitude, longitude: $0.longitude, waitForRegion: false)?
                .nearestDistance(lat: $0.latitude, lon: $0.longitude)
        }
        let decision = StopTolerancePolicy.decide(
            StopToleranceInput(now: now, intervals: motion?.intervals(now: now) ?? [],
                               lastFastSpeedAt: lastFastSpeedAt, accuracy: sample?.horizontalAccuracy ?? 0,
                               signalDistance: distance),
            normal: sleepConfiguration.stationaryDwell)
        sleepPolicy.dwellOverride = StopTolerancePolicy.sleepDwell(
            decision, stationarySince: sleepPolicy.stationarySince, normal: sleepConfiguration.stationaryDwell)
        let key = "\(decision.dwell)|\(decision.mode.rawValue)|\(decision.reason)"
        guard key != lastStopToleranceKey else { return }
        let quiet = decision.mode == .none && lastStopToleranceKey.isEmpty
        lastStopToleranceKey = key
        guard !quiet else { return }
        var values = ["dwellSeconds": decision.dwell]
        if let distance { values["signalDistanceMeters"] = distance }
        if let accuracy = sample?.horizontalAccuracy, accuracy >= 0 { values["accuracyMeters"] = accuracy }
        diagnostics?.record("stopTolerance", values: values,
            labels: ["mode": decision.mode.rawValue, "reason": decision.reason,
                     "motion": motion?.currentKind.rawValue ?? "none"])
    }

    private func resetSleep() {
        sleepGeneration += 1
        sleepTask?.cancel()
        sleepTask = nil
        let wasAwake = sleepPolicy.phase == .awake
        sleepPolicy.reset()
        guard !wasAwake else { return }
        persistSleepPolicy()
        if let geofence { Task { await geofence.disarm() } }
    }

    private func recordRuntimeDiagnostic(_ reason: String, force: Bool = false) {
        let uptime = standardUptime()
        let flags = [String(authorization.rawValue), String(accuracyAuthorization.rawValue),
                     String(appIsActive), String(backgroundEnabled), String(locationServicesAvailable),
                     String(standardUpdatesActive), String(manager.allowsBackgroundLocationUpdates),
                     String(manager.pausesLocationUpdatesAutomatically), String(modernAdapter.active),
                     String(monitoringActive), String(systemLocationPaused),
                     String(recovery.nextRetryUptime != nil), String(continuityAcquisitionActive),
                     String(activitySession?.active ?? false),
                     String(manager.showsBackgroundLocationIndicator),
                     String(manager.desiredAccuracy), String(manager.distanceFilter),
                     sleepPolicy.phase.rawValue].joined(separator: "|")
        guard force || flags != lastRuntimeDiagnosticFlags
                || uptime - lastRuntimeDiagnosticUptime >= 30 else { return }
        lastRuntimeDiagnosticFlags = flags
        lastRuntimeDiagnosticUptime = uptime
        var snapshot: [String: Any] = ["at": Date().timeIntervalSince1970, "reason": reason,
            "processID": ProcessInfo.processInfo.processIdentifier,
            "buildNumber": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "appIsActive": appIsActive, "applicationState": UIApplication.shared.applicationState.rawValue,
            "authorization": Int(authorization.rawValue), "accuracyAuthorization": accuracyAuthorization.rawValue,
            "locationServicesAvailable": locationServicesAvailable, "recordingEnabled": backgroundEnabled,
            "standardActive": standardUpdatesActive, "wakeupActive": monitoringActive,
            "modernActive": modernAdapter.active, "systemPaused": systemLocationPaused,
            "activitySessionActive": false,
            "authorizationSessionActive": activitySession?.authorizationSessionActive ?? false,
            "sessionAwaitingForeground": activitySession?.awaitingForeground ?? false,
            "backgroundIndicatorEnabled": manager.showsBackgroundLocationIndicator,
            "continuityAcquisitionActive": continuityAcquisitionActive,
            "allowsBackgroundUpdates": manager.allowsBackgroundLocationUpdates,
            "pausesAutomatically": manager.pausesLocationUpdatesAutomatically,
            "desiredAccuracyMeters": manager.desiredAccuracy, "distanceFilterMeters": manager.distanceFilter,
            "activityType": manager.activityType.rawValue, "motion": trackingState.rawValue,
            "sleepPhase": sleepPolicy.phase.rawValue]
        if let receipt = lastStandardReceiptAt { snapshot["standardReceiptAgeSeconds"] = max(0, uptime - receipt) }
        if let retry = recovery.nextRetryUptime { snapshot["retryInSeconds"] = max(0, retry - uptime) }
        let key = "recordingRuntimeDiagnosticsV1"
        var history = Array(((defaults.array(forKey: key) as? [[String: Any]]) ?? []).suffix(95))
        history.append(snapshot)
        defaults.set(history, forKey: key)
        diagnostics?.record("runtime", values: [
            "authorization": Double(authorization.rawValue),
            "accuracyAuthorization": Double(accuracyAuthorization.rawValue),
            "desiredAccuracyMeters": manager.desiredAccuracy,
            "distanceFilterMeters": manager.distanceFilter,
            "droppedDiagnosticEvents": Double(diagnostics?.droppedEventCount ?? 0),
            "standardReceiptAgeSeconds": lastStandardReceiptAt.map { max(0, uptime - $0) } ?? -1
        ], flags: ["appIsActive": appIsActive, "recordingEnabled": backgroundEnabled,
            "standardActive": standardUpdatesActive, "modernActive": modernAdapter.active,
            "activitySessionActive": false,
            "authorizationSessionActive": activitySession?.authorizationSessionActive ?? false,
            "sessionAwaitingForeground": activitySession?.awaitingForeground ?? false,
            "backgroundIndicatorEnabled": manager.showsBackgroundLocationIndicator,
            "wakeupActive": monitoringActive, "systemPaused": systemLocationPaused,
            "allowsBackgroundUpdates": manager.allowsBackgroundLocationUpdates,
            "pausesAutomatically": manager.pausesLocationUpdatesAutomatically,
            "continuityAcquisitionActive": continuityAcquisitionActive,
            "highPerformance": highPerformanceActive],
            labels: ["reason": reason, "motion": trackingState.rawValue,
                     "sleepPhase": sleepPolicy.phase.rawValue,
                     "samplingPolicy": "continuous-no-system-distance-v1"])
    }
}
