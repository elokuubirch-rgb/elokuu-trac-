import Foundation

public struct ConnectorGapKey: Hashable, Codable, Sendable {
    public let start: Int64
    public let end: Int64

    public init(start: Int64, end: Int64) {
        self.start = start
        self.end = end
    }

    public init(from: TimeInterval, to: TimeInterval) {
        self.init(start: Int64(from.rounded()), end: Int64(to.rounded()))
    }
}

public struct HiddenConnectorList: Equatable, Codable, Sendable {
    public static let limit = 500

    public private(set) var keys: [ConnectorGapKey] = []

    public init() {}

    public var isEmpty: Bool { keys.isEmpty }

    public func contains(_ key: ConnectorGapKey) -> Bool { keys.contains(key) }

    public var set: Set<ConnectorGapKey> { Set(keys) }

    public mutating func hide(_ key: ConnectorGapKey) {
        guard !keys.contains(key) else { return }
        keys.append(key)
        if keys.count > Self.limit { keys.removeFirst(keys.count - Self.limit) }
    }

    public mutating func removeAll() { keys.removeAll() }
}

public enum ConnectorGapFilter {
    public static func visible<T>(_ items: [T], hidden: Set<ConnectorGapKey>, enabled: Bool,
                                  key: (T) -> ConnectorGapKey) -> [T] {
        guard enabled else { return [] }
        guard !hidden.isEmpty else { return items }
        return items.filter { !hidden.contains(key($0)) }
    }

    public static func splits(_ solid: Set<ConnectorGapKey>, from: TimeInterval, to: TimeInterval) -> Bool {
        !solid.isEmpty && solid.contains(ConnectorGapKey(from: from, to: to))
    }
}
