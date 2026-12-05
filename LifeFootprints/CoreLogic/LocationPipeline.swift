import Foundation
import CoreLocation

public enum LocationSampleSource: String, Codable, Hashable, Sendable {
    case standard
    case significantChange
    case visit
    case unknownWakeup
}

public struct RawLocationSample: Equatable, Codable, Sendable {
    public let sampleID: UUID?
    public let observationID: UUID
    public let latitude: Double
    public let longitude: Double
    public let timestamp: Date
    public let altitude: Double
    public let verticalAccuracy: Double
    public let speed: Double
    public let course: Double
    public let horizontalAccuracy: Double
    public let source: LocationSampleSource
    public let receivedAt: Date?
    public var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
    public var systemSpeed: Double { speed }

    public init(latitude: Double, longitude: Double, timestamp: Date,
                altitude: Double = 0, speed: Double = -1, course: Double = -1,
                horizontalAccuracy: Double, verticalAccuracy: Double = -1,
                source: LocationSampleSource, receivedAt: Date? = nil,
                observationID: UUID? = nil, sampleID: UUID? = nil) {
        self.sampleID = sampleID
        self.observationID = observationID ?? sampleID ?? UUID()
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
        self.altitude = altitude
        self.verticalAccuracy = verticalAccuracy
        self.speed = speed
        self.course = course
        self.horizontalAccuracy = horizontalAccuracy
        self.source = source
        self.receivedAt = receivedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sampleID = try container.decodeIfPresent(UUID.self, forKey: .sampleID)
        self.sampleID = sampleID
        observationID = try container.decodeIfPresent(UUID.self, forKey: .observationID) ?? sampleID ?? UUID()
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        altitude = try container.decode(Double.self, forKey: .altitude)
        verticalAccuracy = try container.decode(Double.self, forKey: .verticalAccuracy)
        speed = try container.decode(Double.self, forKey: .speed)
        course = try container.decode(Double.self, forKey: .course)
        horizontalAccuracy = try container.decode(Double.self, forKey: .horizontalAccuracy)
        source = try container.decode(LocationSampleSource.self, forKey: .source)
        receivedAt = try container.decodeIfPresent(Date.self, forKey: .receivedAt)
    }

    public init(_ location: CLLocation, source: LocationSampleSource) {
        self.init(latitude: location.coordinate.latitude,
                  longitude: location.coordinate.longitude,
                  timestamp: location.timestamp, altitude: location.altitude,
                  speed: location.speed, course: location.course,
                  horizontalAccuracy: location.horizontalAccuracy,
                  verticalAccuracy: location.verticalAccuracy, source: source, receivedAt: Date())
    }
}

public struct SegmentGapProfile: Equatable, Codable, Sendable {
    public var maximumTimeGap: TimeInterval
    public var maximumDistanceGap: Double
    public init(maximumTimeGap: TimeInterval, maximumDistanceGap: Double) {
        self.maximumTimeGap = maximumTimeGap
        self.maximumDistanceGap = maximumDistanceGap
    }
}

public struct PostFilterConfiguration: Equatable, Codable, Sendable {
    public var maximumPendingDuration: TimeInterval = 20
    public var windowPointCount: Int = 5
    public var windowMaxDuration: TimeInterval = 3 * 60
    public var triSpikeEnabled = true
    public var quadSpikeEnabled = true
    public var isolatedPointEnabled = true
    public var redundantPointEnabled = true
    public var maxAccuracyForAngleAnalysis: Double = 80
    public var minimumEvidenceConfidence: Double = 0.72
    public var minimumSpikeDeviation: Double = 45
    public var isolatedPointDeviation: Double = 70
    public var minimumTriDetourRatio: Double = 2.8
    public var minimumQuadDetourRatio: Double = 3.4
    public var extremeDetourRatio: Double = 7
    public var speedContinuityRatio: Double = 3.2
    public var speedContinuityDelta: Double = 12
    public var accuracyDegradationTolerance: Double = 10
    public var redundantDistance: Double = 6
    public var redundantMaximumSpeed: Double = 1.8

    public init() {}
}

public struct LocationFilterConfiguration: Equatable, Codable, Sendable {
    public var algorithmVersion: Int? = 2
    public var displayMaxAccuracy: Double = 150
    public var trackMaxAccuracy: Double = 100
    public var maximumDisplayAge: TimeInterval = 120
    public var maximumTrackAge: TimeInterval = 15 * 60
    public var futureTimestampTolerance: TimeInterval = 5
    public var stationaryEntryDuration: TimeInterval = 40
    public var stationaryEntryBaseRadius: Double = 12
    public var stationaryAccuracyCap: Double = 35
    public var stationaryExitBaseRadius: Double = 24
    public var stationaryMinimumRadius: Double = 8
    public var stationaryMaximumRadius: Double = 35
    public var stationaryAccuracyWeight: Double = 0.35
    public var stationaryRecentPointCount: Int = 16
    public var stationaryRecentDuration: TimeInterval = 75
    public var movingMinimumStepDistance: Double = 8
    public var movingMinimumDerivedSpeed: Double = 0.8
    public var movementConfirmationCount: Int = 3
    public var displaySmoothingStrength: Double = 0.38
    public var minimumTrackDistance: Double = 3
    public var duplicateDistance: Double = 0.8
    public var maxPositiveAcceleration: Double = 12
    public var maxNegativeAcceleration: Double = 18
    public var teleportMinimumDistance: Double = 120
    public var teleportReturnRadius: Double = 60
    public var unreliableAccuracy: Double = 65
    public var obviousTeleportMinimumDistance: Double = 5_000
    public var obviousTeleportMaximumInterval: TimeInterval = 20
    public var obviousTeleportMinimumAccuracy: Double = 55
    public var segmentGapProfiles: [LocationSampleSource: SegmentGapProfile] = [
        .standard: .init(maximumTimeGap: 5 * 60, maximumDistanceGap: 5_000),
        .significantChange: .init(maximumTimeGap: 45 * 60,
                                  maximumDistanceGap: 75_000),
        .visit: .init(maximumTimeGap: 12 * 60 * 60, maximumDistanceGap: 250_000),
    ]
    public var automaticSessionGap: TimeInterval = 6 * 60 * 60
    public var batchSize: Int = 20
    public var batchMaxDuration: TimeInterval = 60
    public var postFilter = PostFilterConfiguration()
    public init() {}

    public func gapProfile(for source: LocationSampleSource) -> SegmentGapProfile {
        segmentGapProfiles[source]
            ?? .init(maximumTimeGap: 5 * 60, maximumDistanceGap: 5_000)
    }

    public func dynamicStationaryRadius(horizontalAccuracy: Double) -> Double {
        let accuracy = min(stationaryAccuracyCap, max(0, horizontalAccuracy))
        return min(stationaryMaximumRadius,
                   max(stationaryMinimumRadius,
                       stationaryEntryBaseRadius + accuracy * stationaryAccuracyWeight))
    }
}

public enum LocationQualityRejectionReason: String, CaseIterable, Sendable {
    case invalidCoordinate, invalidTimestamp, invalidAccuracy, poorAccuracy
    case staleTimestamp, futureTimestamp, outOfOrder
}

public enum LocationQualityDecision: Equatable, Sendable {
    case accept(RawLocationSample)
    case reject(LocationQualityRejectionReason)
}

public struct LocationQualityGate: Codable, Sendable {
    private var lastAcceptedTimestamp: Date?
    public init() {}
    public mutating func reset() { lastAcceptedTimestamp = nil }

    public mutating func evaluate(_ sample: RawLocationSample, now: Date,
                                  maximumAccuracy: Double, maximumAge: TimeInterval,
                                  futureTolerance: TimeInterval) -> LocationQualityDecision {
        guard GeoMath.isValid(latitude: sample.latitude, longitude: sample.longitude) else {
            return .reject(.invalidCoordinate)
        }
        guard sample.timestamp.timeIntervalSince1970.isFinite,
              now.timeIntervalSince1970.isFinite else { return .reject(.invalidTimestamp) }
        guard sample.horizontalAccuracy.isFinite, sample.horizontalAccuracy >= 0 else {
            return .reject(.invalidAccuracy)
        }
        guard sample.horizontalAccuracy <= maximumAccuracy else { return .reject(.poorAccuracy) }
        let age = now.timeIntervalSince(sample.timestamp)
        guard age <= maximumAge else { return .reject(.staleTimestamp) }
        guard age >= -futureTolerance else { return .reject(.futureTimestamp) }
        if let lastAcceptedTimestamp, sample.timestamp <= lastAcceptedTimestamp {
            return .reject(.outOfOrder)
        }
        lastAcceptedTimestamp = sample.timestamp
        return .accept(sample)
    }
}

public enum MotionState: String, Codable, Sendable { case unknown, moving, stationary }

public struct StationaryState: Equatable, Codable, Sendable {
    private let centerValue: CoordinateValue
    public var center: CLLocationCoordinate2D {
        .init(latitude: centerValue.latitude, longitude: centerValue.longitude)
    }
    public let enteredAt: Date
    public let radius: Double
    public let confidence: Double

    public init(center: CLLocationCoordinate2D, enteredAt: Date,
                radius: Double, confidence: Double) {
        self.centerValue = CoordinateValue(latitude: center.latitude, longitude: center.longitude)
        self.enteredAt = enteredAt
        self.radius = radius
        self.confidence = confidence
    }

    public static func == (lhs: StationaryState, rhs: StationaryState) -> Bool {
        lhs.center.latitude == rhs.center.latitude
            && lhs.center.longitude == rhs.center.longitude
            && lhs.enteredAt == rhs.enteredAt
            && lhs.radius == rhs.radius
            && lhs.confidence == rhs.confidence
    }
}

public struct MotionObservation: Equatable, Codable, Sendable {
    public let state: MotionState
    public let centerLatitude: Double
    public let centerLongitude: Double
    public let dynamicRadius: Double
    public let stationaryState: StationaryState?

    public init(state: MotionState, centerLatitude: Double, centerLongitude: Double,
                dynamicRadius: Double, stationaryState: StationaryState? = nil) {
        self.state = state
        self.centerLatitude = centerLatitude
        self.centerLongitude = centerLongitude
        self.dynamicRadius = dynamicRadius
        self.stationaryState = stationaryState
    }
}

enum WalkingDepartureEvidence {
    static func supports(_ sample: RawLocationSample, after previous: RawLocationSample?) -> Bool {
        guard let previous, sample.source == .standard, previous.source == .standard,
              max(sample.horizontalAccuracy, previous.horizontalAccuracy) <= 15,
              sample.systemSpeed.isFinite, (0.5...3.5).contains(sample.systemSpeed) else { return false }
        let elapsed = sample.timestamp.timeIntervalSince(previous.timestamp)
        guard elapsed > 0, elapsed <= 15 else { return false }
        let step = GeoMath.distanceMeters(from: (previous.latitude, previous.longitude),
            to: (sample.latitude, sample.longitude))
        let derived = step / elapsed
        return step >= 2 && (0.5...3.5).contains(derived)
            && abs(sample.systemSpeed - derived) <= max(0.5, sample.systemSpeed * 0.5)
    }
}

public struct MotionStateDetector: Codable, Sendable {
    private var state: MotionState = .unknown
    private var recentSamples: [RawLocationSample] = []
    private var stationaryState: StationaryState?
    private var outsideCount = 0
    private var movingEvidenceCount = 0
    public init() {}

    public mutating func reset() {
        state = .unknown
        recentSamples.removeAll(keepingCapacity: true)
        stationaryState = nil
        outsideCount = 0
        movingEvidenceCount = 0
    }

    public mutating func observe(_ sample: RawLocationSample,
                                 configuration: LocationFilterConfiguration) -> MotionObservation {
        var previous = recentSamples.last
        if let previous, sample.timestamp.timeIntervalSince(previous.timestamp) > configuration.stationaryRecentDuration {
            reset()
        }
        if recentSamples.isEmpty { previous = nil }
        recentSamples.append(sample)
        let oldestAllowed = sample.timestamp.addingTimeInterval(
            -configuration.stationaryRecentDuration)
        recentSamples.removeAll { $0.timestamp < oldestAllowed }
        while recentSamples.count > max(3, configuration.stationaryRecentPointCount) {
            var removal = 1
            var shortestSpan = TimeInterval.greatestFiniteMagnitude
            for index in 1..<(recentSamples.count - 1) {
                let span = recentSamples[index + 1].timestamp.timeIntervalSince(recentSamples[index - 1].timestamp)
                if span < shortestSpan { shortestSpan = span; removal = index }
            }
            recentSamples.remove(at: removal)
        }

        if let locked = stationaryState {
            let distance = GeoMath.distanceMeters(
                from: (locked.center.latitude, locked.center.longitude),
                to: (sample.latitude, sample.longitude))
            let exitRadius = max(configuration.stationaryExitBaseRadius,
                                 locked.radius * 1.4)
            if distance > exitRadius { outsideCount += 1 } else { outsideCount = 0 }
            movingEvidenceCount = configuration.algorithmVersion == 2
                && WalkingDepartureEvidence.supports(sample, after: previous)
                && distance >= max(8, sample.horizontalAccuracy * 1.5)
                ? movingEvidenceCount + 1 : 0
            if outsideCount >= max(2, configuration.movementConfirmationCount)
                || movingEvidenceCount >= max(3, configuration.movementConfirmationCount) {
                state = .moving
                stationaryState = nil
                outsideCount = 0
                movingEvidenceCount = 0
                recentSamples = [sample]
            } else {
                state = .stationary
                return observation(center: locked.center, radius: locked.radius)
            }
        }

        let centerResult = robustCenter(configuration: configuration)
        let radius = configuration.dynamicStationaryRadius(
            horizontalAccuracy: centerResult.meanAccuracy)
        let spread = recentSamples.map {
            GeoMath.distanceMeters(
                from: (centerResult.coordinate.latitude, centerResult.coordinate.longitude),
                to: ($0.latitude, $0.longitude))
        }.max() ?? 0
        let duration = (recentSamples.last?.timestamp.timeIntervalSince(
            recentSamples.first?.timestamp ?? sample.timestamp)) ?? 0

        if duration >= configuration.stationaryEntryDuration,
           spread <= radius,
           recentSamples.count >= max(3, configuration.movementConfirmationCount) {
            let confidence = min(1, max(0,
                (Double(recentSamples.count) / Double(configuration.stationaryRecentPointCount))
                * 0.45 + (1 - spread / max(radius, 1)) * 0.55))
            let locked = StationaryState(
                center: centerResult.coordinate, enteredAt: sample.timestamp,
                radius: radius, confidence: confidence)
            stationaryState = locked
            state = .stationary
            outsideCount = 0
            movingEvidenceCount = 0
            return observation(center: locked.center, radius: locked.radius)
        }

        if let previous {
            let elapsed = sample.timestamp.timeIntervalSince(previous.timestamp)
            let step = GeoMath.distanceMeters(
                from: (previous.latitude, previous.longitude),
                to: (sample.latitude, sample.longitude))
            let speed = elapsed > 0 ? step / elapsed : 0
            let stepEvidence = step >= max(
                configuration.movingMinimumStepDistance,
                configuration.dynamicStationaryRadius(
                    horizontalAccuracy: max(previous.horizontalAccuracy, sample.horizontalAccuracy)))
                && speed >= configuration.movingMinimumDerivedSpeed
            let windowStart = sample.timestamp.addingTimeInterval(-15)
            let anchor = recentSamples.first(where: { $0.timestamp >= windowStart }) ?? sample
            let windowElapsed = sample.timestamp.timeIntervalSince(anchor.timestamp)
            let windowDistance = GeoMath.distanceMeters(from: (anchor.latitude, anchor.longitude),
                to: (sample.latitude, sample.longitude))
            let windowEvidence = windowElapsed > 0
                && windowDistance >= configuration.dynamicStationaryRadius(
                    horizontalAccuracy: max(anchor.horizontalAccuracy, sample.horizontalAccuracy))
                && windowDistance / windowElapsed >= configuration.movingMinimumDerivedSpeed
            movingEvidenceCount = (stepEvidence || windowEvidence) ? movingEvidenceCount + 1 : 0
        }
        if movingEvidenceCount >= max(2, configuration.movementConfirmationCount) {
            state = .moving
        } else if state != .moving {
            state = .unknown
        }
        return observation(center: centerResult.coordinate, radius: radius)
    }

    private func observation(center: CLLocationCoordinate2D,
                             radius: Double) -> MotionObservation {
        .init(state: state, centerLatitude: center.latitude,
              centerLongitude: center.longitude, dynamicRadius: radius,
              stationaryState: stationaryState)
    }

    private func robustCenter(configuration: LocationFilterConfiguration)
        -> (coordinate: CLLocationCoordinate2D, meanAccuracy: Double) {
        guard !recentSamples.isEmpty else {
            return (.init(latitude: 0, longitude: 0),
                    configuration.stationaryMaximumRadius)
        }
        let sortedLatitudes = recentSamples.map(\.latitude).sorted()
        let sortedLongitudes = recentSamples.map(\.longitude).sorted()
        let middle = recentSamples.count / 2
        let median = CLLocationCoordinate2D(latitude: sortedLatitudes[middle],
                                            longitude: sortedLongitudes[middle])
        let inliers = recentSamples.filter { candidate in
            let distance = GeoMath.distanceMeters(
                from: (median.latitude, median.longitude),
                to: (candidate.latitude, candidate.longitude))
            let allowance = min(configuration.stationaryMaximumRadius,
                configuration.stationaryEntryBaseRadius
                    + max(0, candidate.horizontalAccuracy))
            return distance <= max(configuration.stationaryMinimumRadius, allowance)
        }
        let values = inliers.isEmpty ? recentSamples : inliers
        var latitude = 0.0
        var longitude = 0.0
        var totalWeight = 0.0
        var accuracy = 0.0
        for value in values {
            let weight = 1 / pow(max(1, value.horizontalAccuracy), 2)
            latitude += value.latitude * weight
            longitude += value.longitude * weight
            accuracy += value.horizontalAccuracy
            totalWeight += weight
        }
        return (.init(latitude: latitude / totalWeight,
                      longitude: longitude / totalWeight),
                accuracy / Double(values.count))
    }
}

public struct DisplayLocation: Equatable, Codable, Sendable {
    public let latitude: Double, longitude: Double
    public let timestamp: Date
    public let horizontalAccuracy: Double
    public let altitude: Double
}

public enum DisplayLocationProcessingDecision: String, Codable, Sendable {
    case initial
    case smoothedMoving
    case stationaryLock
}

public struct DisplayLocationFilter: Codable, Sendable {
    private var displayed: DisplayLocation?
    private var stationarySince: Date?
    private var lockedCenter: DisplayLocation?
    private var outsideCount = 0
    public private(set) var lastDecision: DisplayLocationProcessingDecision = .initial
    public init() {}
    public mutating func reset() {
        displayed = nil; stationarySince = nil; lockedCenter = nil; outsideCount = 0
        lastDecision = .initial
    }

    public mutating func evaluate(_ sample: RawLocationSample,
                                  motion: MotionObservation? = nil,
                                  configuration: LocationFilterConfiguration) -> DisplayLocation {
        guard let previous = displayed else {
            let result = makeDisplay(sample); displayed = result
            stationarySince = sample.timestamp
            lastDecision = .initial
            return result
        }
        if motion?.state == .stationary {
            if lockedCenter == nil { lockedCenter = previous }
            lastDecision = .stationaryLock
            return lockedCenter ?? previous
        }
        if motion?.state == .moving { lockedCenter = nil }
        stationarySince = nil
        outsideCount = 0
        let accuracyFactor = max(0, min(1, 1 - sample.horizontalAccuracy
                                        / configuration.displayMaxAccuracy))
        let alpha = min(0.82, max(configuration.displaySmoothingStrength,
                                  configuration.displaySmoothingStrength + accuracyFactor * 0.32))
        let result = DisplayLocation(
            latitude: previous.latitude + (sample.latitude - previous.latitude) * alpha,
            longitude: previous.longitude + (sample.longitude - previous.longitude) * alpha,
            timestamp: sample.timestamp, horizontalAccuracy: sample.horizontalAccuracy,
            altitude: sample.altitude)
        displayed = result
        lastDecision = .smoothedMoving
        return result
    }

    private func makeDisplay(_ sample: RawLocationSample) -> DisplayLocation {
        .init(latitude: sample.latitude, longitude: sample.longitude,
              timestamp: sample.timestamp, horizontalAccuracy: sample.horizontalAccuracy,
              altitude: sample.altitude)
    }
}

public enum BackgroundTrackingState: String, Sendable {
    case lowPower, confirmingMovement, moving, stationary
}

public enum BackgroundTravelMode: String, Equatable, Sendable {
    case unknown, pedestrian, automotive
}

public struct BackgroundSamplingDirective: Equatable, Sendable {
    public let state: BackgroundTrackingState
    public let wantsStandardUpdates: Bool
    public let desiredAccuracy: Double
    public let distanceFilter: Double
    public let travelMode: BackgroundTravelMode

    public init(state: BackgroundTrackingState, wantsStandardUpdates: Bool,
                desiredAccuracy: Double, distanceFilter: Double,
                travelMode: BackgroundTravelMode = .unknown) {
        self.state = state
        self.wantsStandardUpdates = wantsStandardUpdates
        self.desiredAccuracy = desiredAccuracy
        self.distanceFilter = distanceFilter
        self.travelMode = travelMode
    }
}

public struct BackgroundTrackingPolicy: Sendable {
    public static let pedestrianDistanceFilter: Double = 3
    private(set) var state: BackgroundTrackingState = .lowPower
    private var precisionBurstUntil: Date?
    private var travelMode: BackgroundTravelMode = .unknown
    private var activityHint: BackgroundTravelMode?
    private var fastEvidenceCount = 0
    private var slowEvidenceCount = 0
    private var lastMotion: MotionState?
    private var lastObservedAt: Date?
    public init() {}

    public mutating func observe(source: LocationSampleSource, motion: MotionState?, now: Date,
                                 appIsActive: Bool, speed: Double? = nil)
        -> BackgroundSamplingDirective {
        lastMotion = motion
        lastObservedAt = now
        if source == .significantChange || source == .visit {
            state = .confirmingMovement; precisionBurstUntil = now.addingTimeInterval(120)
        } else if motion == .moving {
            state = .moving; precisionBurstUntil = nil
        } else if let speed, speed.isFinite, speed >= 1.2 {
            state = .confirmingMovement; precisionBurstUntil = now.addingTimeInterval(120)
        } else if precisionBurstUntil.map({ $0 > now }) == true {
            state = .confirmingMovement
        } else if motion == .stationary {
            state = .stationary
        } else { state = .lowPower }
        updateTravelMode(speed: speed, motion: motion)
        if let activityHint { travelMode = activityHint }
        return Self.directive(for: state, travelMode: travelMode)
    }

    public mutating func noteActivity(_ kind: MotionActivityKind?) {
        switch kind {
        case .automotive: activityHint = .automotive
        case .walking, .running, .cycling: activityHint = .pedestrian
        default: activityHint = nil
        }
    }

    public mutating func resume(now: Date, appIsActive: Bool) -> BackgroundSamplingDirective {
        let recentMotion = lastObservedAt.map { now.timeIntervalSince($0) <= 120
            && now >= $0 } == true ? lastMotion : nil
        return observe(source: .standard, motion: recentMotion, now: now,
                       appIsActive: appIsActive)
    }

    private mutating func updateTravelMode(speed: Double?, motion: MotionState?) {
        guard motion == .moving, let speed, speed.isFinite, speed >= 0 else {
            if motion == .stationary {
                fastEvidenceCount = 0
                slowEvidenceCount = 0
            }
            return
        }
        if speed >= 8 {
            fastEvidenceCount += 1
            slowEvidenceCount = 0
            if fastEvidenceCount >= 2 { travelMode = .automotive }
        } else if speed <= 3.5 {
            slowEvidenceCount += 1
            fastEvidenceCount = 0
            if slowEvidenceCount >= 3 { travelMode = .pedestrian }
        } else {
            fastEvidenceCount = 0
            slowEvidenceCount = 0
        }
    }

    public static func adaptiveDirective(for state: BackgroundTrackingState, speed: Double?,
                                         travelMode: BackgroundTravelMode = .unknown) -> BackgroundSamplingDirective {
        var distance = pedestrianDistanceFilter
        if state == .moving, let speed, speed.isFinite, speed >= 0 {
            distance = speed <= 3.5 ? pedestrianDistanceFilter : max(5, min(25, speed * 1.5))
        }
        let base = directive(for: state)
        return .init(state: state, wantsStandardUpdates: base.wantsStandardUpdates,
                     desiredAccuracy: base.desiredAccuracy,
                     distanceFilter: state == .moving ? distance : base.distanceFilter,
                     travelMode: travelMode)
    }

    public static func directive(for state: BackgroundTrackingState,
                                 travelMode: BackgroundTravelMode = .unknown) -> BackgroundSamplingDirective {
        let wantsStandard = true
        switch state {
        case .moving, .confirmingMovement:
            return .init(state: state, wantsStandardUpdates: wantsStandard,
                         desiredAccuracy: kCLLocationAccuracyNearestTenMeters,
                         distanceFilter: pedestrianDistanceFilter, travelMode: travelMode)
        case .stationary:
            return .init(state: state, wantsStandardUpdates: wantsStandard,
                         desiredAccuracy: kCLLocationAccuracyNearestTenMeters,
                         distanceFilter: pedestrianDistanceFilter, travelMode: travelMode)
        case .lowPower:
            return .init(state: state, wantsStandardUpdates: wantsStandard,
                         desiredAccuracy: kCLLocationAccuracyNearestTenMeters,
                         distanceFilter: pedestrianDistanceFilter, travelMode: travelMode)
        }
    }
}

public struct LocationPipelineMetrics: Equatable, Codable, Sendable {
    public var rawSampleCount = 0
    public var qualityRejectedCount = 0
    public var displayAcceptedCount = 0
    public var displayRejectedCount = 0
    public var displayHeldCount = 0
    public var realtimeRejectedCount = 0
    public var candidateCount = 0
    public var postTriSpikeRemovedCount = 0
    public var postQuadSpikeRemovedCount = 0
    public var postIsolatedRemovedCount = 0
    public var postRedundantRemovedCount = 0
    public var finalizedCount = 0
    public var newSegmentCount = 0
    public var stationaryTransitionCount = 0
    public var movingTransitionCount = 0
    public var qualityRejectionsByReason: [String: Int] = [:]
    public var realtimeRejectionsByReason: [String: Int] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value(_ key: CodingKeys) throws -> Int { try container.decodeIfPresent(Int.self, forKey: key) ?? 0 }
        rawSampleCount = try value(.rawSampleCount)
        qualityRejectedCount = try value(.qualityRejectedCount)
        displayAcceptedCount = try value(.displayAcceptedCount)
        displayRejectedCount = try value(.displayRejectedCount)
        displayHeldCount = try value(.displayHeldCount)
        realtimeRejectedCount = try value(.realtimeRejectedCount)
        candidateCount = try value(.candidateCount)
        postTriSpikeRemovedCount = try value(.postTriSpikeRemovedCount)
        postQuadSpikeRemovedCount = try value(.postQuadSpikeRemovedCount)
        postIsolatedRemovedCount = try value(.postIsolatedRemovedCount)
        postRedundantRemovedCount = try value(.postRedundantRemovedCount)
        finalizedCount = try value(.finalizedCount)
        newSegmentCount = try value(.newSegmentCount)
        stationaryTransitionCount = try value(.stationaryTransitionCount)
        movingTransitionCount = try value(.movingTransitionCount)
        qualityRejectionsByReason = try container.decodeIfPresent([String: Int].self,
                                                                  forKey: .qualityRejectionsByReason) ?? [:]
        realtimeRejectionsByReason = try container.decodeIfPresent([String: Int].self,
                                                                   forKey: .realtimeRejectionsByReason) ?? [:]
    }

    public var rawCount: Int { rawSampleCount }
    public var displayAccepted: Int { displayAcceptedCount }
    public var displayRejected: Int { displayRejectedCount }
    public var trackAccepted: Int { candidateCount }
    public var trackRejected: Int { realtimeRejectedCount + qualityRejectedCount }
    public var stationaryRejectedCount: Int { realtimeRejectedCount }
    public var teleportRejectedCount: Int { realtimeRejectedCount }
    public var motionStateTransitions: Int {
        stationaryTransitionCount + movingTransitionCount
    }
}

public struct LocationPipelineOutput: Equatable, Sendable {
    public let displayLocation: DisplayLocation?
    public let displayDecision: DisplayLocationProcessingDecision?
    public let displayRejection: LocationQualityRejectionReason?
    public let displayMotion: MotionObservation?
    public let realtimeDecision: RealtimeTrackDecision?
    public let trackQualityRejection: LocationQualityRejectionReason?
    public let trackMotion: MotionObservation?
    public let postFilterOutput: TrackCorrectionOutput?
    public let finalizedTrackPoints: [FinalizedTrackPoint]
    public let segmentBreakReason: TrackSegmentBreakReason?

    public var motion: MotionObservation? { trackMotion ?? displayMotion }
}

public struct CoreLocationPipeline: Codable, Sendable {
    private var displayGate = LocationQualityGate()
    private var trackGate = LocationQualityGate()
    private var displayFilter = DisplayLocationFilter()
    private var displayMotionDetector = MotionStateDetector()
    private var trackMotionDetector = MotionStateDetector()
    private var trackFilter = TrackPointFilter()
    private var corrector = TrackWindowCorrector()
    private var lastTrackMotionState: MotionState?
    private var liveTrack = LiveTrackBuffer()
    public var liveTrackSnapshot: LiveTrackSnapshot { liveTrack.snapshot }
    private var lastDisplaySampleAt: Date?
    public private(set) var metrics = LocationPipelineMetrics()
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case displayGate, trackGate, displayFilter, displayMotionDetector, trackMotionDetector
        case trackFilter, corrector, lastTrackMotionState, lastDisplaySampleAt, metrics
    }

    public mutating func adoptLiveTrack(from other: CoreLocationPipeline) {
        liveTrack = other.liveTrack
    }

    public mutating func reset() {
        resetDisplayState()
        trackGate.reset()
        trackMotionDetector.reset()
        trackFilter.reset()
        corrector.resetForNewSegment()
        lastTrackMotionState = nil
        metrics = .init()
        liveTrack.reset()
    }

    public mutating func resetDisplayState() {
        displayGate.reset()
        displayFilter.reset()
        displayMotionDetector.reset()
        lastDisplaySampleAt = nil
    }

    public mutating func resetTrackState() {
        trackGate.reset()
        trackMotionDetector.reset()
        trackFilter.reset()
        corrector.resetForNewSegment()
        lastTrackMotionState = nil
        liveTrack.startNewSegment()
    }

    public mutating func flushTrack() -> [FinalizedTrackPoint] {
        let points = corrector.flush()
        metrics.finalizedCount += points.count
        liveTrack.finalize(points)
        return points
    }

    public var pendingTrackPointCount: Int { corrector.pendingCount }

    public func pendingTrackDeadline(configuration: LocationFilterConfiguration = .init())
        -> TimeInterval? {
        corrector.pendingDeadline(maximumWait: configuration.postFilter.maximumPendingDuration)
    }

    public mutating func expirePendingTrack(at uptime: TimeInterval,
                                            configuration: LocationFilterConfiguration = .init())
        -> [FinalizedTrackPoint] {
        guard let deadline = pendingTrackDeadline(configuration: configuration),
              uptime >= deadline else { return [] }
        return flushTrack()
    }

    public mutating func process(_ sample: RawLocationSample, now: Date = Date(),
                                 wantsDisplay: Bool, wantsTrack: Bool,
                                 configuration: LocationFilterConfiguration = .init(),
                                 receivedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime)
        -> LocationPipelineOutput {
        metrics.rawSampleCount += 1
        var display: DisplayLocation?
        var displayDecision: DisplayLocationProcessingDecision?
        var displayRejection: LocationQualityRejectionReason?
        var displayMotion: MotionObservation?
        if wantsDisplay {
            switch displayGate.evaluate(sample, now: now,
                maximumAccuracy: configuration.displayMaxAccuracy,
                maximumAge: configuration.maximumDisplayAge,
                futureTolerance: configuration.futureTimestampTolerance) {
            case .accept(let accepted):
                if let lastDisplaySampleAt,
                   accepted.timestamp.timeIntervalSince(lastDisplaySampleAt) > configuration.maximumDisplayAge {
                    displayFilter.reset()
                    displayMotionDetector.reset()
                }
                lastDisplaySampleAt = accepted.timestamp
                let observed = displayMotionDetector.observe(
                    accepted, configuration: configuration)
                displayMotion = observed
                display = displayFilter.evaluate(
                    accepted, motion: observed, configuration: configuration)

                displayDecision = displayFilter.lastDecision
                metrics.displayAcceptedCount += 1
                if displayDecision == .stationaryLock { metrics.displayHeldCount += 1 }
            case .reject(let reason):
                displayRejection = reason
                metrics.displayRejectedCount += 1
            }
        }

        var realtimeDecision: RealtimeTrackDecision?
        var trackRejection: LocationQualityRejectionReason?
        var trackMotion: MotionObservation?
        var postOutput: TrackCorrectionOutput?
        var finalized = wantsTrack
            ? expirePendingTrack(at: receivedAtUptime, configuration: configuration) : []
        var segmentBreakReason: TrackSegmentBreakReason?
        if wantsTrack {
            switch trackGate.evaluate(sample, now: now,
                maximumAccuracy: configuration.trackMaxAccuracy,
                maximumAge: configuration.maximumTrackAge,
                futureTolerance: configuration.futureTimestampTolerance) {
            case .accept(let accepted):
                let observed = trackMotionDetector.observe(
                    accepted, configuration: configuration)
                trackMotion = observed
                registerMotionTransition(to: observed.state)
                let decision = trackFilter.evaluate(
                    accepted, motion: observed, configuration: configuration)
                var departures: [TrackCandidate] = []
                var startsNewSegment = false
                var departureRemovals: [RemovedCandidate] = []
                switch decision {
                case .candidate:
                    departures = trackFilter.takeDepartureCandidates()
                case .reject:
                    if observed.state == .moving { departures = trackFilter.takeDepartureCandidates() }
                case .newSegmentCandidate(let candidate, let reason):
                    startsNewSegment = true
                    let buffered = trackFilter.takeDepartureCandidates()
                    if reason == .insufficientConnectionEvidence,
                       Self.isWalkingDeparture(buffered, endingAt: candidate) {
                        departures = buffered
                    }
                }
                if !startsNewSegment {
                    for departure in departures {
                        let correction = corrector.push(departure, configuration: configuration.postFilter,
                            receivedAtUptime: receivedAtUptime)
                        finalized += correction.finalizedPoints
                        departureRemovals += correction.removedCandidates
                        register(correction)
                    }
                }
                realtimeDecision = decision
                switch decision {
                case .reject:
                    metrics.realtimeRejectedCount += 1
                    if case .reject(let reason) = decision {
                        metrics.realtimeRejectionsByReason[reason.rawValue, default: 0] += 1
                    }
                case .candidate(let candidate):
                    metrics.candidateCount += 1
                    let correction = corrector.push(
                        candidate, configuration: configuration.postFilter,
                        receivedAtUptime: receivedAtUptime)
                    postOutput = correction
                    finalized += correction.finalizedPoints
                    register(correction)
                case .newSegmentCandidate(let candidate, let reason):
                    metrics.candidateCount += 1
                    metrics.newSegmentCount += 1
                    let oldTail = corrector.flush()
                    corrector.resetForNewSegment()
                    finalized += oldTail
                    metrics.finalizedCount += oldTail.count
                    for departure in departures {
                        let recovered = corrector.push(departure, configuration: configuration.postFilter,
                            receivedAtUptime: receivedAtUptime)
                        finalized += recovered.finalizedPoints
                        departureRemovals += recovered.removedCandidates
                        register(recovered)
                    }
                    let correction = corrector.push(
                        candidate, configuration: configuration.postFilter,
                        receivedAtUptime: receivedAtUptime)
                    finalized += correction.finalizedPoints
                    register(correction)
                    postOutput = combinedOutput(
                        finalized: finalized,
                        removed: correction.removedCandidates)
                    segmentBreakReason = reason
                }
                if !departureRemovals.isEmpty {
                    postOutput = combinedOutput(finalized: postOutput?.finalizedPoints ?? [],
                        removed: departureRemovals + (postOutput?.removedCandidates ?? []))
                }
            case .reject(let reason):
                trackRejection = reason
                metrics.qualityRejectedCount += 1
                metrics.qualityRejectionsByReason[reason.rawValue, default: 0] += 1
            }
        }
        let output = LocationPipelineOutput(
            displayLocation: display, displayDecision: displayDecision,
            displayRejection: displayRejection, displayMotion: displayMotion,
            realtimeDecision: realtimeDecision,
            trackQualityRejection: trackRejection, trackMotion: trackMotion,
            postFilterOutput: postOutput, finalizedTrackPoints: finalized,
            segmentBreakReason: segmentBreakReason)
        liveTrack.consume(output)
        return output
    }

    private mutating func registerMotionTransition(to next: MotionState) {
        defer { lastTrackMotionState = next }
        guard let previous = lastTrackMotionState, previous != next else { return }
        if next == .stationary { metrics.stationaryTransitionCount += 1 }
        if next == .moving { metrics.movingTransitionCount += 1 }
    }

    private static func isWalkingDeparture(_ buffered: [TrackCandidate], endingAt candidate: TrackCandidate) -> Bool {
        guard let first = buffered.first,
              candidate.timestamp.timeIntervalSince(first.timestamp) <= 30 else { return false }
        let points = buffered + [candidate]
        guard points.allSatisfy({ $0.source == .standard && $0.horizontalAccuracy <= 15
            && $0.systemSpeed.isFinite && (0.5...3.5).contains($0.systemSpeed) }) else { return false }
        return zip(points, points.dropFirst()).allSatisfy { a, b in
            let elapsed = b.timestamp.timeIntervalSince(a.timestamp)
            guard elapsed > 0, elapsed <= 15 else { return false }
            let speed = GeoMath.distanceMeters(from: (a.coordinate.latitude, a.coordinate.longitude),
                to: (b.coordinate.latitude, b.coordinate.longitude)) / elapsed
            return (0.5...3.5).contains(speed)
                && abs(b.systemSpeed - speed) <= max(0.5, b.systemSpeed * 0.5)
        }
    }

    private mutating func register(_ output: TrackCorrectionOutput) {
        metrics.finalizedCount += output.finalizedPoints.count
        for removed in output.removedCandidates {
            switch removed.reason {
            case .triSpike: metrics.postTriSpikeRemovedCount += 1
            case .quadSpike: metrics.postQuadSpikeRemovedCount += 1
            case .isolated: metrics.postIsolatedRemovedCount += 1
            case .redundant: metrics.postRedundantRemovedCount += 1
            case .futureSharpAngle: break
            }
        }
    }

    private func combinedOutput(finalized: [FinalizedTrackPoint],
                                removed: [RemovedCandidate])
        -> TrackCorrectionOutput {
        if finalized.isEmpty, removed.isEmpty { return .pending }
        if removed.isEmpty { return .finalized(finalized) }
        if finalized.isEmpty {
            let reason = removed.first?.reason ?? .futureSharpAngle
            return .removed(candidateIDs: removed.map(\.candidateID), reason: reason)
        }
        return .mixed(finalized: finalized, removed: removed)
    }
}

public struct AutomaticTrajectoryRecorder: Codable, Sendable {
    private var sessionID: String?
    private var segmentID: String?
    private var segmentIndex = 0
    private var pendingBoundary: TrackSegmentBreakReason?
    public init() {}

    public mutating func beginNewSegment(_ reason: TrackSegmentBreakReason) {
        pendingBoundary = reason
    }

    public mutating func markLocationRestart() { beginNewSegment(.locationRestart) }

    public mutating func reset() {
        sessionID = nil
        segmentID = nil
        segmentIndex = 0
        pendingBoundary = nil
    }

    public mutating func draft(for point: FinalizedTrackPoint) -> FootprintDraft {
        let boundaryReason = pendingBoundary
        let startsSession = sessionID == nil
            || pendingBoundary == .sessionBoundary
            || pendingBoundary == .locationRestart
        if startsSession {
            let stamp = Int64((point.timestamp.timeIntervalSince1970 * 1_000).rounded())
            sessionID = "auto:\(stamp):\(point.candidateID.uuidString.lowercased())"
            segmentIndex = 0
            segmentID = "\(sessionID!):segment-v2:0"
        } else if pendingBoundary != nil {
            segmentIndex += 1
            segmentID = "\(sessionID!):segment-v2:\(segmentIndex)"
        }
        pendingBoundary = nil
        let resolvedSessionID = sessionID!
        let resolvedSegmentID = segmentID!
        var draft = FootprintDraft(
            latitude: point.coordinate.latitude,
            longitude: point.coordinate.longitude,
            timestamp: point.timestamp, source: FootprintSource.gps.rawValue,
            trajectoryID: "coreLocation:\(resolvedSessionID)",
            sessionID: resolvedSessionID, segmentID: resolvedSegmentID,
            altitude: point.altitude.isFinite ? point.altitude : nil,
            horizontalAccuracy: point.horizontalAccuracy,
            speed: point.derivedSpeed,
            course: point.course.isFinite && point.course >= 0 ? point.course : nil,
            sourceCoordinateSystem: .wgs84,
            captureID: point.candidateID.uuidString,
            receivedAt: point.receivedAt,
            captureChannelRaw: point.source.rawValue,
            observedSpeed: point.observedSpeed,
            verticalAccuracy: point.verticalAccuracy,
            processingVersion: "location-pipeline-v3",
            processingConfidence: point.finalConfidence)
        draft.recordingSegmentBreakReasonRaw = boundaryReason?.rawValue
        draft.recordingQualityRaw = point.quality.rawValue
        draft.recordingConfidence = point.finalConfidence
        draft.systemSpeed = point.systemSpeed
        draft.locationSourceRaw = point.source.rawValue
        return draft
    }
}
