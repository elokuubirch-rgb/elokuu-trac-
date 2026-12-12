import Foundation

public enum PhotoMarkerLogic {
    public static let photoZoom = 13.0
    public static let hysteresis = 0.3
    public static let countLabelThreshold = 50

    public static func zoomLevel(longitudeSpan: Double, viewWidth: Double) -> Double {
        guard longitudeSpan > 0, viewWidth > 0 else { return 0 }
        return log2(360 * viewWidth / (256 * longitudeSpan))
    }

    public static func showsPhoto(zoom: Double, currentlyPhoto: Bool) -> Bool {
        currentlyPhoto ? zoom >= photoZoom - hysteresis : zoom >= photoZoom + hysteresis
    }

    public static func dotDiameter(count: Int) -> Double {
        let t = min(max(log10(Double(max(count, 1))) / 4, 0), 1)
        return 8 + 14 * t
    }

    public static func dotBucket(count: Int) -> Int {
        Int(dotDiameter(count: count).rounded())
    }

    public static func photoDiameter(count: Int) -> Double {
        let t = min(max(log10(Double(max(count, 1))) / 3, 0), 1)
        return 40 + 12 * t
    }

    public static func showsDotCount(count: Int) -> Bool {
        count >= countLabelThreshold
    }

    public static func showsBadge(count: Int) -> Bool {
        count > 1
    }
}
