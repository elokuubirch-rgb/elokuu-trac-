import Foundation
import SwiftData

enum FootprintExportService {
    static let pageSize = 2_000

    static func exportCSV(from container: ModelContainer,
                          directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let url = directory.appendingPathComponent("Trace-trajectories-\(UUID().uuidString).csv")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try write("record_type,latitude,longitude,coordinate_system,time_utc,source,trajectory_id,session_id,segment_id,workout_id,route_id,segment_index,point_index,altitude,horizontal_accuracy,vertical_accuracy,speed,course,source_coordinate_system,raw_latitude,raw_longitude,coordinate_transform_version,capture_id,received_at_utc,capture_channel,observed_speed,processing_version,processing_confidence\n", to: handle)
            try exportFootprints(from: container, to: handle, formatter: formatter)
            try exportWorkoutRoutes(from: container, to: handle, formatter: formatter)
            try handle.synchronize()
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func exportFootprints(from container: ModelContainer,
                                         to handle: FileHandle,
                                         formatter: ISO8601DateFormatter) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let request = FetchDescriptor<FootprintPoint>(sortBy: [
            SortDescriptor(\.timestamp), SortDescriptor(\.latitude),
            SortDescriptor(\.longitude), SortDescriptor(\.sourceRaw)
        ])
        try context.enumerate(request, batchSize: pageSize) { point in
            try Task.checkCancellation()
            try autoreleasepool {
                try row([
                    "footprint", number(point.latitude), number(point.longitude), "wgs84",
                    formatter.string(from: point.timestamp), point.sourceRaw, point.trajectoryID ?? "",
                    point.sessionID ?? "", point.segmentID ?? "", "", "", "", "",
                    point.altitude.map(number) ?? "",
                    point.horizontalAccuracy.map(number) ?? "",
                    point.verticalAccuracy.map(number) ?? "",
                    point.speed.map(number) ?? "", point.course.map(number) ?? "",
                    point.sourceCoordinateSystem.rawValue,
                    number(point.originalLatitude), number(point.originalLongitude),
                    point.coordinateTransformVersion.map(String.init) ?? "",
                    point.captureID ?? "", point.receivedAt.map { formatter.string(from: $0) } ?? "",
                    point.captureChannelRaw ?? "", point.observedSpeed.map(number) ?? "",
                    point.processingVersion ?? "", point.processingConfidence.map(number) ?? ""
                ], to: handle)
            }
        }
    }

    private static func exportWorkoutRoutes(from container: ModelContainer,
                                            to handle: FileHandle,
                                            formatter: ISO8601DateFormatter) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try DatabaseHeavyWorkGate.withExclusiveAccess("FootprintExport.workoutRoutes") {
            let infos = WorkoutRouteStore.trackInfos(in: context).sorted {
                ($0.startTime, $0.routeID) < ($1.startTime, $1.routeID)
            }
            let trackedRoutes = Set(infos.map(\.routeID))
            let request = FetchDescriptor<WorkoutRoutePoint>(sortBy: [
                SortDescriptor(\.timestamp), SortDescriptor(\.workoutID),
                SortDescriptor(\.latitude), SortDescriptor(\.longitude)
            ])
            try context.enumerate(request, batchSize: pageSize) { point in
                try Task.checkCancellation()
                if let routeID = point.routeID, trackedRoutes.contains(routeID) { return }
                try autoreleasepool {
                    try workoutRouteRow(
                        workoutID: point.workoutID, routeID: point.routeID,
                        value: WorkoutRouteStore.value(from: point),
                        sourceIdentifier: point.sourceIdentifier, formatter: formatter, to: handle)
                }
            }
            for info in infos {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let track = WorkoutRouteStore.track(routeID: info.routeID, in: context),
                          let points = WorkoutRouteStore.decode(track) else {
                        throw CocoaError(.coderReadCorrupt)
                    }
                    let source = try WorkoutRouteStore.routeSourceIdentifier(info.routeID, in: context)
                    for value in WorkoutRouteStore.chronological(points) {
                        try workoutRouteRow(
                            workoutID: info.workoutID, routeID: info.routeID, value: value,
                            sourceIdentifier: source, formatter: formatter, to: handle)
                    }
                }
            }
        }
    }

    private static func workoutRouteRow(workoutID: String, routeID: String?, value: RoutePointValue,
                                        sourceIdentifier: String?, formatter: ISO8601DateFormatter,
                                        to handle: FileHandle) throws {
        try row([
            "workout_route", number(value.latitude), number(value.longitude), "wgs84",
            formatter.string(from: value.timestamp), sourceIdentifier ?? "health",
            "", "", "",
            workoutID, routeID ?? "",
            value.segmentIndex.map(String.init) ?? "",
            value.pointIndex.map(String.init) ?? "", number(value.altitude),
            value.horizontalAccuracy.map(number) ?? "",
            value.verticalAccuracy.map(number) ?? "",
            value.speed.map(number) ?? "", value.course.map(number) ?? "",
            "wgs84", number(value.latitude), number(value.longitude), "",
            "", "", "", "", "", ""
        ], to: handle)
    }

    private static func row(_ columns: [String], to handle: FileHandle) throws {
        try write(columns.map(quoted).joined(separator: ",") + "\n", to: handle)
    }

    private static func quoted(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func write(_ string: String, to handle: FileHandle) throws {
        try handle.write(contentsOf: Data(string.utf8))
    }

    private static func number(_ value: Double) -> String { String(value) }

}
