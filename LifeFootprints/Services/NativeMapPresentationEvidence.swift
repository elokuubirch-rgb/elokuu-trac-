import Foundation

/// Coordinate-free warm-start evidence. A map rebuild is not a change in the
/// provider's coordinate frame. New observation pairs still revalidate it and
/// can replace it; this cache never claims a fresh current location.
enum NativeMapPresentationEvidence {
    static let key = "nativeMapPresentationEvidenceV1"
    static let maximumAge: TimeInterval = 7 * 24 * 3600
    static var context: String {
        "\(ProcessInfo.processInfo.operatingSystemVersionString)|\(Locale.current.region?.identifier ?? "")"
    }

    static func restoredSystem(defaults: UserDefaults = .standard, now: Date = Date(),
                               context: String = Self.context) -> CoordinateReferenceSystem? {
        if let record = defaults.dictionary(forKey: key) {
            guard record["schema"] as? Int == 1,
                  record["algorithm"] as? Int == CoordinateTransform.algorithmVersion,
                  record["context"] as? String == context,
                  let timestamp = record["confirmedAt"] as? Double,
                  validAge(timestamp, now: now, maximum: maximumAge),
                  let raw = record["system"] as? String else { return nil }
            return knownSystem(raw)
        }
        // Upgrade from 20: its paired confirmation was recorded but ignored by
        // new map instances. Use only recent evidence, without extending its age.
        guard let raw = defaults.string(forKey: "nativeMapConfirmedCoordinateSystem"),
              let timestamp = defaults.object(forKey: "nativeMapCoordinateCalibrationAt") as? Double,
              validAge(timestamp, now: now, maximum: 24 * 3600) else { return nil }
        return knownSystem(raw)
    }

    static func record(_ system: CoordinateReferenceSystem, defaults: UserDefaults = .standard,
                       now: Date = Date(), context: String = Self.context) {
        guard knownSystem(system.rawValue) != nil else { return }
        defaults.set(["schema": 1, "algorithm": CoordinateTransform.algorithmVersion,
                      "system": system.rawValue, "confirmedAt": now.timeIntervalSince1970,
                      "context": context], forKey: key)
        defaults.set(system.rawValue, forKey: "nativeMapConfirmedCoordinateSystem")
        defaults.set(now.timeIntervalSince1970, forKey: "nativeMapCoordinateCalibrationAt")
    }

    private static func knownSystem(_ raw: String) -> CoordinateReferenceSystem? {
        guard let value = CoordinateReferenceSystem(rawValue: raw), value != .unknown else { return nil }
        return value
    }

    private static func validAge(_ timestamp: Double, now: Date, maximum: TimeInterval) -> Bool {
        let age = now.timeIntervalSince1970 - timestamp
        return timestamp.isFinite && age >= -1 && age <= maximum
    }
}
