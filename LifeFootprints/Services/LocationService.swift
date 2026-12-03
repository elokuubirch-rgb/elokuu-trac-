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

@Observable
@MainActor
final class LocationService: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = LocationService()

    private let manager: CLLocationManager
    private let wakeManager: CLLocationManager
    private let defaults: UserDefaults
    private let trackWriter: TrackPointBatchWriter
    private let evidenceStore: ObservationEvidenceStore?
    private var lastStandardReceivedAt: Date?
    private let configuration = LocationFilterConfiguration()
    private var pipeline = CoreLocationPipeline()
    private var recorder = AutomaticTrajectoryRecorder()
    private var backgroundPolicy = BackgroundTrackingPolicy()
    private var altitudeSmoother = AltitudeSmoother(windowSize: 5)
    private var standardUpdatesActive = false
    private var appIsActive: Bool
    private var requestedAlwaysUpgrade = false
    private var backgroundAuthorizationRequestInProgress = false
    private var pendingAuthorizationCompletion: ((Bool) -> Void)?
    private var precisionBurstStopTask: Task<Void, Never>?
    private var idleDrainTask: Task<Void, Never>?
    private static let idleDrainDelay: Duration = .seconds(150)

    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
    private(set) var location: CLLocation?
    private(set) var liveTrackSnapshot = LiveTrackSnapshot.empty
    private(set) var smoothedAltitude: Double = 0
    private(set) var altitudeHistory: [Double] = []
    private(set) var trackingState: BackgroundTrackingState = .lowPower
    private(set) var backgroundEnabled: Bool
    private(set) var lastLocationCallbackAt: Date?
    private(set) var systemLocationPaused = false

    var isAuthorized: Bool {
        authorization == .authorizedAlways && backgroundEnabled
    }
    var hasFullAccuracy: Bool { accuracyAuthorization == .fullAccuracy }
    var isBackgroundLocationEnabled: Bool {
        authorization == .authorizedAlways && backgroundEnabled
    }
    var backgroundRuntimeState: BackgroundLocationRuntimeState {
        guard backgroundEnabled else { return .disabled }
        guard authorization == .authorizedAlways else { return .permissionRequired }
        if appIsActive { return .foreground }
        if systemLocationPaused || !standardUpdatesActive { return .recovering }
        switch trackingState {
        case .moving, .confirmingMovement: return .backgroundHighAccuracy
        case .stationary, .lowPower: return .backgroundLowPower
        }
    }

    private override convenience init() {
        self.init(manager: CLLocationManager(), wakeManager: CLLocationManager(),
                  defaults: .standard,
                  initialAppIsActive: UIApplication.shared.applicationState == .active,
                  evidenceStore: .shared)
    }

    init(manager: CLLocationManager, wakeManager: CLLocationManager,
         defaults: UserDefaults, initialAppIsActive: Bool = true,
         trackWriter: TrackPointBatchWriter = .shared,
         evidenceStore: ObservationEvidenceStore?) {
        self.manager = manager
        self.wakeManager = wakeManager
        self.defaults = defaults
        self.trackWriter = trackWriter
        self.evidenceStore = evidenceStore
        appIsActive = initialAppIsActive
        backgroundEnabled = defaults.bool(forKey: "bgFootprints")
        super.init()
        manager.delegate = self
        wakeManager.delegate = self
        manager.showsBackgroundLocationIndicator = false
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
        if isBackgroundLocationEnabled {
            apply(backgroundPolicy.resume(now: Date(), appIsActive: appIsActive))
        } else {
            stopStandardUpdates()
        }
        if isBackgroundLocationEnabled { startBackgroundMonitoring() }
        appLog.info("[Loc] start：授权=\(self.authorization.rawValue)，精确定位=\(self.hasFullAccuracy)")
    }

    func restoreBackgroundMonitoring() {
        backgroundEnabled = defaults.bool(forKey: "bgFootprints")
        updateAuthorizationDiagnostics()
        guard isBackgroundLocationEnabled else {
            if backgroundEnabled {
                backgroundEnabled = false
                defaults.set(false, forKey: "bgFootprints")
            }
            return
        }
        startBackgroundMonitoring()
        apply(backgroundPolicy.resume(now: Date(), appIsActive: appIsActive))
        persistDiagnostics()
    }

    func setAppActive(_ active: Bool) {
        appIsActive = active
        if active {
            configureForegroundDisplay()
            if isBackgroundLocationEnabled { startStandardUpdates() }
            else { stopStandardUpdates() }
        } else {
            flushCleanTrackInBackgroundTask(reason: "lifecycle")
            if !backgroundEnabled { stopStandardUpdates() }
            else {
                apply(backgroundPolicy.resume(now: Date(), appIsActive: false))
            }
        }
        if isBackgroundLocationEnabled { startBackgroundMonitoring() }
        persistDiagnostics()
    }

    private func configureForegroundDisplay() {
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 3
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = !isBackgroundLocationEnabled
        manager.allowsBackgroundLocationUpdates = isBackgroundLocationEnabled
    }

    func setBackgroundFootprints(_ enabled: Bool) {
        if enabled {
            requestBackgroundLocationAuthorization(completion: nil)
        } else {
            disableBackgroundLocation()
        }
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
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            backgroundEnabled = false
            defaults.set(false, forKey: "bgFootprints")
            requestedAlwaysUpgrade = false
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
        backgroundEnabled = false
        defaults.set(false, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        backgroundAuthorizationRequestInProgress = false
        wakeManager.stopMonitoringVisits()
        wakeManager.stopMonitoringSignificantLocationChanges()
        manager.allowsBackgroundLocationUpdates = false
        stopStandardUpdates()
        flushCleanTrack(reason: "tracking-disabled", resetTrackState: true)
        appLog.info("[Loc] 后台位置已关闭")
    }

    private func enableBackgroundLocation() {
        backgroundEnabled = true
        defaults.set(true, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        if appIsActive {
            configureForegroundDisplay()
            startStandardUpdates()
        } else {
            apply(backgroundPolicy.resume(now: Date(), appIsActive: false))
        }
        startBackgroundMonitoring()
        appLog.info("[Loc] 后台位置已开启")
    }

    private func finishAuthorizationRequest(enabled: Bool) {
        backgroundAuthorizationRequestInProgress = false
        let completion = pendingAuthorizationCompletion
        pendingAuthorizationCompletion = nil
        completion?(enabled)
    }

    func prepareForLocalDataReset() async throws {
        backgroundEnabled = false
        defaults.set(false, forKey: "bgFootprints")
        requestedAlwaysUpgrade = false
        backgroundAuthorizationRequestInProgress = false
        pendingAuthorizationCompletion = nil
        precisionBurstStopTask?.cancel()
        wakeManager.stopMonitoringVisits()
        wakeManager.stopMonitoringSignificantLocationChanges()
        manager.allowsBackgroundLocationUpdates = false
        if !appIsActive { stopStandardUpdates() }
        guard await trackWriter.discardPendingAndWait() else {
            throw CocoaError(.fileWriteUnknown)
        }
        pipeline.reset()
        publishLiveTrack()
        recorder.reset()
        lastStandardReceivedAt = nil
        location = nil
        altitudeHistory.removeAll()
    }

    private func startBackgroundMonitoring() {
        guard authorization == .authorizedAlways else { return }
        wakeManager.startMonitoringVisits()
        if CLLocationManager.significantLocationChangeMonitoringAvailable() {
            wakeManager.startMonitoringSignificantLocationChanges()
        }
        appLog.info("[Loc] 后台低功耗唤醒已开启（visit + significant-change）")
    }

    private func requestAlwaysAuthorizationIfNeeded() {
        guard authorization == .authorizedWhenInUse,
              !requestedAlwaysUpgrade else { return }
        requestedAlwaysUpgrade = true
        manager.requestAlwaysAuthorization()
    }

    private func startStandardUpdates() {
        guard !standardUpdatesActive else { return }
        manager.startUpdatingLocation()
        standardUpdatesActive = true
        persistDiagnostics()
    }

    private func stopStandardUpdates() {
        guard standardUpdatesActive else { return }
        manager.stopUpdatingLocation()
        standardUpdatesActive = false
        manager.allowsBackgroundLocationUpdates = false
        persistDiagnostics()
    }

    private func apply(_ directive: BackgroundSamplingDirective) {
        trackingState = directive.state
        manager.desiredAccuracy = directive.desiredAccuracy
        manager.distanceFilter = directive.distanceFilter
        switch directive.travelMode {
        case .automotive: manager.activityType = .automotiveNavigation
        case .pedestrian: manager.activityType = .fitness
        case .unknown: manager.activityType = directive.state == .moving ? .fitness : .other
        }
        let continuousRecording = isBackgroundLocationEnabled && directive.wantsStandardUpdates
        manager.pausesLocationUpdatesAutomatically = !continuousRecording
        manager.allowsBackgroundLocationUpdates = continuousRecording
        if appIsActive { configureForegroundDisplay() }
        if directive.wantsStandardUpdates { startStandardUpdates() }
        else if !appIsActive { stopStandardUpdates() }
        if directive.state == .confirmingMovement, !appIsActive {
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
        appLog.info("[Loc] 授权状态=\(self.authorization.rawValue)，精度授权=\(String(describing: self.accuracyAuthorization))")
        switch authorization {
        case .authorizedAlways:
            if pendingAuthorizationCompletion != nil || requestedAlwaysUpgrade {
                enableBackgroundLocation()
            } else if backgroundEnabled {
                startBackgroundMonitoring()
                apply(backgroundPolicy.resume(now: Date(), appIsActive: appIsActive))
            }
            finishAuthorizationRequest(enabled: isBackgroundLocationEnabled)
        case .authorizedWhenInUse:
            backgroundEnabled = false
            defaults.set(false, forKey: "bgFootprints")
            stopStandardUpdates()
            if backgroundAuthorizationRequestInProgress {
                requestAlwaysAuthorizationIfNeeded()
                finishAuthorizationRequest(enabled: false)
            }
        case .denied, .restricted:
            disableBackgroundLocation()
            finishAuthorizationRequest(enabled: false)
        case .notDetermined:
            break
        @unknown default:
            disableBackgroundLocation()
            finishAuthorizationRequest(enabled: false)
        }
    }

    private func updateAuthorizationDiagnostics() {
        authorization = manager.authorizationStatus
        accuracyAuthorization = manager.accuracyAuthorization
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        lastLocationCallbackAt = Date()
        let source: LocationSampleSource = manager === self.manager ? .standard : .significantChange
        if source == .standard {
            systemLocationPaused = false
            lastStandardReceivedAt = lastLocationCallbackAt
        }
        for coreLocation in locations.sorted(by: { $0.timestamp < $1.timestamp }) {
            process(RawLocationSample(coreLocation, source: source),
                    wantsDisplay: appIsActive)
        }
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard backgroundEnabled else { return }
        lastLocationCallbackAt = Date()
        let timestamp: Date
        if visit.departureDate != .distantFuture { timestamp = visit.departureDate }
        else if visit.arrivalDate != .distantPast { timestamp = visit.arrivalDate }
        else { timestamp = Date() }
        let sample = RawLocationSample(
            latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude,
            timestamp: timestamp, horizontalAccuracy: visit.horizontalAccuracy,
            source: .visit, receivedAt: lastLocationCallbackAt)
        process(sample, wantsDisplay: false)
    }

    private func process(_ sample: RawLocationSample, wantsDisplay: Bool) {
        if backgroundEnabled {
            evidenceStore?.capture(sample, configuration: configuration)
        }
        let routesTrack = LocationCaptureRoutingPolicy.shouldProcessTrack(
            source: sample.source, lastStandardReceivedAt: lastStandardReceivedAt,
            now: sample.receivedAt ?? Date())
        let stationaryTransitions = pipeline.metrics.stationaryTransitionCount
        let output = pipeline.process(sample, wantsDisplay: wantsDisplay,
                                      wantsTrack: backgroundEnabled && routesTrack,
                                      configuration: configuration)
        publishLiveTrack()
        if routesTrack { evidenceStore?.record(output, for: sample) }
        else { evidenceStore?.recordSkipped(sample, reason: "auxiliaryWakeOnly") }
        if let display = output.displayLocation {
            let isFirst = location == nil
            location = CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: display.latitude,
                                                    longitude: display.longitude),
                altitude: display.altitude, horizontalAccuracy: display.horizontalAccuracy,
                verticalAccuracy: -1, course: -1, speed: -1,
                timestamp: display.timestamp)
            smoothedAltitude = altitudeSmoother.push(display.altitude)
            altitudeHistory.append(display.altitude)
            if altitudeHistory.count > 200 {
                altitudeHistory.removeFirst(altitudeHistory.count - 200)
            }
            appLog.info("[Loc.Display] ±\(Int(display.horizontalAccuracy))m\(isFirst ? " [首个]" : "")")
        }
        enqueueFinalized(output.finalizedTrackPoints)
        if let reason = output.segmentBreakReason {
            if reason == .sessionBoundary || reason == .locationRestart {
                trackWriter.submitFlush(reason: reason.rawValue)
            }
            recorder.beginNewSegment(reason)
        }
        if backgroundEnabled, routesTrack {
            if pipeline.metrics.stationaryTransitionCount != stationaryTransitions {
                flushCleanTrack(reason: "stationary")
            }
            scheduleIdleDrain()
        }
        if backgroundEnabled {
            let observedSpeed: Double? = switch output.realtimeDecision {
            case .candidate(let point), .newSegmentCandidate(let point, _):
                point.horizontalAccuracy <= 35
                    ? (point.systemSpeed >= 0 ? point.systemSpeed : point.derivedSpeed) : nil
            case .reject, nil:
                output.trackQualityRejection == nil && sample.horizontalAccuracy <= 35
                    && sample.speed.isFinite && sample.speed >= 0 ? sample.speed : nil
            }
            let directive = backgroundPolicy.observe(
                source: sample.source, motion: output.motion?.state,
                now: sample.timestamp, appIsActive: appIsActive,
                speed: observedSpeed)
            apply(directive)
        }
        if pipeline.metrics.rawSampleCount.isMultiple(of: 25) {
            persistDiagnostics()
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

    private func enqueueFinalized(_ points: [FinalizedTrackPoint]) {
        for point in points {
            let draft = recorder.draft(for: point)
            trackWriter.submit(draft)
            #if DEBUG
            appLog.debug("[Location.Segment] session=\(draft.sessionID ?? "nil") segment=\(draft.segmentID ?? "nil") candidate=\(point.candidateID)")
            #endif
        }
    }

    private func flushCleanTrack(reason: String, resetTrackState: Bool = false) {
        let points = pipeline.flushTrack()
        publishLiveTrack()
        evidenceStore?.recordFinalized(points)
        enqueueFinalized(points)
        trackWriter.submitFlush(reason: reason)
        persistDiagnostics()
        if resetTrackState {
            pipeline.resetTrackState()
            recorder.reset()
        }
    }

    private final class BackgroundTaskBox: @unchecked Sendable {
        var identifier = UIBackgroundTaskIdentifier.invalid
        @MainActor func end() {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }

    private func flushCleanTrackInBackgroundTask(reason: String) {
        let box = BackgroundTaskBox()
        box.identifier = UIApplication.shared.beginBackgroundTask(withName: "track-flush") {
            Task { @MainActor in box.end() }
        }
        flushCleanTrack(reason: reason)
        let writer = trackWriter
        Task { @MainActor in
            await writer.waitUntilDrained()
            box.end()
        }
    }

    private func scheduleIdleDrain() {
        idleDrainTask?.cancel()
        idleDrainTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleDrainDelay)
            guard !Task.isCancelled, let self, self.backgroundEnabled else { return }
            self.flushCleanTrack(reason: "idle-drain")
        }
    }

    private func publishLiveTrack() {
        let snapshot = pipeline.liveTrackSnapshot
        if snapshot.revision != liveTrackSnapshot.revision {
            liveTrackSnapshot = snapshot
        }
    }

    private func persistDiagnostics() {
        LocationDiagnosticsStore.shared.save(.init(
            schemaVersion: 1, updatedAt: Date(), lastCallbackAt: lastLocationCallbackAt,
            backgroundEnabled: backgroundEnabled,
            standardUpdatesActive: standardUpdatesActive,
            systemLocationPaused: systemLocationPaused,
            trackingState: trackingState.rawValue, metrics: pipeline.metrics,
            authorizationRaw: Int(authorization.rawValue), appIsActive: appIsActive,
            allowsBackgroundLocationUpdates: manager.allowsBackgroundLocationUpdates,
            pausesLocationUpdatesAutomatically: manager.pausesLocationUpdatesAutomatically))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager else {
            appLog.warning("[Loc] 辅助唤醒定位失败；标准记录链路不被重置")
            return
        }
        if let transient = error as? CLError, transient.code == .locationUnknown || transient.code == .network {
            appLog.warning("[Loc] 暂时无法定位，等待系统继续: \(error.localizedDescription)")
            return
        }
        flushCleanTrack(reason: "location-restart")
        pipeline.resetTrackState()
        recorder.markLocationRestart()
        appLog.error("[Loc] 定位失败: \(error.localizedDescription)")
        if let locationError = error as? CLError, locationError.code == .denied { return }
        guard isBackgroundLocationEnabled else { return }
        stopStandardUpdates()
        apply(.init(state: .lowPower, wantsStandardUpdates: true,
                    desiredAccuracy: kCLLocationAccuracyHundredMeters,
                    distanceFilter: 100))
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        systemLocationPaused = true
        appLog.warning("[Loc] 系统暂停定位，尝试恢复低功耗后台采样")
        guard isBackgroundLocationEnabled else { return }
        stopStandardUpdates()
        apply(.init(state: .lowPower, wantsStandardUpdates: true,
                    desiredAccuracy: kCLLocationAccuracyHundredMeters,
                    distanceFilter: 100))
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        systemLocationPaused = false
        persistDiagnostics()
        appLog.info("[Loc] 系统已恢复定位")
    }
}
