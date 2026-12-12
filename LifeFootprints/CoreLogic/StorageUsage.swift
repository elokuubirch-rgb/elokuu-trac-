import Foundation

public struct StorageUsageItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let bytes: Int64
    public let limit: Int64?

    public init(id: String, bytes: Int64, limit: Int64? = nil) {
        self.id = id
        self.bytes = bytes
        self.limit = limit
    }

    public var fraction: Double? {
        guard let limit, limit > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(limit)))
    }
}

public enum StorageWarning: Equatable, Sendable {
    case none, journalNearlyFull, deviceNearlyFull
}

public enum StorageUsagePolicy {
    public static let journalLimit: Int64 = 512 * 1_024 * 1_024
    public static let journalWarningFraction = 0.6
    public static let deviceWarningBytes: Int64 = 1_024 * 1_024 * 1_024

    public static func warning(items: [StorageUsageItem], freeDeviceBytes: Int64?) -> StorageWarning {
        if let free = freeDeviceBytes, free >= 0, free < deviceWarningBytes { return .deviceNearlyFull }
        if items.contains(where: { ($0.fraction ?? 0) >= journalWarningFraction }) { return .journalNearlyFull }
        return .none
    }
}
