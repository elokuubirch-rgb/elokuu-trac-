import Foundation

enum AMapDrivingTraceError: Error, Equatable {
    case missingAPIKey
    case unsupportedActivity
    case insufficientPoints
    case tooManyPoints
    case invalidPoint
    case invalidResponse
    case httpStatus(Int)
    case api(code: Int, message: String)
}

protocol AMapTraceHTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

private struct URLSessionAMapTraceHTTPClient: AMapTraceHTTPClient {
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AMapDrivingTraceError.invalidResponse
        }
        return (data, http)
    }
}

/// High-trust boundary for AMap's driving-only trace correction API.
/// Input and output of this app-facing interface are always canonical WGS-84.
struct AMapDrivingTraceProvider: MeasuredTraceGeometryProvider {
    private struct RequestPoint: Encodable {
        let x: Double
        let y: Double
        let ag: Double
        let tm: Int
        let sp: Double
    }

    private struct Response: Decodable {
        struct Payload: Decodable {
            struct Point: Decodable { let x: Double; let y: Double }
            let distance: Double?
            let points: [Point]
        }
        let data: Payload?
        let errcode: Int
        let errdetail: String?
        let errmsg: String?
    }

    private let apiKey: String
    private let httpClient: any AMapTraceHTTPClient

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        httpClient = URLSessionAMapTraceHTTPClient(session: session)
    }

    init(apiKey: String, httpClient: any AMapTraceHTTPClient) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.httpClient = httpClient
    }

    func roadGeometry(for points: [TrajectoryPoint], activityType: String?) async throws
        -> [RoadGeometryCoordinate] {
        guard !apiKey.isEmpty else { throw AMapDrivingTraceError.missingAPIKey }
        guard isDriving(activityType: activityType, points: points) else {
            throw AMapDrivingTraceError.unsupportedActivity
        }
        guard points.count >= 2 else { throw AMapDrivingTraceError.insufficientPoints }
        guard points.count <= 500 else { throw AMapDrivingTraceError.tooManyPoints }
        let ordered = points.sorted { $0.timestamp < $1.timestamp }
        guard ordered.allSatisfy({
            GeoMath.isValid(latitude: $0.latitude, longitude: $0.longitude)
                && $0.timestamp.timeIntervalSince1970.isFinite
        }) else { throw AMapDrivingTraceError.invalidPoint }

        var components = URLComponents(
            string: "https://restapi.amap.com/v4/grasproad/driving")!
        components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components.url else { throw AMapDrivingTraceError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = try JSONEncoder().encode(requestPoints(ordered))

        let (data, http) = try await httpClient.data(for: request)
        guard (200..<300).contains(http.statusCode) else {
            throw AMapDrivingTraceError.httpStatus(http.statusCode)
        }
        let decoded: Response
        do { decoded = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw AMapDrivingTraceError.invalidResponse }
        guard decoded.errcode == 0 else {
            throw AMapDrivingTraceError.api(
                code: decoded.errcode,
                message: decoded.errdetail ?? decoded.errmsg ?? "Unknown AMap error")
        }
        guard let corrected = decoded.data?.points, corrected.count >= 2 else {
            throw AMapDrivingTraceError.invalidResponse
        }
        return corrected.map { point in
            let wgs = CoordinateTransform.gcj02ToWgs84(
                latitude: point.y, longitude: point.x)
            return RoadGeometryCoordinate(
                latitude: wgs.latitude, longitude: wgs.longitude)
        }
    }

    func roadGeometry(between start: RoadGeometryCoordinate,
                      and end: RoadGeometryCoordinate,
                      activityType: String?) async throws
        -> [RoadGeometryCoordinate] {
        throw AMapDrivingTraceError.insufficientPoints
    }

    private func requestPoints(_ points: [TrajectoryPoint]) -> [RequestPoint] {
        let firstTime = points[0].timestamp.timeIntervalSince1970
        return points.enumerated().map { index, point in
            let gcj = CoordinateTransform.wgs84ToGcj02(
                latitude: point.latitude, longitude: point.longitude)
            return RequestPoint(
                x: rounded(gcj.longitude), y: rounded(gcj.latitude),
                ag: direction(for: index, points: points),
                tm: index == 0 ? Int(firstTime.rounded())
                    : Int(point.timestamp.timeIntervalSince(points[0].timestamp).rounded()),
                sp: max(0, (point.speed ?? derivedSpeed(for: index, points: points)) * 3.6))
        }
    }

    private func isDriving(activityType: String?, points: [TrajectoryPoint]) -> Bool {
        if let value = activityType?.lowercased(),
           value.contains("drive") || value.contains("automotive")
            || value.contains("vehicle") || value.contains("car") {
            return true
        }
        let speeds = points.compactMap(\.speed).filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !speeds.isEmpty else { return false }
        return speeds[speeds.count / 2] >= 8
    }

    private func direction(for index: Int, points: [TrajectoryPoint]) -> Double {
        if let course = points[index].course, course.isFinite,
           course >= 0, course < 360 { return course }
        let start: TrajectoryPoint
        let end: TrajectoryPoint
        if index + 1 < points.count { start = points[index]; end = points[index + 1] }
        else { start = points[index - 1]; end = points[index] }
        let lat1 = start.latitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let delta = (end.longitude - start.longitude) * .pi / 180
        let y = sin(delta) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(delta)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    private func derivedSpeed(for index: Int, points: [TrajectoryPoint]) -> Double {
        guard index > 0 else { return 0 }
        let elapsed = points[index].timestamp.timeIntervalSince(points[index - 1].timestamp)
        guard elapsed > 0 else { return 0 }
        return GeoMath.distanceMeters(
            from: (points[index - 1].latitude, points[index - 1].longitude),
            to: (points[index].latitude, points[index].longitude)) / elapsed
    }

    private func rounded(_ value: Double) -> Double {
        (value * 1_000_000).rounded() / 1_000_000
    }
}
