import XCTest
@testable import LifeFootprints

final class AMapDrivingTraceProviderTests: XCTestCase {
    func testDrivingTracePostsGCJ02MeasurementsAndReturnsCanonicalWGS84Geometry() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let points = [
            point(id: "a", latitude: 22.543096, longitude: 114.057865,
                  time: base, speed: 10, course: 90),
            point(id: "b", latitude: 22.543196, longitude: 114.058065,
                  time: base.addingTimeInterval(8), speed: 11, course: 92),
            point(id: "c", latitude: 22.543296, longitude: 114.058265,
                  time: base.addingTimeInterval(16), speed: 12, course: 94),
        ]
        let response = """
        {"errcode":0,"errmsg":"OK","data":{"distance":52.0,"points":[
          {"x":114.062979,"y":22.540379},
          {"x":114.063379,"y":22.540579}
        ]}}
        """.data(using: .utf8)!
        let client = AMapHTTPClientStub(data: response, statusCode: 200)
        let provider = AMapDrivingTraceProvider(
            apiKey: "test-key", httpClient: client)

        let geometry = try await provider.roadGeometry(
            for: points, activityType: "driving")

        let request = try XCTUnwrap(client.lastRequest)
        XCTAssertEqual(request.url?.host, "restapi.amap.com")
        XCTAssertEqual(request.url?.path, "/v4/grasproad/driving")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(request.url),
                                     resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "key" })?.value, "test-key")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"),
                       "application/json")
        let body = try XCTUnwrap(request.httpBody)
        let values = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values[0]["tm"] as? Int, 1_800_000_000)
        XCTAssertEqual(values[1]["tm"] as? Int, 8)
        XCTAssertEqual(try XCTUnwrap(values[0]["ag"] as? Double), 90, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(values[0]["sp"] as? Double), 36, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(values[0]["x"] as? Double),
                       114.062979, accuracy: 0.000_002)
        XCTAssertEqual(try XCTUnwrap(values[0]["y"] as? Double),
                       22.540379, accuracy: 0.000_002)
        XCTAssertEqual(geometry.count, 2)
        XCTAssertEqual(geometry[0].latitude, 22.543096, accuracy: 0.000_01)
        XCTAssertEqual(geometry[0].longitude, 114.057865, accuracy: 0.000_01)
    }

    func testMissingKeyStopsBeforeUploadingMeasurements() async {
        let client = AMapHTTPClientStub(data: Data(), statusCode: 200)
        let provider = AMapDrivingTraceProvider(apiKey: "  ", httpClient: client)
        let points = drivingPoints()

        do {
            _ = try await provider.roadGeometry(for: points, activityType: "driving")
            XCTFail("Expected a missing-key error")
        } catch {
            XCTAssertEqual(error as? AMapDrivingTraceError, .missingAPIKey)
        }
        XCTAssertNil(client.lastRequest)
    }

    func testWalkingTraceIsNotUploadedToDrivingCorrectionAPI() async {
        let client = AMapHTTPClientStub(data: Data(), statusCode: 200)
        let provider = AMapDrivingTraceProvider(
            apiKey: "test-key", httpClient: client)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let points = [
            point(id: "a", latitude: 22.543096, longitude: 114.057865,
                  time: base, speed: 1.2, course: 90),
            point(id: "b", latitude: 22.543106, longitude: 114.057875,
                  time: base.addingTimeInterval(8), speed: 1.4, course: 90),
        ]

        do {
            _ = try await provider.roadGeometry(for: points, activityType: "walking")
            XCTFail("Expected an unsupported-activity error")
        } catch {
            XCTAssertEqual(error as? AMapDrivingTraceError, .unsupportedActivity)
        }
        XCTAssertNil(client.lastRequest)
    }

    func testFactoryRequiresBothExplicitPilotOptInAndKey() {
        let disabled = RoadMatchingProviderFactory.make(environment: [
            RoadMatchingProviderFactory.apiKeyEnvironmentKey: "secret",
        ])
        let missingKey = RoadMatchingProviderFactory.make(environment: [
            RoadMatchingProviderFactory.enabledEnvironmentKey: "1",
        ])
        let enabled = RoadMatchingProviderFactory.make(environment: [
            RoadMatchingProviderFactory.enabledEnvironmentKey: "1",
            RoadMatchingProviderFactory.apiKeyEnvironmentKey: "secret",
        ])

        XCTAssertTrue(disabled is MapKitRoadGeometryProvider)
        XCTAssertTrue(missingKey is MapKitRoadGeometryProvider)
        XCTAssertTrue(enabled is AMapRoadMatchingProvider)
    }

    private func drivingPoints() -> [TrajectoryPoint] {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        return [
            point(id: "a", latitude: 22.543096, longitude: 114.057865,
                  time: base, speed: 10, course: 90),
            point(id: "b", latitude: 22.543196, longitude: 114.058065,
                  time: base.addingTimeInterval(8), speed: 11, course: 92),
        ]
    }

    private func point(id: String, latitude: Double, longitude: Double,
                       time: Date, speed: Double, course: Double) -> TrajectoryPoint {
        TrajectoryPoint(id: id, latitude: latitude, longitude: longitude,
                        timestamp: time, horizontalAccuracy: 5,
                        speed: speed, course: course, source: .coreLocation)
    }
}

private final class AMapHTTPClientStub: AMapTraceHTTPClient, @unchecked Sendable {
    private let data: Data
    private let statusCode: Int
    private(set) var lastRequest: URLRequest?

    init(data: Data, statusCode: Int) {
        self.data = data
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode,
                                       httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}
