import Foundation

public enum LocationCaptureRoutingPolicy {
    public static func shouldProcessTrack(source: LocationSampleSource,
                                          lastStandardReceivedAt: Date?, now: Date) -> Bool {
        guard source != .standard, let lastStandardReceivedAt else { return true }
        let age = now.timeIntervalSince(lastStandardReceivedAt)
        return !age.isFinite || age < 0 || age > 60
    }
}
