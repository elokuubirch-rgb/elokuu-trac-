import Foundation

/// Read-only replay of materialized journal drafts through the shipping rules.
/// Output contains times and counts, never point IDs or coordinates.
@main
struct InspectTodayActivity {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let drafts = try JSONDecoder().decode([FootprintDraft].self,
            from: Data(contentsOf: directory.appendingPathComponent("drafts.json")))
        let samples = drafts.map { p in
            TrajectorySample(id: TrajectorySampleIdentity.footprint(source: p.source,
                latitude: p.latitude, longitude: p.longitude, timestamp: p.timestamp),
                source: .coreLocation, sourceIdentifier: p.source,
                sessionID: p.sessionID, segmentID: p.segmentID,
                latitude: p.latitude, longitude: p.longitude, timestamp: p.timestamp,
                altitude: p.altitude, horizontalAccuracy: p.horizontalAccuracy,
                speed: p.speed, course: p.course)
        }
        let trajectories = TrajectoryBuilder.build(samples: samples)
        let plan = RecordedActivityPlanner.plan(trajectories: trajectories)
        let segments = trajectories.flatMap(\.segments)
        let byID = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        func time(_ date: Date) -> String { formatter.string(from: date) }
        let activities: [[String: Any]] = plan.activities.enumerated().map { index, item in
            let memberSegments = item.segmentIDs.compactMap { byID[$0] }
            return ["number": index + 1, "start": time(item.startTime), "end": time(item.endTime),
                    "segments": memberSegments.count,
                    "points": memberSegments.reduce(0) { $0 + $1.points.count },
                    "inferredMode": item.activityType ?? "unknown"]
        }
        let boundaries: [[String: Any]] = plan.boundaryDecisions.compactMap { item in
            guard let from = byID[item.fromSegmentID], let to = byID[item.toSegmentID] else { return nil }
            return ["from": time(from.endTime), "to": time(to.startTime),
                    "gapSeconds": item.elapsed, "displacementMeters": item.distanceMeters,
                    "continuesActivity": item.continuesActivity, "reason": item.reason.rawValue]
        }
        let bridges: [[String: Any]] = plan.roadBridges.map {
            ["from": time($0.startTime), "to": time($0.endTime),
             "gapSeconds": $0.endTime.timeIntervalSince($0.startTime),
             "inferredMode": $0.activityType ?? "unknown"]
        }
        var output: [String: Any] = ["materializedGPSPoints": drafts.count,
            "isolatedEventPoints": drafts.filter { $0.sessionID?.hasPrefix("event:") == true }.count,
            "sourceSessions": trajectories.count, "segments": segments.count,
            "recordedLineSegments": segments.filter { $0.points.count >= 2 }.count,
            "activities": activities, "boundaries": boundaries, "roadBridgeCandidates": bridges,
            "rules": ["movingPauseSeconds": 600, "nearbyPauseSeconds": 1800,
                      "nearbyMeters": 50, "recordedLineGapSeconds": 30, "roadBridgeGapSeconds": 90],
            "scope": "Today's materialized GPS journal drafts; not a full SwiftData/HealthKit export",
            "roadBridgeCandidatesAreNotRecordedRoutes": true]
        // Compare only derived road-cache entries that refer to today's replay.
        let cacheURL = directory.appendingPathComponent("road.plist")
        if let data = try? Data(contentsOf: cacheURL),
           let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let cached = value["segments"] as? [String: Any] {
            let eligible = Set(segments.map(\.id)).union(plan.roadBridges.map(\.id))
            let current = Set(cached.keys).intersection(eligible)
            let candidateIDs = Set(plan.roadBridges.map(\.id))
            output["roadCache"] = ["entries": cached.count, "currentTodayEntries": current.count,
                "currentTodayBridges": current.intersection(candidateIDs).count,
                "otherOrStaleEntries": Set(cached.keys).subtracting(eligible).count,
                "schemaVersion": value["schemaVersion"] ?? -1,
                "generatedAt": (value["createdAt"] as? Date).map { $0.timeIntervalSince1970 } ?? 0,
                "algorithmVersion": value["algorithmVersion"] ?? -1,
                "dataRevision": value["dataRevision"] ?? -1]
        }
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}
