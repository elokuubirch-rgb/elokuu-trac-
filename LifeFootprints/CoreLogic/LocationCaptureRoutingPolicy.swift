import Foundation

/// Wake callbacks are evidence, not a reason to interrupt an already healthy standard
/// stream. Receipt time (not an often-delayed visit event time) measures stream freshness.
public enum LocationCaptureRoutingPolicy {
    public static func shouldProcessTrack(source: LocationSampleSource,
                                          lastStandardReceivedAt: Date?, now: Date) -> Bool {
        guard source != .standard, let lastStandardReceivedAt else { return true }
        let age = now.timeIntervalSince(lastStandardReceivedAt)
        return !age.isFinite || age < 0 || age > 60
    }
}
