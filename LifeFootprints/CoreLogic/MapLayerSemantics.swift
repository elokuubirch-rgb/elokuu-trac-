import Foundation

public enum MapLayerSemantics {
    public static func isIsolatedRecordingEvent(_ snapshot: FootprintSnapshot) -> Bool {
        guard snapshot.source == FootprintSource.gps.rawValue,
              let session = snapshot.sessionID, session.hasPrefix("event:") else { return false }
        let isolated = session + ":isolated"
        if snapshot.trajectoryID == session, snapshot.segmentID == isolated { return true }
        let trajectory = TrajectorySource.coreLocation.rawValue + ":" + session
        let segment = trajectory + ":" + isolated
        guard snapshot.trajectoryID == trajectory, let actual = snapshot.segmentID else { return false }
        if actual == segment { return true }
        let prefix = segment + ":visible:"
        return actual.hasPrefix(prefix) && Int(actual.dropFirst(prefix.count)).map { $0 >= 0 } == true
    }

    public static func isAutoTrajectory(_ snapshot: FootprintSnapshot,
                                        workoutSourceVisible: Bool = true) -> Bool {
        let isAutoSource = snapshot.source == FootprintSource.gps.rawValue
            || (snapshot.source == FootprintSource.csv.rawValue
                && snapshot.trajectoryID != nil)
        guard isAutoSource, !isIsolatedRecordingEvent(snapshot) else { return false }
        if !snapshot.isSuppressedDuplicate { return true }
        return !workoutSourceVisible
            && snapshot.suppressedBySource == TrajectorySource.healthWorkout.rawValue
    }

    public static func autoTrajectory(_ snapshots: [FootprintSnapshot],
                                      workoutSourceVisible: Bool = true) -> [FootprintSnapshot] {
        snapshots.filter {
            isAutoTrajectory($0, workoutSourceVisible: workoutSourceVisible)
        }
    }

    public static func isWorkoutTrajectory(_ snapshot: FootprintSnapshot,
                                           autoSourceVisible: Bool = true) -> Bool {
        guard snapshot.source == FootprintSource.health.rawValue else { return false }
        if !snapshot.isSuppressedDuplicate { return true }
        return !autoSourceVisible
            && (snapshot.suppressedBySource == TrajectorySource.coreLocation.rawValue
                || snapshot.suppressedBySource == TrajectorySource.imported.rawValue)
    }

    public static func workoutTrajectory(_ snapshots: [FootprintSnapshot],
                                         autoSourceVisible: Bool = true) -> [FootprintSnapshot] {
        snapshots.filter {
            isWorkoutTrajectory($0, autoSourceVisible: autoSourceVisible)
        }
    }

    public static func isFootprintDot(_ snapshot: FootprintSnapshot,
                                      workoutSourceVisible: Bool = true) -> Bool {
        guard snapshot.source != FootprintSource.photo.rawValue,
              snapshot.source != FootprintSource.health.rawValue else { return false }
        if !snapshot.isSuppressedDuplicate { return true }
        return !workoutSourceVisible
            && snapshot.suppressedBySource == TrajectorySource.healthWorkout.rawValue
    }

    public static func footprintDots(_ snapshots: [FootprintSnapshot],
                                     workoutSourceVisible: Bool = true) -> [FootprintSnapshot] {
        snapshots.filter {
            isFootprintDot($0, workoutSourceVisible: workoutSourceVisible)
        }
    }

    public static func crossesTrajectoryBoundary(_ previous: FootprintSnapshot,
                                                  _ current: FootprintSnapshot) -> Bool {
        let hasBoundary = previous.trajectoryID != nil || current.trajectoryID != nil
            || previous.sessionID != nil || current.sessionID != nil
            || previous.segmentID != nil || current.segmentID != nil
        guard hasBoundary else { return false }
        return previous.trajectoryID != current.trajectoryID ||
            previous.sessionID != current.sessionID ||
            previous.segmentID != current.segmentID
    }

    public static func hasExplicitTrajectoryBoundary(_ previous: FootprintSnapshot,
                                                     _ current: FootprintSnapshot) -> Bool {
        previous.trajectoryID != nil || current.trajectoryID != nil
            || previous.sessionID != nil || current.sessionID != nil
            || previous.segmentID != nil || current.segmentID != nil
    }
}
