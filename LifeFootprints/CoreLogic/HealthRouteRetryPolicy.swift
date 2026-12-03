import Foundation

public enum HealthRouteRetryPolicy {
    public static let initialDelay: TimeInterval = 5 * 60
    public static let maximumDelay: TimeInterval = 24 * 60 * 60
    public static let noRouteAttemptThreshold = 8
    public static let noRouteGracePeriod: TimeInterval = 7 * 24 * 60 * 60

    public static func delay(afterAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        let exponent = min(attempt - 1, 16)
        return min(maximumDelay, initialDelay * pow(2, Double(exponent)))
    }

    public static func shouldRetry(stateRaw: String?, retryCount: Int?,
                                   lastCheckedAt: Date?, now: Date = Date()) -> Bool {
        let state = stateRaw ?? "unknown"
        guard state == "unknown" || state == "pending" || state == "failed" else {
            return false
        }
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= delay(afterAttempt: retryCount ?? 0)
    }

    public static func stateAfterEmptyResult(retryCount: Int, workoutEnd: Date,
                                             now: Date = Date()) -> String {
        if retryCount >= noRouteAttemptThreshold,
           now.timeIntervalSince(workoutEnd) >= noRouteGracePeriod {
            return "noRoute"
        }
        return "pending"
    }
}
