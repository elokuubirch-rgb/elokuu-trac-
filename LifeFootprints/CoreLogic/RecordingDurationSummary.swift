import Foundation

/// Coverage of closed observation intervals, not a claim about unobserved time
/// before the first fix or after the last fix. Independent of route thinning.
public struct RecordingDurationSummary: Codable, Equatable, Sendable {
    public fileprivate(set) var movingDuration: TimeInterval = 0
    public fileprivate(set) var stationaryDuration: TimeInterval = 0
    public fileprivate(set) var unclassifiedDuration: TimeInterval = 0
    public fileprivate(set) var gapDuration: TimeInterval = 0
    public fileprivate(set) var firstObservationAt: Date?
    public fileprivate(set) var lastObservationAt: Date?

    public init() {}
    public var coveredDuration: TimeInterval { movingDuration + stationaryDuration + unclassifiedDuration }
    public var observedDuration: TimeInterval { coveredDuration + gapDuration }
    public var coverage: Double? { observedDuration > 0 ? coveredDuration / observedDuration : nil }
}

/// Constant-size, checkpointed projection of standard receipts. Duplicate and
/// stationary-jitter route rejections still provide observation evidence.
public struct RecordingDurationAccumulator: Codable, Sendable {
    private struct Anchor: Codable, Sendable {
        let sample: RawLocationSample
        let runID: UUID
        let receivedAt: Date
        let receivedUptime: TimeInterval
        let motion: MotionState
        let reliable: Bool
    }
    public private(set) var summary = RecordingDurationSummary()
    private var anchor: Anchor?
    private var detector = MotionStateDetector()
    private var interrupted = false
    public init() {}

    /// An explicit off interval is outside the denominator. A service restart
    /// keeps its endpoints but cannot turn an interruption into measured time.
    public mutating func endWindow() { anchor = nil; detector.reset(); interrupted = false }
    public mutating func interrupt() { detector.reset(); interrupted = true }

    public mutating func observe(_ envelope: RecordingEnvelope,
                                 realtimeDecision: RealtimeTrackDecision? = nil) {
        let sample = envelope.sample, config = envelope.configuration
        guard sample.source == .standard else { return }
        guard sample.timestamp.timeIntervalSince1970.isFinite,
              envelope.receivedAt.timeIntervalSince1970.isFinite,
              envelope.receivedUptime.isFinite else { interrupt(); return }
        // Stale/future points and late deliveries cannot establish an interval.
        let age = envelope.receivedAt.timeIntervalSince(sample.timestamp)
        guard age <= config.maximumTrackAge, age >= -config.futureTimestampTolerance else { return }
        let previous = anchor
        let clockChanged = previous.map {
            $0.runID == envelope.runID && envelope.receivedUptime >= $0.receivedUptime
                && abs(envelope.receivedAt.timeIntervalSince($0.receivedAt)
                    - (envelope.receivedUptime - $0.receivedUptime)) > 5
        } ?? false
        if !clockChanged, let previous, sample.timestamp <= previous.sample.timestamp {
            if previous.runID != envelope.runID { endWindow() }
            else { return }
        }
        // A clock rollback across processes cannot be measured with uptime.
        // Start a new window rather than counting a negative/overlapping span.
        let usablePrevious = anchor

        var reliable = GeoMath.isValid(latitude: sample.latitude, longitude: sample.longitude)
            && sample.horizontalAccuracy.isFinite && sample.horizontalAccuracy >= 0
            && sample.horizontalAccuracy <= min(config.trackMaxAccuracy, TrackConnectionPolicy.maximumConnectionAccuracy)
        switch realtimeDecision {
        case .reject(.obviousTeleport), .reject(.accelerationDiscontinuity): reliable = false
        case .newSegmentCandidate(_, let reason) where [.distanceGap, .unreliableGap, .insufficientConnectionEvidence].contains(reason): reliable = false
        default: break
        }
        let elapsed = usablePrevious.map { sample.timestamp.timeIntervalSince($0.sample.timestamp) } ?? 0
        let sameRun = usablePrevious?.runID == envelope.runID
        let maximumInterval = usablePrevious?.motion == .stationary ? 120 : TrackConnectionPolicy.maximumContinuousInterval
        if clockChanged || interrupted || !sameRun || elapsed > maximumInterval || !reliable { detector.reset() }
        let motion = reliable ? detector.observe(sample, configuration: config).state : .unknown
        defer {
            anchor = Anchor(sample: sample, runID: envelope.runID, receivedAt: envelope.receivedAt,
                            receivedUptime: envelope.receivedUptime, motion: motion, reliable: reliable)
            interrupted = false
            if summary.firstObservationAt == nil { summary.firstObservationAt = sample.timestamp }
            summary.lastObservationAt = sample.timestamp
        }
        guard let previous = usablePrevious else { return }
        if clockChanged {
            // Wall-clock jumps have no trustworthy calendar duration. In the
            // same process only monotonic receipt elapsed is counted as a gap.
            summary.gapDuration += max(0, envelope.receivedUptime - previous.receivedUptime)
            return
        }
        guard elapsed > 0, elapsed.isFinite else { return }
        guard sameRun, !interrupted, reliable, previous.reliable else {
            summary.gapDuration += elapsed; return
        }
        let distance = GeoMath.distanceMeters(from: (previous.sample.latitude, previous.sample.longitude),
                                              to: (sample.latitude, sample.longitude))
        let stationary = motion == .stationary && previous.motion == .stationary
            && distance <= max(config.dynamicStationaryRadius(horizontalAccuracy: sample.horizontalAccuracy),
                               config.dynamicStationaryRadius(horizontalAccuracy: previous.sample.horizontalAccuracy))
            && [sample.systemSpeed, previous.sample.systemSpeed].allSatisfy { !$0.isFinite || $0 < config.movingMinimumDerivedSpeed }
        if stationary, elapsed <= 120 {
            summary.stationaryDuration += elapsed
        } else if TrackConnectionPolicy.decision(source: .coreLocation, elapsed: elapsed, distance: distance).isConnected {
            // Independent speed agreement also protects the summary when no
            // live pipeline decision is available during standalone replay.
            let speed = distance / elapsed
            let continuousEvidence: Bool
            if case .candidate? = realtimeDecision { continuousEvidence = config.algorithmVersion == 2 }
            else { continuousEvidence = false }
            let supported = sample.systemSpeed.isFinite && sample.systemSpeed >= 0
                && abs(sample.systemSpeed - speed) <= max(10, speed * 0.4)
            if distance >= 500, speed >= 70, !supported, !continuousEvidence { summary.gapDuration += elapsed }
            else if motion == .moving && previous.motion == .moving { summary.movingDuration += elapsed }
            else { summary.unclassifiedDuration += elapsed }
        } else { summary.gapDuration += elapsed }
    }
}
