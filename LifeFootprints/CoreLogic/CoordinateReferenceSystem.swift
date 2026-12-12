import Foundation

public enum CoordinateReferenceSystem: String, Codable, CaseIterable, Sendable {
    case unknown
    case wgs84
    case gcj02
}

public struct CoordinateValue: Equatable, Codable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public struct CoordinateNormalization: Equatable, Sendable {
    public let raw: CoordinateValue
    public let normalized: CoordinateValue
    public let sourceSystem: CoordinateReferenceSystem
    public let transformVersion: Int?

    public var wasTransformed: Bool { transformVersion != nil }
}

public enum CoordinateTransform {
    public static let algorithmVersion = 1

    private static let semiMajorAxis = 6_378_245.0
    private static let eccentricitySquared = 0.006_693_421_622_965_943_23

    private static let mainlandOutline: [(lon: Double, lat: Double)] = [
        (73.6, 39.4), (74.8, 40.5), (75.9, 40.3), (80.2, 42.2), (80.2, 45.0), (82.0, 45.3),
        (83.0, 47.2), (85.5, 47.0), (87.3, 49.1), (90.0, 47.9), (91.0, 45.1), (96.4, 42.7),
        (100.0, 42.6), (105.0, 41.6), (111.9, 43.7), (111.4, 44.4), (116.0, 45.7), (118.5, 47.5),
        (117.3, 49.6), (119.8, 50.3), (120.1, 52.8), (123.5, 53.5), (126.0, 53.3), (127.5, 49.8),
        (130.6, 48.9), (131.0, 47.7), (133.0, 48.1), (134.7, 48.3), (135.0, 47.5), (133.5, 45.0),
        (131.0, 44.9), (131.3, 43.4), (130.7, 42.4), (129.4, 42.4), (128.1, 41.4), (126.5, 41.4),
        (124.3, 39.9), (123.0, 38.5), (123.0, 37.5), (123.5, 35.0), (123.5, 33.0), (123.5, 31.5),
        (122.5, 29.5), (122.0, 28.5), (121.0, 27.0), (120.4, 25.9), (119.9, 25.2), (119.2, 24.3),
        (118.6, 23.5), (117.2, 22.9), (115.5, 22.6), (114.4, 22.56), (114.2, 22.56), (114.05, 22.5), (113.85, 22.5), (113.75, 22.45),
        (113.6, 22.33), (113.5, 22.22), (113.35, 22.05), (113.0, 21.8), (112.0, 21.45), (111.0, 21.3),
        (110.6, 20.6), (110.2, 20.2), (109.8, 20.5), (109.9, 21.0), (109.0, 21.45), (108.3, 21.55),
        (108.0, 21.5), (107.0, 21.9), (106.7, 22.8), (105.5, 23.2), (104.4, 22.8), (103.0, 22.5),
        (102.2, 22.4), (101.7, 21.2), (100.1, 21.5), (99.3, 22.1), (98.8, 23.9), (97.7, 23.9),
        (97.5, 24.8), (98.7, 25.9), (98.7, 27.5), (97.5, 28.5), (96.4, 28.4), (96.1, 29.3),
        (95.2, 29.0), (94.2, 29.0), (92.0, 27.8), (91.6, 27.8), (90.0, 28.2), (88.9, 28.0),
        (88.0, 27.9), (86.0, 28.0), (84.0, 28.8), (82.0, 30.1), (81.0, 30.2), (79.0, 31.4),
        (78.7, 32.5), (78.4, 34.0), (78.0, 35.5), (76.5, 35.9), (75.0, 37.0), (74.5, 38.5)
    ]

    private static let hainanOutline: [(lon: Double, lat: Double)] = [
        (108.6, 18.9), (109.0, 19.9), (110.0, 20.2), (111.1, 19.9),
        (111.1, 18.7), (110.2, 17.9), (109.0, 18.2)
    ]

    private static let hongKongMacauOutline: [(lon: Double, lat: Double)] = [
        (113.50, 22.08), (113.62, 22.08), (113.80, 22.15), (113.82, 22.13), (114.05, 22.13),
        (114.45, 22.14), (114.50, 22.40), (114.45, 22.58), (114.05, 22.53), (113.82, 22.42),
        (113.62, 22.24), (113.50, 22.20)
    ]

    private static func contains(_ outline: [(lon: Double, lat: Double)],
                                 latitude: Double, longitude: Double) -> Bool {
        var inside = false
        var previous = outline.count - 1
        for index in outline.indices {
            let a = outline[index]
            let b = outline[previous]
            if (a.lat > latitude) != (b.lat > latitude),
               longitude < (b.lon - a.lon) * (latitude - a.lat) / (b.lat - a.lat) + a.lon {
                inside.toggle()
            }
            previous = index
        }
        return inside
    }

    public static func isWithinApproximationBounds(latitude: Double,
                                                   longitude: Double) -> Bool {
        guard longitude >= 72.004 && longitude <= 137.8347
                && latitude >= 0.8293 && latitude <= 55.8271 else { return false }
        return contains(mainlandOutline, latitude: latitude, longitude: longitude)
            || contains(hainanOutline, latitude: latitude, longitude: longitude)
            || contains(hongKongMacauOutline, latitude: latitude, longitude: longitude)
    }

    public static func wgs84ToGcj02(latitude: Double,
                                    longitude: Double) -> CoordinateValue {
        guard isWithinApproximationBounds(latitude: latitude, longitude: longitude) else {
            return CoordinateValue(latitude: latitude, longitude: longitude)
        }
        let delta = rawDelta(latitude: latitude, longitude: longitude)
        return CoordinateValue(latitude: latitude + delta.latitude,
                               longitude: longitude + delta.longitude)
    }

    public static func gcj02ToWgs84(latitude: Double,
                                    longitude: Double,
                                    maximumIterations: Int = 8) -> CoordinateValue {
        guard isWithinApproximationBounds(latitude: latitude, longitude: longitude) else {
            return CoordinateValue(latitude: latitude, longitude: longitude)
        }
        var candidate = CoordinateValue(latitude: latitude, longitude: longitude)
        for _ in 0..<max(1, maximumIterations) {
            let forward = wgs84ToGcj02(latitude: candidate.latitude,
                                       longitude: candidate.longitude)
            let latitudeResidual = latitude - forward.latitude
            let longitudeResidual = longitude - forward.longitude
            candidate = CoordinateValue(latitude: candidate.latitude + latitudeResidual,
                                        longitude: candidate.longitude + longitudeResidual)
            if abs(latitudeResidual) < 1e-9 && abs(longitudeResidual) < 1e-9 { break }
        }
        return candidate
    }

    public static func normalize(latitude: Double, longitude: Double,
                                 sourceSystem: CoordinateReferenceSystem)
        -> CoordinateNormalization {
        let raw = CoordinateValue(latitude: latitude, longitude: longitude)
        switch sourceSystem {
        case .unknown, .wgs84:
            return CoordinateNormalization(raw: raw, normalized: raw,
                                           sourceSystem: sourceSystem,
                                           transformVersion: nil)
        case .gcj02:
            return CoordinateNormalization(
                raw: raw,
                normalized: gcj02ToWgs84(latitude: latitude, longitude: longitude),
                sourceSystem: sourceSystem,
                transformVersion: algorithmVersion)
        }
    }

    private static func rawDelta(latitude: Double, longitude: Double)
        -> CoordinateValue {
        let x = longitude - 105.0
        let y = latitude - 35.0
        var latitudeDelta = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y
            + 0.1 * x * y + 0.2 * sqrt(abs(x))
        latitudeDelta += (20.0 * sin(6.0 * x * .pi)
                          + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        latitudeDelta += (20.0 * sin(y * .pi)
                          + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        latitudeDelta += (160.0 * sin(y / 12.0 * .pi)
                          + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0

        var longitudeDelta = 300.0 + x + 2.0 * y + 0.1 * x * x
            + 0.1 * x * y + 0.1 * sqrt(abs(x))
        longitudeDelta += (20.0 * sin(6.0 * x * .pi)
                           + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        longitudeDelta += (20.0 * sin(x * .pi)
                           + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        longitudeDelta += (150.0 * sin(x / 12.0 * .pi)
                           + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0

        let radians = latitude / 180.0 * .pi
        let sine = sin(radians)
        let magic = 1 - eccentricitySquared * sine * sine
        let squareRoot = sqrt(magic)
        let latitudeDegrees = latitudeDelta * 180.0
            / ((semiMajorAxis * (1 - eccentricitySquared))
               / (magic * squareRoot) * .pi)
        let longitudeDegrees = longitudeDelta * 180.0
            / (semiMajorAxis / squareRoot * cos(radians) * .pi)
        return CoordinateValue(latitude: latitudeDegrees, longitude: longitudeDegrees)
    }
}

public enum MapCoordinatePresentation {
    public static func targetSystem(
        mapType: String,
        customSourceSystem: CoordinateReferenceSystem?,
        nativeSystem: CoordinateReferenceSystem = .wgs84
    ) -> CoordinateReferenceSystem {
        if mapType.hasPrefix("custom:") {
            return customSourceSystem == .gcj02 ? .gcj02 : .wgs84
        }
        if MapTilerStyle.isTiled(mapType) { return .wgs84 }
        return nativeSystem == .gcj02 ? .gcj02 : .wgs84
    }

    public static func display(
        _ canonical: CoordinateValue,
        targetSystem: CoordinateReferenceSystem
    ) -> CoordinateValue {
        guard targetSystem == .gcj02 else { return canonical }
        return CoordinateTransform.wgs84ToGcj02(
            latitude: canonical.latitude, longitude: canonical.longitude)
    }

    public static func canonical(
        _ displayed: CoordinateValue,
        sourceSystem: CoordinateReferenceSystem
    ) -> CoordinateValue {
        guard sourceSystem == .gcj02 else { return displayed }
        return CoordinateTransform.gcj02ToWgs84(
            latitude: displayed.latitude, longitude: displayed.longitude)
    }
}

public struct MapLocationObservation: Equatable, Sendable {
    public let coordinate: CoordinateValue
    public let timestamp: Date
    public let horizontalAccuracy: Double

    public init(latitude: Double, longitude: Double, timestamp: Date,
                horizontalAccuracy: Double) {
        coordinate = CoordinateValue(latitude: latitude, longitude: longitude)
        self.timestamp = timestamp
        self.horizontalAccuracy = horizontalAccuracy
    }
}

public struct NativeMapCoordinateCalibration: Sendable {
    public static let maximumObservationAge: TimeInterval = 120
    public static let maximumPairTimeDifference: TimeInterval = 3
    public private(set) var confirmedSystem: CoordinateReferenceSystem?
    public private(set) var diagnostic = "awaitingPair"
    public private(set) var rawResidualMeters: Double?
    public private(set) var transformedResidualMeters: Double?
    private var candidate: CoordinateReferenceSystem?
    private var lastTimestamp: Date?
    private var count = 0

    public init() {}

    @discardableResult public mutating func observe(
        canonical: MapLocationObservation, native: MapLocationObservation,
        now: Date
    ) -> CoordinateReferenceSystem? {
        let timeDifference = abs(canonical.timestamp.timeIntervalSince(native.timestamp))
        let observations = [canonical, native]
        rawResidualMeters = nil
        transformedResidualMeters = nil
        guard timeDifference <= Self.maximumPairTimeDifference else {
            diagnostic = "differentMeasurementTimes"; return nil
        }
        guard observations.allSatisfy({
                  GeoMath.isValid(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                      && $0.horizontalAccuracy.isFinite && $0.horizontalAccuracy >= 0
                      && $0.horizontalAccuracy <= 25
              }) else { diagnostic = "invalidOrInaccurate"; return nil }
        guard observations.allSatisfy({ now.timeIntervalSince($0.timestamp) >= -1
            && now.timeIntervalSince($0.timestamp) <= Self.maximumObservationAge }) else {
            diagnostic = "stalePair"; return nil
        }
        let wgs = canonical.coordinate
        let gcj = CoordinateTransform.wgs84ToGcj02(latitude: wgs.latitude, longitude: wgs.longitude)
        let separation = distance(wgs, gcj)
        guard separation >= 100 else { diagnostic = "indistinguishableFrames"; return nil }
        let rawResidual = distance(wgs, native.coordinate)
        let shiftedResidual = distance(gcj, native.coordinate)
        rawResidualMeters = rawResidual
        transformedResidualMeters = shiftedResidual
        let winner: CoordinateReferenceSystem = rawResidual <= shiftedResidual ? .wgs84 : .gcj02
        let best = min(rawResidual, shiftedResidual)
        let other = max(rawResidual, shiftedResidual)
        guard best <= max(12, canonical.horizontalAccuracy + native.horizontalAccuracy),
              other - best >= 100, other >= max(1, best) * 3 else {
            diagnostic = "ambiguousResiduals"; return nil
        }
        let timestamp = min(canonical.timestamp, native.timestamp)
        if let lastTimestamp, timestamp <= lastTimestamp { diagnostic = "replayedPair"; return nil }
        if candidate != winner || lastTimestamp.map({ timestamp.timeIntervalSince($0) > 180 }) == true {
            candidate = winner
            count = 0
        }
        lastTimestamp = timestamp
        count += 1
        let strongPair = best <= 5 && separation >= 150
            && max(canonical.horizontalAccuracy, native.horizontalAccuracy) <= 10
        guard count >= 2 || strongPair else { diagnostic = "awaitingAgreement"; return nil }
        diagnostic = "confirmed:\(winner.rawValue)"
        guard confirmedSystem != winner else { return nil }
        confirmedSystem = winner
        return winner
    }

    private func distance(_ a: CoordinateValue, _ b: CoordinateValue) -> Double {
        GeoMath.distanceMeters(from: (a.latitude, a.longitude), to: (b.latitude, b.longitude))
    }
}

public struct TimedCoordinateObservation: Equatable, Sendable {
    public let coordinate: CoordinateValue
    public let timestamp: Date

    public init(latitude: Double, longitude: Double, timestamp: Date) {
        coordinate = CoordinateValue(latitude: latitude, longitude: longitude)
        self.timestamp = timestamp
    }
}

public struct CoordinateSystemDiagnosis: Equatable, Sendable {
    public struct Score: Equatable, Sendable {
        public let system: CoordinateReferenceSystem
        public let medianDistanceMeters: Double
    }

    public let recommendation: CoordinateReferenceSystem?
    public let matchedSampleCount: Int
    public let scores: [Score]

    public var isConclusive: Bool { recommendation != nil }
}

public enum CoordinateSystemDiagnoser {
    public static func diagnose(
        candidates: [TimedCoordinateObservation],
        references: [TimedCoordinateObservation],
        sampleLimit: Int = 160,
        maximumTimeDifference: TimeInterval = 30 * 60
    ) -> CoordinateSystemDiagnosis {
        guard !candidates.isEmpty, !references.isEmpty else {
            return CoordinateSystemDiagnosis(recommendation: nil,
                                             matchedSampleCount: 0, scores: [])
        }
        let sortedReferences = references.sorted { $0.timestamp < $1.timestamp }
        let sampled = evenlySample(candidates, limit: sampleLimit)
        var wgsDistances: [Double] = []
        var gcjDistances: [Double] = []

        for observation in sampled {
            let raw = observation.coordinate
            let asWGS = raw
            let asGCJ = CoordinateTransform.gcj02ToWgs84(
                latitude: raw.latitude, longitude: raw.longitude)
            guard let wgsDistance = nearestDistance(
                to: asWGS, at: observation.timestamp, references: sortedReferences,
                maximumTimeDifference: maximumTimeDifference),
                  let gcjDistance = nearestDistance(
                    to: asGCJ, at: observation.timestamp, references: sortedReferences,
                    maximumTimeDifference: maximumTimeDifference) else { continue }
            wgsDistances.append(wgsDistance)
            gcjDistances.append(gcjDistance)
        }

        let matched = min(wgsDistances.count, gcjDistances.count)
        guard matched >= 5,
              let wgsMedian = median(wgsDistances),
              let gcjMedian = median(gcjDistances) else {
            return CoordinateSystemDiagnosis(recommendation: nil,
                                             matchedSampleCount: matched, scores: [])
        }
        let scores = [
            CoordinateSystemDiagnosis.Score(system: .wgs84,
                                            medianDistanceMeters: wgsMedian),
            CoordinateSystemDiagnosis.Score(system: .gcj02,
                                            medianDistanceMeters: gcjMedian)
        ].sorted { $0.medianDistanceMeters < $1.medianDistanceMeters }
        let best = scores[0]
        let runnerUp = scores[1]
        let improvement = runnerUp.medianDistanceMeters - best.medianDistanceMeters
        let ratio = runnerUp.medianDistanceMeters / max(best.medianDistanceMeters, 1)
        let conclusive = best.medianDistanceMeters <= 200
            && improvement >= 120 && ratio >= 1.5
        return CoordinateSystemDiagnosis(
            recommendation: conclusive ? best.system : nil,
            matchedSampleCount: matched,
            scores: scores)
    }

    private static func evenlySample(_ values: [TimedCoordinateObservation], limit: Int)
        -> [TimedCoordinateObservation] {
        guard limit > 0 else { return [] }
        guard values.count > limit else { return values }
        if limit == 1 { return [values[0]] }
        return (0..<limit).map { index in
            values[index * (values.count - 1) / (limit - 1)]
        }
    }

    private static func nearestDistance(
        to coordinate: CoordinateValue,
        at timestamp: Date,
        references: [TimedCoordinateObservation],
        maximumTimeDifference: TimeInterval
    ) -> Double? {
        let lowerTime = timestamp.addingTimeInterval(-maximumTimeDifference)
        let upperTime = timestamp.addingTimeInterval(maximumTimeDifference)
        var low = 0
        var high = references.count
        while low < high {
            let middle = (low + high) / 2
            if references[middle].timestamp < lowerTime { low = middle + 1 }
            else { high = middle }
        }
        var index = low
        var best = Double.infinity
        while index < references.count, references[index].timestamp <= upperTime {
            let reference = references[index].coordinate
            best = min(best, distanceMeters(from: coordinate, to: reference))
            index += 1
        }
        return best.isFinite ? best : nil
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private static func distanceMeters(from lhs: CoordinateValue,
                                       to rhs: CoordinateValue) -> Double {
        let earthRadius = 6_371_000.0
        let latitude1 = lhs.latitude * .pi / 180
        let latitude2 = rhs.latitude * .pi / 180
        let latitudeDelta = (rhs.latitude - lhs.latitude) * .pi / 180
        let longitudeDelta = (rhs.longitude - lhs.longitude) * .pi / 180
        let rawA = sin(latitudeDelta / 2) * sin(latitudeDelta / 2)
            + cos(latitude1) * cos(latitude2)
            * sin(longitudeDelta / 2) * sin(longitudeDelta / 2)
        let a = min(1, max(0, rawA))
        return earthRadius * 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
    }
}
