import Foundation

public enum UndergroundMovementEvidence {
    public static let maximumAccuracy: Double = 6_000
    public static let distanceMargin: Double = 500

    public static func isMovement(latitude: Double, longitude: Double, accuracy: Double,
                                  goodAccuracyLimit: Double,
                                  lastGoodLatitude: Double?, lastGoodLongitude: Double?) -> Bool {
        guard let lastGoodLatitude, let lastGoodLongitude,
              accuracy.isFinite, accuracy > goodAccuracyLimit, accuracy <= maximumAccuracy,
              GeoMath.isValid(latitude: latitude, longitude: longitude) else { return false }
        let distance = GeoMath.distanceMeters(from: (lastGoodLatitude, lastGoodLongitude),
                                              to: (latitude, longitude))
        return distance > accuracy + distanceMargin
    }
}
