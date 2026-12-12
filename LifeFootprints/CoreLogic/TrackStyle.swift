import Foundation

public enum TrackRenderMode: String, Codable, CaseIterable, Sendable {
    case dots, lines, heatmap, fog

    public var drawsDots: Bool { self == .dots || self == .lines }
    public var drawsLines: Bool { self == .lines }
    public var drawsCoverage: Bool { self == .heatmap || self == .fog }

    public var title: String {
        switch self {
        case .dots: "点阵"
        case .lines: "连线"
        case .heatmap: "热图"
        case .fog: "迷雾"
        }
    }
}

public struct TrackRGB: Codable, Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(hex: UInt32) {
        self.init(Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255,
                  Double(hex & 0xFF) / 255)
    }

    public func mixed(with other: TrackRGB, _ amount: Double) -> TrackRGB {
        TrackRGB(r + (other.r - r) * amount, g + (other.g - g) * amount, b + (other.b - b) * amount)
    }
}

public struct TrackColorPreset: Equatable, Sendable {
    public let id: String
    public let name: String
    public let historyStops: [TrackRGB]
    public let today: TrackRGB
    public let fog: TrackRGB

    public static let byModeID = "bymode"

    public var isByMode: Bool { id == Self.byModeID }
    public var hasGradient: Bool { historyStops.count > 1 && !isByMode }

    public var lineColor: TrackRGB {
        isByMode ? Self.lavender.lineColor : historyStops[historyStops.count / 2]
    }

    public func gradientColor(at fraction: Double) -> TrackRGB {
        guard historyStops.count > 1 else { return lineColor }
        let position = min(1, max(0, fraction.isFinite ? fraction : 0)) * Double(historyStops.count - 1)
        let lower = min(historyStops.count - 2, Int(position))
        return historyStops[lower].mixed(with: historyStops[lower + 1], position - Double(lower))
    }

    public var heatStops: [TrackRGB] {
        if isByMode { return Self.lavender.heatStops }
        guard historyStops.count == 1, let base = historyStops.first else { return historyStops }
        return [base.mixed(with: TrackRGB(0, 0, 0), 0.45), base,
                base.mixed(with: TrackRGB(1, 1, 1), 0.6)]
    }

    public static let lavender = TrackColorPreset(
        id: "lavender", name: "薰衣草",
        historyStops: [TrackRGB(0.53, 0.49, 0.91)],
        today: TrackRGB(0.98, 0.66, 0.15), fog: TrackRGB(0.16, 0.14, 0.30))
    public static let aurora = TrackColorPreset(
        id: "aurora", name: "极光",
        historyStops: [TrackRGB(hex: 0x8A6CFF), TrackRGB(hex: 0x3FC8FF), TrackRGB(hex: 0x45F0B5)],
        today: TrackRGB(hex: 0xFFC247), fog: TrackRGB(hex: 0x10203A))
    public static let persimmon = TrackColorPreset(
        id: "persimmon", name: "柿子橙",
        historyStops: [TrackRGB(hex: 0xE2622B)],
        today: TrackRGB(hex: 0xFFD23F), fog: TrackRGB(hex: 0x3A1A0E))
    public static let gold = TrackColorPreset(
        id: "gold", name: "黄金",
        historyStops: [TrackRGB(hex: 0xE8B923)],
        today: TrackRGB(hex: 0xFF6B3D), fog: TrackRGB(hex: 0x35290A))
    public static let glacier = TrackColorPreset(
        id: "glacier", name: "冰川蓝",
        historyStops: [TrackRGB(hex: 0x3FA7E8)],
        today: TrackRGB(hex: 0xFFB347), fog: TrackRGB(hex: 0x0C2438))
    public static let sakura = TrackColorPreset(
        id: "sakura", name: "樱花粉",
        historyStops: [TrackRGB(hex: 0xF07AA8)],
        today: TrackRGB(hex: 0xFFD166), fog: TrackRGB(hex: 0x3A1626))
    public static let forest = TrackColorPreset(
        id: "forest", name: "森林绿",
        historyStops: [TrackRGB(hex: 0x2FB56B)],
        today: TrackRGB(hex: 0xFFC145), fog: TrackRGB(hex: 0x0E2A1A))
    public static let ink = TrackColorPreset(
        id: "ink", name: "墨黑",
        historyStops: [TrackRGB(hex: 0x1C1C22)],
        today: TrackRGB(hex: 0xE5484D), fog: TrackRGB(hex: 0x000000))

    public static let byMode = TrackColorPreset(
        id: byModeID, name: "按出行方式",
        historyStops: TravelMode.allCases.map(\.color),
        today: TrackRGB(0.98, 0.66, 0.15), fog: TrackRGB(0.16, 0.14, 0.30))

    public static let all: [TrackColorPreset] = [
        lavender, aurora, persimmon, gold, glacier, sakura, forest, ink, byMode
    ]

    public static func preset(id: String) -> TrackColorPreset {
        all.first { $0.id == id } ?? lavender
    }
}

public struct TrackStyle: Codable, Equatable, Sendable {
    public static let defaultSize = 0.5
    public static let defaultOpacity = 0.5
    public static let storageKey = "trackStyle"

    public var mode: TrackRenderMode = .lines
    public var presetID: String = TrackColorPreset.lavender.id
    public private(set) var size = TrackStyle.defaultSize
    public private(set) var opacity = TrackStyle.defaultOpacity
    public var hiddenModes: Set<TravelMode> = []

    public init() {}

    public init(mode: TrackRenderMode, presetID: String, size: Double, opacity: Double,
                hiddenModes: Set<TravelMode> = []) {
        self.hiddenModes = hiddenModes
        self.mode = mode
        self.presetID = presetID
        self.size = Self.clamp(size)
        self.opacity = Self.clamp(opacity)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try c.decodeIfPresent(TrackRenderMode.self, forKey: .mode) ?? .lines,
            presetID: try c.decodeIfPresent(String.self, forKey: .presetID)
                ?? TrackColorPreset.lavender.id,
            size: try c.decodeIfPresent(Double.self, forKey: .size) ?? Self.defaultSize,
            opacity: try c.decodeIfPresent(Double.self, forKey: .opacity) ?? Self.defaultOpacity,
            hiddenModes: try c.decodeIfPresent(Set<TravelMode>.self, forKey: .hiddenModes) ?? [])
    }

    public var preset: TrackColorPreset { TrackColorPreset.preset(id: presetID) }
    public var usesModeColors: Bool { preset.isByMode }
    public var sizeScale: Double { 0.4 + 1.2 * size }
    public var alphaScale: Double { 0.2 + 1.6 * opacity }
    public var coverageAlpha: Double { 0.2 + 0.8 * opacity }

    public mutating func setSize(_ value: Double) { size = Self.clamp(value) }
    public mutating func setOpacity(_ value: Double) { opacity = Self.clamp(value) }

    public static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1, max(0, value))
    }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    public static func decoded(_ data: Data?) -> TrackStyle {
        guard let data, let value = try? JSONDecoder().decode(TrackStyle.self, from: data)
        else { return TrackStyle() }
        return value
    }

    public static func load(from defaults: UserDefaults = .standard) -> TrackStyle {
        decoded(defaults.data(forKey: storageKey))
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(encoded(), forKey: Self.storageKey)
    }
}
