import Foundation

/// Pilot-only provider composition. AMap receives a whole driving trace only
/// when the launch environment explicitly enables it; MapKit remains the
/// fallback for unsupported activities and all correction failures.
struct AMapRoadMatchingProvider: MeasuredTraceGeometryProvider,
    RoadGeometryCandidatesProvider {
    private let traceProvider: any MeasuredTraceGeometryProvider
    private let fallbackProvider: any RoadGeometryCandidatesProvider

    init(traceProvider: any MeasuredTraceGeometryProvider,
         fallbackProvider: any RoadGeometryCandidatesProvider) {
        self.traceProvider = traceProvider
        self.fallbackProvider = fallbackProvider
    }

    func roadGeometry(for points: [TrajectoryPoint], activityType: String?) async throws
        -> [RoadGeometryCoordinate] {
        try await traceProvider.roadGeometry(for: points, activityType: activityType)
    }

    func roadGeometry(between start: RoadGeometryCoordinate,
                      and end: RoadGeometryCoordinate,
                      activityType: String?) async throws
        -> [RoadGeometryCoordinate] {
        try await fallbackProvider.roadGeometry(
            between: start, and: end, activityType: activityType)
    }

    func roadGeometryCandidates(between start: RoadGeometryCoordinate,
                                and end: RoadGeometryCoordinate,
                                activityType: String?) async throws
        -> [[RoadGeometryCoordinate]] {
        try await fallbackProvider.roadGeometryCandidates(
            between: start, and: end, activityType: activityType)
    }
}

enum RoadMatchingProviderFactory {
    static let enabledEnvironmentKey = "AMAP_TRACE_CORRECTION_ENABLED"
    static let apiKeyEnvironmentKey = "AMAP_WEB_API_KEY"

    static func make(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> any RoadGeometryProvider {
        let fallback = MapKitRoadGeometryProvider()
        guard environment[enabledEnvironmentKey] == "1",
              let key = environment[apiKeyEnvironmentKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return fallback
        }
        return AMapRoadMatchingProvider(
            traceProvider: AMapDrivingTraceProvider(apiKey: key),
            fallbackProvider: fallback)
    }
}
