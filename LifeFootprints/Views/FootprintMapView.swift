import SwiftUI
import MapKit
import UIKit
import CryptoKit

enum TopographicMapConfiguration {
    static var apiKey: String? {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["MAPTILER_API_KEY"],
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        #endif
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MapTilerAPIKey") as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value != "$(MAPTILER_API_KEY)" else { return nil }
        return value
    }

    static var mapID: String {
        let value = Bundle.main.object(forInfoDictionaryKey: "MapTilerMapID") as? String
        return value?.isEmpty == false ? value! : "outdoor-v4"
    }

    static var tileURLTemplate: String? {
        guard let apiKey else { return nil }
        let escapedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        return "https://api.maptiler.com/maps/\(mapID)/256/{z}/{x}/{y}@2x.png?key=\(escapedKey)"
    }
}

enum MapBasePresentation {
    static let quietMapType = "quiet"
    static let quietWashOpacity: CGFloat = 0.22
    static let loadingBackground = UIColor(red: 9 / 255, green: 11 / 255,
                                           blue: 18 / 255, alpha: 1)

    static func showsBuildings(for mapType: String) -> Bool {
        mapType != quietMapType
    }

    static func standardConfiguration(globeMode: Bool) -> MKStandardMapConfiguration {
        let configuration = MKStandardMapConfiguration(
            elevationStyle: globeMode ? .realistic : .flat,
            emphasisStyle: .muted
        )
        configuration.pointOfInterestFilter = .excludingAll
        return configuration
    }
}

final class QuietMapWashOverlay: NSObject, MKOverlay {
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect = MKMapRect.world
}

final class QuietMapWashRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale,
                       in context: CGContext) {
        context.setFillColor(
            MapBasePresentation.loadingBackground
                .withAlphaComponent(MapBasePresentation.quietWashOpacity).cgColor
        )
        context.fill(rect(for: mapRect))
    }
}

#if DEBUG
enum MapDebugLog {
    static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("map_debug.txt")
    static func log(_ s: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            try? h.close()
        } else {
            try? line.data(using: .utf8)?.write(to: url)
        }
    }
}
#endif

enum MapCameraCommand: Equatable {
    case none
    case region(MKCoordinateRegion, animated: Bool)
    case follow(CLLocationCoordinate2D, animated: Bool)
    case center(CLLocationCoordinate2D, animated: Bool)
    case userTracking(followHeading: Bool, animated: Bool)
    case pitch(Double, animated: Bool)
    case north(animated: Bool)

    static func == (l: MapCameraCommand, r: MapCameraCommand) -> Bool {
        switch (l, r) {
        case (.none, .none): return true
        case (.region(let lr, let la), .region(let rr, let ra)):
            return la == ra
                && abs(lr.center.latitude - rr.center.latitude) < 0.0001
                && abs(lr.center.longitude - rr.center.longitude) < 0.0001
                && abs(lr.span.latitudeDelta - rr.span.latitudeDelta) < 0.0001
                && abs(lr.span.longitudeDelta - rr.span.longitudeDelta) < 0.0001
        case (.follow(let lc, let la), .follow(let rc, let ra)):
            return la == ra
                && abs(lc.latitude - rc.latitude) < 0.0000001
                && abs(lc.longitude - rc.longitude) < 0.0000001
        case (.center(let lc, let la), .center(let rc, let ra)):
            return la == ra
                && abs(lc.latitude - rc.latitude) < 0.0000001
                && abs(lc.longitude - rc.longitude) < 0.0000001
        case (.userTracking(let lh, let la), .userTracking(let rh, let ra)):
            return lh == rh && la == ra
        case (.pitch(let lp, let la), .pitch(let rp, let ra)):
            return la == ra && abs(lp - rp) < 0.1
        case (.north(let la), .north(let ra)):
            return la == ra
        default: return false
        }
    }
}

final class ConfiguredTileOverlay: MKTileOverlay {
    private let source: CustomMapSource
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 64 * 1_024 * 1_024,
                                          diskCapacity: 512 * 1_024 * 1_024,
                                          diskPath: "custom-map-tiles")
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.timeoutIntervalForRequest = 20
        configuration.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: configuration)
    }()

    init(source: CustomMapSource) {
        self.source = source
        super.init(urlTemplate: nil)
        canReplaceMapContent = true
        minimumZ = source.minimumZoom
        maximumZ = source.maximumZoom
    }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        let y = source.scheme == .tms ? (1 << path.z) - 1 - path.y : path.y
        let subdomains = ["a", "b", "c"]
        let subdomain = subdomains[abs(path.x + y) % subdomains.count]
        let retina = UIScreen.main.scale > 1 ? "@2x" : ""
        let value = source.urlTemplate
            .replacingOccurrences(of: "{z}", with: String(path.z))
            .replacingOccurrences(of: "{x}", with: String(path.x))
            .replacingOccurrences(of: "{y}", with: String(y))
            .replacingOccurrences(of: "{s}", with: subdomain)
            .replacingOccurrences(of: "{r}", with: retina)
        return URL(string: value)!
    }

    override func loadTile(at path: MKTileOverlayPath,
                           result: @escaping (Data?, (any Error)?) -> Void) {
        let request = URLRequest(url: url(forTilePath: path),
                                 cachePolicy: .returnCacheDataElseLoad,
                                 timeoutInterval: 20)
        Self.session.dataTask(with: request) { data, response, error in
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                result(nil, URLError(.badServerResponse))
            } else {
                result(data, error)
            }
        }.resume()
    }
}

final class PhotoClusterAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    let cluster: PhotoCluster

    init(cluster: PhotoCluster,
         displaySystem: CoordinateReferenceSystem = .wgs84) {
        self.cluster = cluster
        let displayed = MapCoordinatePresentation.display(
            CoordinateValue(latitude: cluster.coordinate.latitude,
                            longitude: cluster.coordinate.longitude),
            targetSystem: displaySystem)
        coordinate = CLLocationCoordinate2D(latitude: displayed.latitude,
                                            longitude: displayed.longitude)
        super.init()
    }
}

final class PhotoClusterAnnotationView: MKAnnotationView {
    private var photoCluster: PhotoCluster?
    private var activationHandler: ((PhotoCluster) -> Void)?
    private var thumbnail: UIImage?
    private var loadID = UUID()
    private var markerSize: CGFloat = 44

    static func markerSize(for span: Double) -> CGFloat {
        let t = (log10(max(span, 0.001)) - log10(0.001)) / (log10(8) - log10(0.001))
        return 58 - min(max(t, 0), 1) * 22
    }

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        isOpaque = false
        collisionMode = .rectangle
        canShowCallout = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadID = UUID()
        photoCluster = nil
        activationHandler = nil
        thumbnail = nil
    }

    func configure(annotation: PhotoClusterAnnotation, size: CGFloat,
                   onActivate: @escaping (PhotoCluster) -> Void) {
        self.annotation = annotation
        photoCluster = annotation.cluster
        activationHandler = onActivate
        isAccessibilityElement = true
        accessibilityTraits = .button
        let labelFormat = NSLocalizedString("%@，%ld 张照片", comment: "Map photo cluster accessibility label")
        accessibilityLabel = String.localizedStringWithFormat(
            labelFormat, annotation.cluster.name, annotation.cluster.count)
        accessibilityValue = annotation.cluster.locationEvidence.map {
            NSLocalizedString($0, comment: "Photo position evidence")
        }
        accessibilityHint = NSLocalizedString("双击打开照片组", comment: "Map photo cluster accessibility hint")
        displayPriority = MKFeatureDisplayPriority(
            min(1_000, 650 + Float(log10(Double(max(annotation.cluster.count, 1)))) * 110)
        )
        setMarkerSize(size)
        loadThumbnail(for: annotation.cluster)
    }

    override func accessibilityActivate() -> Bool {
        guard let photoCluster, let activationHandler else { return false }
        activationHandler(photoCluster)
        return true
    }

    func setMarkerSize(_ size: CGFloat) {
        guard abs(markerSize - size) > 0.35 || bounds.isEmpty else { return }
        markerSize = size
        let height = size * 1.72
        bounds = CGRect(x: 0, y: 0, width: size + 14, height: height)
        centerOffset = CGPoint(x: 0, y: -height / 2 + 2)
        setNeedsDisplay()
    }

    private func loadThumbnail(for cluster: PhotoCluster) {
        thumbnail = nil
        let requestID = UUID()
        loadID = requestID
        let path = cluster.thumbPath
        let samples = cluster.sampleIds ?? []
        Task.detached(priority: .utility) {
            var image: UIImage?
            if let path, let fileImage = UIImage(contentsOfFile: path) {
                image = fileImage
            }
            if image == nil {
                for id in samples {
                    if let candidate = await PhotoThumbnailGenerator.image(localID: id) {
                        image = candidate
                        break
                    }
                }
            }
            #if DEBUG
            if image == nil {
                MapDebugLog.log("cluster 封面加载失败 id=\(cluster.id) count=\(cluster.count) thumb=\(path ?? "nil") samples=\(samples.count)")
            }
            #endif
            let loadedImage = image
            await MainActor.run { [weak self] in
                guard let self, self.loadID == requestID else { return }
                self.thumbnail = loadedImage
                self.setNeedsDisplay()
            }
        }
    }

    override func draw(_ rect: CGRect) {
        guard let cluster = photoCluster, let ctx = UIGraphicsGetCurrentContext() else { return }
        let size = markerSize
        let card = CGRect(x: (bounds.width - size) / 2, y: 4, width: size, height: size)
        let radius = size * 0.15
        let anchor = CGPoint(x: bounds.midX, y: bounds.maxY - 5)

        ctx.saveGState()
        let stem = UIBezierPath()
        stem.move(to: CGPoint(x: card.midX, y: card.maxY - 1))
        stem.addLine(to: anchor)
        stem.lineCapStyle = .round
        UIColor.black.withAlphaComponent(0.78).setStroke()
        stem.lineWidth = 5
        stem.stroke()
        UIColor.white.withAlphaComponent(0.92).setStroke()
        stem.lineWidth = 2
        stem.stroke()

        UIColor.systemRed.withAlphaComponent(0.22).setFill()
        UIBezierPath(ovalIn: CGRect(x: anchor.x - 7, y: anchor.y - 7, width: 14, height: 14)).fill()
        UIColor.black.withAlphaComponent(0.82).setFill()
        UIBezierPath(ovalIn: CGRect(x: anchor.x - 5, y: anchor.y - 5, width: 10, height: 10)).fill()
        UIColor.white.setFill()
        UIBezierPath(ovalIn: CGRect(x: anchor.x - 3.5, y: anchor.y - 3.5, width: 7, height: 7)).fill()
        UIColor.systemRed.setFill()
        UIBezierPath(ovalIn: CGRect(x: anchor.x - 2.4, y: anchor.y - 2.4, width: 4.8, height: 4.8)).fill()

        if cluster.count > 1 {
            for offset in stride(from: 2, through: 1, by: -1) {
                let back = card.offsetBy(dx: CGFloat(offset) * 2.5, dy: CGFloat(offset) * -2.2)
                UIColor(white: 0.16, alpha: offset == 2 ? 0.55 : 0.75).setFill()
                UIBezierPath(roundedRect: back, cornerRadius: radius).fill()
            }
        }
        ctx.setShadow(offset: CGSize(width: 0, height: 3), blur: 7,
                      color: UIColor.black.withAlphaComponent(0.32).cgColor)
        UIBezierPath(roundedRect: card, cornerRadius: radius).addClip()
        if let thumbnail {
            let scale = max(card.width / thumbnail.size.width, card.height / thumbnail.size.height)
            let drawSize = CGSize(width: thumbnail.size.width * scale,
                                  height: thumbnail.size.height * scale)
            thumbnail.draw(in: CGRect(x: card.midX - drawSize.width / 2,
                                      y: card.midY - drawSize.height / 2,
                                      width: drawSize.width, height: drawSize.height))
        } else {
            UIColor(white: 0.30, alpha: 1).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: radius).fill()
        }
        ctx.restoreGState()

        if cluster.count > 1 {
            let text = String(cluster.count) as NSString
            let font = UIFont.systemFont(ofSize: max(11, size * 0.22), weight: .bold)
            let textSize = text.size(withAttributes: [.font: font])
            let badge = CGRect(x: card.minX + 2, y: card.maxY - textSize.height - 8,
                               width: textSize.width + 10, height: textSize.height + 5)
            UIColor.black.withAlphaComponent(0.62).setFill()
            UIBezierPath(roundedRect: badge, cornerRadius: badge.height / 2).fill()
            text.draw(at: CGPoint(x: badge.minX + 5, y: badge.minY + 2),
                      withAttributes: [.font: font, .foregroundColor: UIColor.white])
        }
    }
}

final class FootprintDotsOverlay: NSObject, MKOverlay {
    private let mapPointsByFrequency: [[MKMapPoint]]
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init(dots: [FootprintDot]) {
        var groups = Array(repeating: [MKMapPoint](), count: 4)
        var rect = MKMapRect.null
        for dot in dots {
            let point = MKMapPoint(CLLocationCoordinate2D(latitude: dot.lat, longitude: dot.lon))
            groups[min(max(dot.freq, 1), 4) - 1].append(point)
            rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
        }
        for index in groups.indices {
            groups[index].sort { $0.x < $1.x }
        }
        mapPointsByFrequency = groups
        boundingMapRect = rect.isNull ? MKMapRect.world : rect
        coordinate = MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate
        super.init()
    }

    func mapPoints(frequencyIndex: Int, intersecting rect: MKMapRect) -> ArraySlice<MKMapPoint> {
        guard mapPointsByFrequency.indices.contains(frequencyIndex) else { return [] }
        let points = mapPointsByFrequency[frequencyIndex]
        let lower = lowerBound(in: points, x: rect.minX)
        let upper = lowerBound(in: points, x: rect.maxX.nextUp)
        return points[lower..<upper]
    }

    private func lowerBound(in points: [MKMapPoint], x: Double) -> Int {
        var low = 0
        var high = points.count
        while low < high {
            let middle = low + (high - low) / 2
            if points[middle].x < x {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}

final class MapRenderActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    @discardableResult
    func setActive(_ value: Bool) -> Bool {
        lock.lock()
        let changed = active != value
        active = value
        lock.unlock()
        return changed
    }
}

extension TrackRGB {
    var uiColor: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }
}

final class TrackStyleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = TrackStyle()

    var current: TrackStyle {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    func set(_ style: TrackStyle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let changed = value != style
        value = style
        return changed
    }
}

final class FootprintDotsRenderer: MKOverlayRenderer {
    private let dotsOverlay: FootprintDotsOverlay
    private let renderActivity: MapRenderActivity
    private let styleBox: TrackStyleBox
    private let visibilityLock = NSLock()
    private var dotsVisible = false

    static func shouldShowDots(metersPerScreenPoint: Double, previouslyVisible: Bool) -> Bool {
        guard metersPerScreenPoint.isFinite, metersPerScreenPoint > 0 else { return false }
        return metersPerScreenPoint <= (previouslyVisible ? 3.6 : 3.0)
    }

    init(overlay: FootprintDotsOverlay, styleBox: TrackStyleBox,
         renderActivity: MapRenderActivity) {
        dotsOverlay = overlay
        self.styleBox = styleBox
        self.renderActivity = renderActivity
        super.init(overlay: overlay)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard renderActivity.isActive else { return }
        let metersPerPoint = MKMetersPerMapPointAtLatitude(dotsOverlay.coordinate.latitude)
            / max(Double(zoomScale), Double.leastNonzeroMagnitude)
        let style = styleBox.current
        visibilityLock.lock()
        dotsVisible = Self.shouldShowDots(metersPerScreenPoint: metersPerPoint,
                                         previouslyVisible: dotsVisible)
        let visible = dotsVisible || style.mode == .dots
        visibilityLock.unlock()
        guard visible else { return }
        let expanded = mapRect.insetBy(dx: -16 / Double(zoomScale), dy: -16 / Double(zoomScale))
        let thinned = style.mode == .dots
        let cell = Double(Self.thinningCellScreenPoints) / Double(zoomScale)
        var occupied = Set<Int64>()
        var groups = Array(repeating: [CGPoint](), count: 4)
        for index in groups.indices.reversed() {
            let candidates = dotsOverlay.mapPoints(
                frequencyIndex: index, intersecting: expanded)
            groups[index].reserveCapacity(min(candidates.count, Self.maximumDotsPerTile))
            for mapPoint in candidates where expanded.contains(mapPoint) {
                if thinned {
                    let column = Int64((mapPoint.x / cell).rounded(.down))
                    let row = Int64((mapPoint.y / cell).rounded(.down))
                    guard occupied.count < Self.maximumDotsPerTile,
                          occupied.insert(column &* 1_000_003 &+ row).inserted else { continue }
                }
                groups[index].append(point(for: mapPoint))
            }
        }
        let sizes: [CGFloat] = [2.4, 2.6, 2.8, 3.0]
        let opacities: [CGFloat] = [0.62, 0.7, 0.78, 0.86]
        let sizeScale = CGFloat(style.sizeScale)
        let alphaScale = CGFloat(style.alphaScale)
        let color = style.preset.lineColor.uiColor
        for index in groups.indices where !groups[index].isEmpty {
            let points = groups[index]
            let size = sizes[index] * sizeScale / zoomScale
            fill(points, radius: size,
                 color: color.withAlphaComponent(min(1, opacities[index] * alphaScale)),
                 context: context)
        }
    }

    static let thinningCellScreenPoints = 2.5
    static let maximumDotsPerTile = 20_000

    private func fill(_ points: [CGPoint], radius: CGFloat, color: UIColor, context: CGContext) {
        context.beginPath()
        for point in points {
            context.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                          width: radius * 2, height: radius * 2))
        }
        context.setFillColor(color.cgColor)
        context.fillPath()
    }
}

struct MapLineStrokeStyle: Equatable {
    let alpha: CGFloat
    let width: CGFloat
    let tone: Tone

    enum Tone: Equatable {
        case casing, glow, theme
    }
}

enum TrackPalette {
    static let history = UIColor(red: 0.53, green: 0.49, blue: 0.91, alpha: 1)
    static let today = UIColor(red: 0.98, green: 0.66, blue: 0.15, alpha: 1)

    static func color(for accent: ProfessionalLineStyle.Accent, theme: UIColor) -> UIColor {
        switch accent {
        case .theme: theme
        case .history: history
        case .today: today
        }
    }

    static func screenWidth(_ width: CGFloat) -> CGFloat {
        width / 2 * UIScreen.main.scale
    }
}

struct ProfessionalLineStyle: Equatable {
    enum Accent: Int, Equatable { case theme, history, today }

    let tag: Int
    let casing: MapLineStrokeStyle
    let glow: MapLineStrokeStyle
    let core: MapLineStrokeStyle
    var accent: Accent = .theme

    static func history(freq: Int) -> Self {
        let width: CGFloat = [1.6, 1.9, 2.2, 2.5][max(0, min(3, freq - 1))]
        let alpha: CGFloat = [0.55, 0.65, 0.75, 0.85][max(0, min(3, freq - 1))]
        return Self(
            tag: 0,
            casing: MapLineStrokeStyle(alpha: 0, width: width, tone: .casing),
            glow: MapLineStrokeStyle(alpha: 0.10, width: width + 3, tone: .glow),
            core: MapLineStrokeStyle(alpha: alpha, width: width, tone: .theme),
            accent: .history)
    }

    static let today = Self(
        tag: 0,
        casing: MapLineStrokeStyle(alpha: 0, width: 3, tone: .casing),
        glow: MapLineStrokeStyle(alpha: 0.18, width: 7, tone: .glow),
        core: MapLineStrokeStyle(alpha: 0.96, width: 3, tone: .theme),
        accent: .today)

    static func make(alpha: CGFloat, width: CGFloat, tag: Int) -> Self {
        Self(
            tag: tag,
            casing: MapLineStrokeStyle(
                alpha: tag == 0 ? 0 : min(0.82, 0.5 + alpha * 0.3),
                width: tag == 0 ? width + 2.4 : width + 4.2,
                tone: .casing),
            glow: MapLineStrokeStyle(
                alpha: tag == 0 ? 0 : 0.12 + alpha * 0.08,
                width: tag == 0 ? width + 4 : width + 8,
                tone: .glow),
            core: MapLineStrokeStyle(
                alpha: tag == 0 ? min(0.65, max(alpha, 0.45)) : max(alpha, 0.82),
                width: tag == 0 ? min(2.4, max(width, 1.8)) : max(width, 2.8),
                tone: .theme))
    }

    static let workoutOverview = Self(
        tag: 3,
        casing: MapLineStrokeStyle(alpha: 0, width: 1.5, tone: .casing),
        glow: MapLineStrokeStyle(alpha: 0.025, width: 3, tone: .glow),
        core: MapLineStrokeStyle(alpha: 0.11, width: 1.5, tone: .theme))
}

enum MapOverlayAmplificationPolicy {
    static func overlayCount(forLogicalRouteCount count: Int) -> Int { count > 0 ? 1 : 0 }
    static func polylineCount(forLogicalRouteCount _: Int) -> Int { 0 }
}

struct MapRoutePresentationState: Equatable {
    let id: String
    let fingerprint: UInt64
}

struct MapPresentationDiff: Equatable {
    let added: [String]
    let removed: [String]
    let changed: [String]
    let unchanged: [String]

    static func make(current: [MapRoutePresentationState],
                     desired: [MapRoutePresentationState]) -> Self {
        let currentByID = Dictionary(current.map { ($0.id, $0.fingerprint) }, uniquingKeysWith: { first, _ in first })
        let desiredByID = Dictionary(desired.map { ($0.id, $0.fingerprint) }, uniquingKeysWith: { first, _ in first })
        return Self(
            added: desired.compactMap { currentByID[$0.id] == nil ? $0.id : nil },
            removed: current.compactMap { desiredByID[$0.id] == nil ? $0.id : nil },
            changed: desired.compactMap {
                guard let old = currentByID[$0.id], old != $0.fingerprint else { return nil }
                return $0.id
            },
            unchanged: desired.compactMap {
                currentByID[$0.id] == $0.fingerprint ? $0.id : nil
            })
    }
}

enum MapPresentationBatchPolicy {
    static let targetMainThreadMilliseconds = 5.0

    static func nextBatchSize(previous: Int, elapsedMilliseconds: Double) -> Int {
        guard elapsedMilliseconds > 0 else { return min(previous * 2, 512) }
        let ratio = targetMainThreadMilliseconds / elapsedMilliseconds
        return min(512, max(8, Int((Double(previous) * ratio).rounded())))
    }
}

final class RouteGeometryPathCache {
    struct Key: Hashable {
        let tolerance: UInt64
        let coordinateSpace: [UInt64]
        var curved = false
    }
    private let lock = NSLock()
    private var paths: [Key: CGPath] = [:]
    private var order: [Key] = []
    private static let capacity = 12

    func path(key: Key, build: () -> CGPath?) -> CGPath? {
        lock.withLock {
            if let existing = paths[key] { return existing }
            guard let result = build() else { return nil }
            if order.count >= Self.capacity { paths.removeValue(forKey: order.removeFirst()) }
            order.append(key)
            paths[key] = result
            return result
        }
    }
}

struct ZoomAwareRouteGeometry {
    struct Level {
        let maximumMapPointError: Double
        let points: [MKMapPoint]
    }

    static let maximumScreenPointError = 0.25
    static let mapPointTolerances: [Double] = [
        16, 64, 256, 1_024, 4_096, 16_384, 65_536, 262_144
    ]

    let rawPoints: [MKMapPoint]
    let levels: [Level]
    let boundingMapRect: MKMapRect
    let pathCache = RouteGeometryPathCache()

    private static func bounds(_ points: [MKMapPoint]) -> MKMapRect {
        guard let first = points.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return MKMapRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
    }

    static func cached(coordinates: [CLLocationCoordinate2D],
                       stableID: String,
                       contentFingerprint: UInt64) -> Self {
        let raw = coordinates.map(MKMapPoint.init)
        if let levels = PersistentRouteLODCache.shared.load(
            stableID: stableID, contentFingerprint: contentFingerprint,
            rawPointCount: raw.count) {
            #if DEBUG
            PerformanceDiagnostics.count("RouteLODCache.hit")
            #endif
            return Self(rawPoints: raw, levels: levels)
        }
        let geometry = Self(rawPoints: raw)
        if !Task.isCancelled {
            PersistentRouteLODCache.shared.save(
                levels: geometry.levels, stableID: stableID,
                contentFingerprint: contentFingerprint,
                rawPointCount: raw.count)
        }
        #if DEBUG
        PerformanceDiagnostics.count("RouteLODCache.miss")
        #endif
        return geometry
    }

    init(coordinates: [CLLocationCoordinate2D]) {
        self.init(rawPoints: coordinates.map(MKMapPoint.init))
    }

    private init(rawPoints raw: [MKMapPoint]) {
        rawPoints = raw
        boundingMapRect = Self.bounds(raw)
        guard raw.count > 2, !Self.crossesWorldWrap(raw) else {
            levels = []
            return
        }
        var generated: [Level] = []
        var lastStoredCount = raw.count
        for tolerance in Self.mapPointTolerances {
            guard !Task.isCancelled else { break }
            let simplified = Self.simplify(raw, tolerance: tolerance,
                                           shouldContinue: { !Task.isCancelled })
            guard !Task.isCancelled else { break }
            guard simplified.count * 100 <= lastStoredCount * 65 else { continue }
            generated.append(Level(maximumMapPointError: tolerance, points: simplified))
            lastStoredCount = simplified.count
        }
        levels = generated
    }

    private init(rawPoints: [MKMapPoint], levels: [Level]) {
        self.rawPoints = rawPoints
        self.levels = levels
        boundingMapRect = Self.bounds(rawPoints)
    }

    func level(for zoomScale: MKZoomScale) -> Level {
        let scale = max(Double(zoomScale), Double.leastNonzeroMagnitude)
        let allowedMapPointError = Self.maximumScreenPointError / scale
        return levels.last(where: { $0.maximumMapPointError <= allowedMapPointError })
            ?? Level(maximumMapPointError: 0, points: rawPoints)
    }

    static func simplify(_ points: [MKMapPoint], tolerance: Double,
                         shouldContinue: () -> Bool = { true }) -> [MKMapPoint] {
        guard points.count > 2, tolerance > 0 else { return points }
        var retained = Array(repeating: false, count: points.count)
        retained[0] = true
        retained[points.count - 1] = true
        var ranges: [(Int, Int)] = [(0, points.count - 1)]
        let toleranceSquared = tolerance * tolerance

        while let (start, end) = ranges.popLast() {
            guard shouldContinue() else { return points }
            guard end > start + 1 else { continue }
            var furthestIndex = -1
            var furthestDistanceSquared = 0.0
            for index in (start + 1)..<end {
                if index.isMultiple(of: 1_024), !shouldContinue() { return points }
                let distance = squaredDistance(
                    from: points[index], toSegmentFrom: points[start], to: points[end])
                if distance > furthestDistanceSquared {
                    furthestDistanceSquared = distance
                    furthestIndex = index
                }
            }
            if furthestIndex >= 0, furthestDistanceSquared > toleranceSquared {
                retained[furthestIndex] = true
                ranges.append((start, furthestIndex))
                ranges.append((furthestIndex, end))
            }
        }
        return points.enumerated().compactMap { retained[$0.offset] ? $0.element : nil }
    }

    static func maximumDeviation(of raw: [MKMapPoint], from simplified: [MKMapPoint]) -> Double {
        guard simplified.count >= 2 else { return raw.isEmpty ? 0 : .infinity }
        return raw.reduce(0) { maximum, point in
            let nearest = zip(simplified, simplified.dropFirst()).reduce(Double.infinity) {
                min($0, squaredDistance(from: point, toSegmentFrom: $1.0, to: $1.1))
            }
            return max(maximum, sqrt(nearest))
        }
    }

    private static func squaredDistance(from point: MKMapPoint,
                                        toSegmentFrom start: MKMapPoint,
                                        to end: MKMapPoint) -> Double {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else {
            let px = point.x - start.x
            let py = point.y - start.y
            return px * px + py * py
        }
        let projection = min(1, max(0,
            ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        let px = point.x - (start.x + projection * dx)
        let py = point.y - (start.y + projection * dy)
        return px * px + py * py
    }

    private static func crossesWorldWrap(_ points: [MKMapPoint]) -> Bool {
        let halfWorld = MKMapSize.world.width / 2
        return zip(points, points.dropFirst()).contains { abs($0.x - $1.x) > halfWorld }
    }
}

final class PersistentRouteLODCache: @unchecked Sendable {
    static let shared = PersistentRouteLODCache(directoryURL: defaultDirectoryURL())
    static let schemaVersion = 2
    static let diskBudget: Int64 = 16 * 1_024 * 1_024

    private struct PointRecord: Codable {
        let x: Double
        let y: Double
    }

    private struct LevelRecord: Codable {
        let maximumMapPointError: Double
        let points: [PointRecord]
    }

    private struct Envelope: Codable {
        let schemaVersion: Int
        let stableID: String
        let contentFingerprint: UInt64
        let rawPointCount: Int
        let levels: [LevelRecord]
    }

    private let directoryURL: URL
    private let lock = NSLock()
    private var trackedDiskBytes: Int64?

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    func load(stableID: String, contentFingerprint: UInt64,
              rawPointCount: Int) -> [ZoomAwareRouteGeometry.Level]? {
        lock.withLock {
            let url = fileURL(for: stableID)
            guard let data = try? Data(contentsOf: url),
                  data.count > 32 else { return nil }
            let payload = Data(data.dropFirst(32))
            guard Data(SHA256.hash(data: payload)) == data.prefix(32),
                  let envelope = try? PropertyListDecoder().decode(
                    Envelope.self, from: payload),
                  envelope.schemaVersion == Self.schemaVersion,
                  envelope.stableID == stableID,
                  envelope.contentFingerprint == contentFingerprint,
                  envelope.rawPointCount == rawPointCount else {
                return nil
            }
            let levels = envelope.levels.compactMap { record
                -> ZoomAwareRouteGeometry.Level? in
                guard record.maximumMapPointError.isFinite,
                      record.maximumMapPointError > 0,
                      record.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
                    return nil
                }
                return ZoomAwareRouteGeometry.Level(
                    maximumMapPointError: record.maximumMapPointError,
                    points: record.points.map { MKMapPoint(x: $0.x, y: $0.y) })
            }
            guard levels.count == envelope.levels.count else { return nil }
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()], ofItemAtPath: url.path)
            return levels
        }
    }

    func save(levels: [ZoomAwareRouteGeometry.Level], stableID: String,
              contentFingerprint: UInt64, rawPointCount: Int) {
        guard !levels.isEmpty else { return }
        lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: directoryURL, withIntermediateDirectories: true)
                let envelope = Envelope(
                    schemaVersion: Self.schemaVersion,
                    stableID: stableID,
                    contentFingerprint: contentFingerprint,
                    rawPointCount: rawPointCount,
                    levels: levels.map { level in
                        LevelRecord(
                            maximumMapPointError: level.maximumMapPointError,
                            points: level.points.map { PointRecord(x: $0.x, y: $0.y) })
                    })
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let payload = try encoder.encode(envelope)
                var data = Data(SHA256.hash(data: payload))
                data.append(payload)
                guard Int64(data.count) <= Self.diskBudget else { return }
                let url = fileURL(for: stableID)
                let previousSize = Int64((try? url.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let currentBytes = trackedDiskBytes ?? directoryBytes()
                try data.write(to: url, options: .atomic)
                trackedDiskBytes = currentBytes - previousSize + Int64(data.count)
                if (trackedDiskBytes ?? 0) > Self.diskBudget {
                    pruneIfNeeded()
                }
            } catch {
                #if DEBUG
                PerformanceDiagnostics.event(
                    "RouteLODCache.saveFailed", metadata: error.localizedDescription)
                #endif
            }
        }
    }

    func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: directoryURL)
            trackedDiskBytes = nil
        }
    }

    func diskBytes() -> Int64 {
        lock.withLock {
            let bytes = directoryBytes()
            trackedDiskBytes = bytes
            return bytes
        }
    }

    private func pruneIfNeeded() {
        guard directoryBytes() > Self.diskBudget,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return }
        let ordered = urls.sorted {
            let left = (try? $0.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(
                forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left < right
        }
        var bytes = directoryBytes()
        for url in ordered where bytes > Self.diskBudget {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            do {
                try FileManager.default.removeItem(at: url)
                bytes -= Int64(size)
            } catch { }
        }
        trackedDiskBytes = bytes
    }

    private func directoryBytes() -> Int64 {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return urls.reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func fileURL(for stableID: String) -> URL {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in stableID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return directoryURL.appendingPathComponent(
            String(format: "route-%016llx.plist", hash))
    }

    private static func defaultDirectoryURL() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LifeFootprintsDerived", isDirectory: true)
            .appendingPathComponent("lod-v3", isDirectory: true)
    }
}

final class ZoomAwareRouteOverlay: NSObject, MKOverlay {
    let geometry: ZoomAwareRouteGeometry
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init(geometry: ZoomAwareRouteGeometry) {
        self.geometry = geometry
        if let first = geometry.rawPoints.first {
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for point in geometry.rawPoints.dropFirst() {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            boundingMapRect = MKMapRect(
                x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
            coordinate = MKMapPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2).coordinate
        } else {
            boundingMapRect = .null
            coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        }
        super.init()
    }
}

private struct DesiredRoutePresentation {
    let state: MapRoutePresentationState
    let geometry: ZoomAwareRouteGeometry
    let style: ProfessionalLineStyle
    let visible: Bool
    var modeSpans: [TravelSpan] = []
}

final class ProfessionalPolylineRenderer: MKOverlayPathRenderer {
    private let routeOverlay: ZoomAwareRouteOverlay
    private let style: ProfessionalLineStyle
    private let themeColor: UIColor
    private let renderActivity: MapRenderActivity
    private let renderLock = NSLock()
    private var levelPaths: [Double: CGPath] = [:]
    #if DEBUG
    private var lastDiagnosticLevel: Double?
    #endif

    init(routeOverlay: ZoomAwareRouteOverlay, style: ProfessionalLineStyle,
         themeColor: UIColor, renderActivity: MapRenderActivity) {
        self.routeOverlay = routeOverlay
        self.style = style
        self.themeColor = themeColor
        self.renderActivity = renderActivity
        super.init(overlay: routeOverlay)
    }

    override func createPath() {
        renderLock.lock()
        defer { renderLock.unlock() }
        path = path(for: .init(
            maximumMapPointError: 0, points: routeOverlay.geometry.rawPoints))
    }

    private func path(for level: ZoomAwareRouteGeometry.Level) -> CGPath? {
        if let cached = levelPaths[level.maximumMapPointError] { return cached }
        let mapPoints = level.points
        guard mapPoints.count >= 2 else { return nil }
        guard let routePath = NaturalRoutePath.make(points: mapPoints,
            curved: style.tag == 0, convert: { point(for: $0) }) else { return nil }
        levelPaths[level.maximumMapPointError] = routePath
        return routePath
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale,
                       in context: CGContext) {
        guard renderActivity.isActive else { return }
        renderLock.lock()
        defer { renderLock.unlock() }
        guard renderActivity.isActive else { return }
        let level = routeOverlay.geometry.level(for: zoomScale)
        guard let routePath = path(for: level) else { return }
        #if DEBUG
        if lastDiagnosticLevel != level.maximumMapPointError {
            lastDiagnosticLevel = level.maximumMapPointError
            PerformanceDiagnostics.count(
                "renderGeometry.rendererRawPointCount",
                by: routeOverlay.geometry.rawPoints.count)
            PerformanceDiagnostics.count(
                "renderGeometry.rendererSelectedPointCount", by: level.points.count)
            PerformanceDiagnostics.event(
                "renderGeometry.levelSelected",
                metadata: "tolerance=\(level.maximumMapPointError) raw=\(routeOverlay.geometry.rawPoints.count) selected=\(level.points.count)")
        }
        #endif
        for stroke in [style.casing, style.glow, style.core] {
            guard renderActivity.isActive else { return }
            guard stroke.alpha > 0, stroke.width > 0 else { continue }
            context.saveGState()
            lineWidth = stroke.width / 2
            lineCap = .round
            lineJoin = .round
            switch stroke.tone {
            case .casing:
                strokeColor = UIColor.black.withAlphaComponent(stroke.alpha)
            case .glow, .theme:
                strokeColor = TrackPalette.color(for: style.accent, theme: themeColor)
                    .withAlphaComponent(stroke.alpha)
            }
            applyStrokeProperties(to: context, atZoomScale: zoomScale)
            strokePath(routePath, in: context)
            context.restoreGState()
        }
    }
}

private struct GroupedRouteEntry {
    let state: MapRoutePresentationState
    let geometry: ZoomAwareRouteGeometry
    let style: ProfessionalLineStyle
    let boundingMapRect: MKMapRect
    let modeSpans: [TravelSpan]

    init(state: MapRoutePresentationState, geometry: ZoomAwareRouteGeometry,
         style: ProfessionalLineStyle, modeSpans: [TravelSpan] = []) {
        self.state = state
        self.geometry = geometry
        self.style = style
        self.modeSpans = modeSpans
        boundingMapRect = geometry.boundingMapRect
    }
}

private final class GroupedRouteOverlay: NSObject, MKOverlay {
    private struct XEntry {
        let minimumX: Double
        let routeIndex: Int
    }

    let entries: [GroupedRouteEntry]
    let tag: Int
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect
    private let entriesByMinimumX: [XEntry]

    init(entries: [GroupedRouteEntry], tag: Int) {
        self.entries = entries
        self.tag = tag
        boundingMapRect = entries.reduce(MKMapRect.null) {
            $0.isNull ? $1.boundingMapRect : $0.union($1.boundingMapRect)
        }
        coordinate = boundingMapRect.isNull
            ? CLLocationCoordinate2D(latitude: 0, longitude: 0)
            : MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate
        entriesByMinimumX = entries.indices.map {
            XEntry(minimumX: entries[$0].boundingMapRect.minX, routeIndex: $0)
        }.sorted {
            $0.minimumX == $1.minimumX
                ? $0.routeIndex < $1.routeIndex
                : $0.minimumX < $1.minimumX
        }
        super.init()
    }

    func routeIndices(intersecting mapRect: MKMapRect) -> [Int] {
        var lower = 0
        var upper = entriesByMinimumX.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if entriesByMinimumX[middle].minimumX <= mapRect.maxX {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        var result: [Int] = []
        result.reserveCapacity(min(lower, 128))
        for candidate in entriesByMinimumX[..<lower] {
            let bounds = entries[candidate.routeIndex].boundingMapRect
            if bounds.maxX >= mapRect.minX,
               bounds.maxY >= mapRect.minY,
               bounds.minY <= mapRect.maxY {
                result.append(candidate.routeIndex)
            }
        }
        result.sort()
        return result
    }
}

private struct DesiredRouteGroup {
    let state: MapRoutePresentationState
    let entries: [GroupedRouteEntry]
    let tag: Int
    let visible: Bool
}

private final class GroupedRouteRenderer: MKOverlayPathRenderer {
    private struct PathKey: Hashable {
        let routeIndex: Int
        let toleranceBits: UInt64
    }

    private struct RoutePiece {
        let path: CGPath
        let mode: TravelMode?
        let fraction: Double
    }

    private struct PieceKey: Hashable {
        let routeIndex: Int
        let toleranceBits: UInt64
        let byMode: Bool
    }

    private let routeGroup: GroupedRouteOverlay
    private let themeColor: UIColor
    private let styleBox: TrackStyleBox
    private let renderActivity: MapRenderActivity
    private let pathCacheLock = NSLock()
    private var levelPaths: [PathKey: CGPath] = [:]
    private var levelPieces: [PieceKey: [RoutePiece]] = [:]
    #if DEBUG
    private var lastDiagnosticLevels: [Int: Double] = [:]
    #endif

    init(overlay: GroupedRouteOverlay, themeColor: UIColor, styleBox: TrackStyleBox,
         renderActivity: MapRenderActivity) {
        routeGroup = overlay
        self.themeColor = themeColor
        self.styleBox = styleBox
        self.renderActivity = renderActivity
        super.init(overlay: overlay)
    }

    override func createPath() {
        path = CGMutablePath()
    }

    private func path(for level: ZoomAwareRouteGeometry.Level,
                      routeIndex: Int) -> CGPath? {
        let key = PathKey(routeIndex: routeIndex,
                          toleranceBits: level.maximumMapPointError.bitPattern)
        pathCacheLock.lock()
        let cached = levelPaths[key]
        pathCacheLock.unlock()
        if let cached { return cached }
        guard level.points.count >= 2 else { return nil }
        let origin = point(for: MKMapPoint(x: 0, y: 0))
        let xBasis = point(for: MKMapPoint(x: MKMapRect.world.width, y: 0))
        let yBasis = point(for: MKMapPoint(x: 0, y: MKMapRect.world.height))
        let space = [origin.x, origin.y, xBasis.x, xBasis.y, yBasis.x, yBasis.y]
            .map { Double($0).bitPattern }
        let curved = routeGroup.entries[routeIndex].style.tag == 0
        let geometryKey = RouteGeometryPathCache.Key(
            tolerance: level.maximumMapPointError.bitPattern, coordinateSpace: space, curved: curved)
        guard let result = routeGroup.entries[routeIndex].geometry.pathCache.path(key: geometryKey, build: {
            NaturalRoutePath.make(points: level.points, curved: curved, convert: { self.point(for: $0) })
        }) else { return nil }
        pathCacheLock.lock()
        let shared = levelPaths[key] ?? result
        levelPaths[key] = shared
        pathCacheLock.unlock()
        return shared
    }

    private func pieces(for level: ZoomAwareRouteGeometry.Level, routeIndex: Int,
                        byMode: Bool) -> [RoutePiece]? {
        let key = PieceKey(routeIndex: routeIndex,
                           toleranceBits: level.maximumMapPointError.bitPattern, byMode: byMode)
        pathCacheLock.lock()
        let cached = levelPieces[key]
        pathCacheLock.unlock()
        if let cached { return cached }
        let entry = routeGroup.entries[routeIndex]
        guard level.points.count >= 2 else { return nil }
        let xy = level.points.map { CGPoint(x: $0.x, y: $0.y) }
        let lengths = RouteSlicer.cumulativeLengths(xy)
        guard let total = lengths.last, total > 0 else { return nil }
        var ranges: [(Double, Double, TravelMode?)] = []
        if byMode {
            ranges = entry.modeSpans.map { ($0.start, $0.end, $0.mode) }
        } else {
            let meters = total / MKMapPointsPerMeterAtLatitude(level.points[0].coordinate.latitude)
            let count = min(60, max(4, Int(meters / 200)))
            ranges = (0..<count).map { (Double($0) / Double(count), Double($0 + 1) / Double(count), nil) }
        }
        guard !ranges.isEmpty else { return nil }
        let curved = entry.style.tag == 0
        var result: [RoutePiece] = []
        for (from, to, mode) in ranges {
            let slice = RouteSlicer.slice(xy, lengths: lengths, from: from, to: to)
            guard slice.count >= 2, let path = NaturalRoutePath.make(
                points: slice.map { MKMapPoint(x: Double($0.x), y: Double($0.y)) },
                curved: curved, convert: { self.point(for: $0) }) else { continue }
            result.append(RoutePiece(path: path, mode: mode, fraction: (from + to) / 2))
        }
        guard !result.isEmpty else { return nil }
        pathCacheLock.lock()
        levelPieces[key] = result
        pathCacheLock.unlock()
        return result
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale,
                       in context: CGContext) {
        guard renderActivity.isActive else { return }
        #if DEBUG
        let drawStarted = CACurrentMediaTime()
        #endif
        let mapPadding = 16 / max(Double(zoomScale), Double.leastNonzeroMagnitude)
        let visibleRect = mapRect.insetBy(dx: -mapPadding, dy: -mapPadding)
        let routeIndices = routeGroup.routeIndices(intersecting: visibleRect)
        let trackStyle = styleBox.current
        let widthScale = CGFloat(trackStyle.sizeScale)
        let alphaScale = CGFloat(trackStyle.alphaScale)
        let modeColors = trackStyle.usesModeColors
        let hiddenModes = trackStyle.hiddenModes
        let gradientPreset = trackStyle.preset.hasGradient
        #if DEBUG
        PerformanceDiagnostics.count("GroupedRouteRenderer.tileQuery")
        PerformanceDiagnostics.count(
            "GroupedRouteRenderer.candidateRoutes", by: routeIndices.count)
        PerformanceDiagnostics.recordDuration(
            "GroupedRouteRenderer.candidateRoutesPerTile",
            milliseconds: Double(routeIndices.count))
        #endif
        for index in routeIndices {
            let entry = routeGroup.entries[index]
            let level = entry.geometry.level(for: zoomScale)
            let usesModes = (modeColors || !hiddenModes.isEmpty) && !entry.modeSpans.isEmpty
            let usesGradient = !usesModes && gradientPreset && entry.style.accent == .history
            let routePieces = usesModes || usesGradient
                ? pieces(for: level, routeIndex: index, byMode: usesModes) : nil
            let wholePath = routePieces == nil ? path(for: level, routeIndex: index) : nil
            let drawables: [RoutePiece]
            if let routePieces {
                drawables = routePieces.filter { piece in piece.mode.map { !hiddenModes.contains($0) } ?? true }
            } else if let wholePath {
                drawables = [RoutePiece(path: wholePath, mode: nil, fraction: 0)]
            } else {
                continue
            }
            #if DEBUG
            pathCacheLock.lock()
            let diagnosticLevelChanged =
                lastDiagnosticLevels[index] != level.maximumMapPointError
            if diagnosticLevelChanged {
                lastDiagnosticLevels[index] = level.maximumMapPointError
            }
            pathCacheLock.unlock()
            if diagnosticLevelChanged {
                PerformanceDiagnostics.count(
                    "renderGeometry.rendererRawPointCount",
                    by: entry.geometry.rawPoints.count)
                PerformanceDiagnostics.count(
                    "renderGeometry.rendererSelectedPointCount", by: level.points.count)
                PerformanceDiagnostics.event(
                    "renderGeometry.levelSelected",
                    metadata: "tolerance=\(level.maximumMapPointError) raw=\(entry.geometry.rawPoints.count) selected=\(level.points.count)")
            }
            #endif
            for stroke in [entry.style.casing, entry.style.glow, entry.style.core] {
                guard renderActivity.isActive else { return }
                guard stroke.alpha > 0, stroke.width > 0 else { continue }
                context.saveGState()
                let strokeAlpha = min(1, stroke.alpha * alphaScale)
                let color: UIColor
                switch stroke.tone {
                case .casing:
                    color = UIColor.black.withAlphaComponent(strokeAlpha)
                case .glow, .theme:
                    let base: UIColor
                    switch entry.style.accent {
                    case .theme: base = themeColor
                    case .history: base = trackStyle.preset.lineColor.uiColor
                    case .today: base = trackStyle.preset.today.uiColor
                    }
                    color = base.withAlphaComponent(strokeAlpha)
                }
                context.setLineWidth(
                    (stroke.width * widthScale / 2) * contentScaleFactor
                        / max(CGFloat(zoomScale), CGFloat.leastNonzeroMagnitude))
                context.setLineCap(usesGradient ? .butt : .round)
                context.setLineJoin(.round)
                for piece in drawables {
                    if stroke.tone != .casing, routePieces != nil {
                        var rgb: TrackRGB?
                        if let mode = piece.mode, modeColors {
                            rgb = entry.style.accent == .today
                                ? mode.color.mixed(with: TrackRGB(1, 1, 1), 0.3) : mode.color
                        } else if usesGradient {
                            rgb = trackStyle.preset.gradientColor(at: piece.fraction)
                        }
                        context.setStrokeColor((rgb?.uiColor ?? color).withAlphaComponent(strokeAlpha).cgColor)
                    } else {
                        context.setStrokeColor(color.cgColor)
                    }
                    context.addPath(piece.path)
                    context.strokePath()
                }
                context.restoreGState()
            }
        }
        #if DEBUG
        PerformanceDiagnostics.recordDuration(
            "GroupedRouteRenderer.draw",
            milliseconds: (CACurrentMediaTime() - drawStarted) * 1_000)
        #endif
    }
}

enum TrackCoverageKind: Equatable {
    case heatmap, fog
}

final class TrackCoverageOverlay: NSObject, MKOverlay {
    let kind: TrackCoverageKind
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect = MKMapRect.world
    fileprivate let routes: GroupedRouteOverlay
    fileprivate let dots: FootprintDotsOverlay

    fileprivate init(kind: TrackCoverageKind, routes: GroupedRouteOverlay,
                     dots: FootprintDotsOverlay) {
        self.kind = kind
        self.routes = routes
        self.dots = dots
        super.init()
    }

    fileprivate func polylines(in rect: MKMapRect, zoomScale: MKZoomScale,
                               convert: (MKMapPoint) -> CGPoint) -> [[CGPoint]] {
        routes.routeIndices(intersecting: rect).map { index in
            routes.entries[index].geometry.level(for: zoomScale).points.map(convert)
        }
    }

    fileprivate func dotPoints(in rect: MKMapRect, convert: (MKMapPoint) -> CGPoint) -> [CGPoint] {
        var result: [CGPoint] = []
        for index in 0..<4 {
            for mapPoint in dots.mapPoints(frequencyIndex: index, intersecting: rect)
            where rect.contains(mapPoint) {
                result.append(convert(mapPoint))
            }
        }
        return result
    }
}

final class TrackHeatRenderer: MKOverlayRenderer {
    private let coverage: TrackCoverageOverlay
    private let styleBox: TrackStyleBox
    private let renderActivity: MapRenderActivity
    private let tableLock = NSLock()
    private var tablePresetID = ""
    private var table: [UInt8] = []

    init(overlay: TrackCoverageOverlay, styleBox: TrackStyleBox, renderActivity: MapRenderActivity) {
        coverage = overlay
        self.styleBox = styleBox
        self.renderActivity = renderActivity
        super.init(overlay: overlay)
    }

    private func lookupTable(for preset: TrackColorPreset) -> [UInt8] {
        tableLock.lock()
        defer { tableLock.unlock() }
        if tablePresetID != preset.id {
            table = TrackHeatRaster.lookupTable(stops: preset.heatStops)
            tablePresetID = preset.id
        }
        return table
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard renderActivity.isActive else { return }
        let style = styleBox.current
        let scale = Double(max(zoomScale, CGFloat.leastNonzeroMagnitude))
        let radius = CGFloat(8 + 20 * style.size)
        let width = max(1, Int((mapRect.width * scale).rounded()))
        let height = max(1, Int((mapRect.height * scale).rounded()))
        guard width <= 1_024, height <= 1_024 else { return }
        let padded = mapRect.insetBy(dx: -Double(radius) / scale, dy: -Double(radius) / scale)
        let tileRect = rect(for: mapRect)
        let toPixel: (MKMapPoint) -> CGPoint = { [self] mapPoint in
            let p = point(for: mapPoint)
            return CGPoint(x: (p.x - tileRect.minX) * CGFloat(scale),
                           y: (p.y - tileRect.minY) * CGFloat(scale))
        }
        let pixelBounds = CGRect(x: -radius, y: -radius, width: CGFloat(width) + radius * 2,
                                 height: CGFloat(height) + radius * 2)
        var samples = coverage.dotPoints(in: padded, convert: toPixel)
        let spacing = max(1, radius * 0.5)
        for line in coverage.polylines(in: padded, zoomScale: zoomScale, convert: toPixel) {
            guard renderActivity.isActive else { return }
            TrackHeatRaster.samples(polyline: line, spacing: spacing, within: pixelBounds, into: &samples)
        }
        guard !samples.isEmpty, renderActivity.isActive,
              let image = TrackHeatRaster.render(
                points: samples, width: width, height: height, radius: radius,
                table: lookupTable(for: style.preset)) else { return }
        context.saveGState()
        context.setAlpha(CGFloat(style.coverageAlpha))
        context.translateBy(x: tileRect.minX, y: tileRect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: tileRect.width, height: tileRect.height))
        context.restoreGState()
    }
}

final class TrackFogRenderer: MKOverlayRenderer {
    static let clearMeters = 60.0
    static let minimumClearScreenPoints = 6.0

    private let coverage: TrackCoverageOverlay
    private let styleBox: TrackStyleBox
    private let renderActivity: MapRenderActivity

    init(overlay: TrackCoverageOverlay, styleBox: TrackStyleBox, renderActivity: MapRenderActivity) {
        coverage = overlay
        self.styleBox = styleBox
        self.renderActivity = renderActivity
        super.init(overlay: overlay)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard renderActivity.isActive else { return }
        let style = styleBox.current
        let scale = Double(max(zoomScale, CGFloat.leastNonzeroMagnitude))
        let latitude = MKMapPoint(x: mapRect.midX, y: mapRect.midY).coordinate.latitude
        let clearWidth = max(
            Self.clearMeters * style.sizeScale * MKMapPointsPerMeterAtLatitude(latitude),
            Self.minimumClearScreenPoints / scale)
        let padded = mapRect.insetBy(dx: -clearWidth, dy: -clearWidth)
        let convert: (MKMapPoint) -> CGPoint = { [self] in point(for: $0) }
        let lines = coverage.polylines(in: padded, zoomScale: zoomScale, convert: convert)
        guard renderActivity.isActive else { return }
        let dots = coverage.dotPoints(in: padded, convert: convert)
        let fog = style.preset.fog.uiColor.withAlphaComponent(CGFloat(style.coverageAlpha))
        TrackFogRaster.paint(in: context, rect: rect(for: mapRect), fogColor: fog.cgColor,
                             polylines: lines, dots: dots, clearWidth: CGFloat(clearWidth))
    }
}

final class EstimatedRoutePolyline: MKPolyline {
    var isSolid = false
    var isToday = false
    var isMetro = false
}

final class EstimatedRouteLabelAnnotation: NSObject, MKAnnotation {
    dynamic var coordinate: CLLocationCoordinate2D
    var title: String?

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
    }
}

final class EstimatedRouteLabelView: MKAnnotationView {
    private let label = UILabel()

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
        isUserInteractionEnabled = false
        displayPriority = .defaultLow
        collisionMode = .rectangle
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = UIColor.label.withAlphaComponent(0.82)
        label.textAlignment = .center
        label.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.88)
        label.layer.cornerRadius = 9
        label.layer.masksToBounds = true
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    func configure(text: String) {
        label.text = text
        accessibilityLabel = text
        let size = label.sizeThatFits(CGSize(width: 260, height: 22))
        label.frame = CGRect(x: 0, y: 0, width: ceil(size.width) + 16, height: 20)
        bounds = label.bounds
        centerOffset = .zero
    }
}

struct FootprintMapView: UIViewRepresentable {
    var dayReadStartedUptime: Double? = nil
    var daySnapshotReady = false
    var onDayPresented: ((Double) -> Void)? = nil
    var dots: [FootprintDot]
    var routes: [RouteLine]
    var workoutRoutes: [RouteLine]
    var estimatedRoutes: [EstimatedRouteLine] = []
    var markers: [PhotoCluster]
    var highlightedPhoto: MapPhotoHighlight?
    var stableLocation: CLLocationCoordinate2D?
    var liveTrack: LiveTrackSnapshot = .empty
    var liveHistoryCoordinates: [LiveTrackMeasurementKey: CoordinateValue] = [:]
    var reduceMotion = false
    var showPhotos: Bool
    var showDots: Bool
    var showLines: Bool
    var showWorkouts: Bool
    var trackStyle = TrackStyle()
    var themeColor: UIColor
    var contentToken: Int
    var renderedTrajectoryRevision: Int? = nil
    var markerToken: Int
    var mapType: String
    var globeMode: Bool
    var customSource: CustomMapSource?
    var camera: MapCameraCommand
    var onCameraMoved: (CLLocationCoordinate2D) -> Void
    var onRegionChanged: (MKCoordinateRegion) -> Void
    var onTap: (CLLocationCoordinate2D) -> Void
    var onMarkerTap: (PhotoCluster) -> Void
    var onHighlightedPhotoTap: (String) -> Void
    var onDoubleTap: () -> Void
    var onHeadingChanged: (Bool) -> Void = { _ in }
    var nativeSystem: CoordinateReferenceSystem = .wgs84
    var calibrationLocations: [MapLocationObservation] = []
    var calibrationEnabled = false
    var onNativeSystemChanged: (CoordinateReferenceSystem) -> Void = { _ in }

    fileprivate var dotsActive: Bool { showDots && trackStyle.mode.drawsDots }
    fileprivate var linesActive: Bool { showLines && trackStyle.mode.drawsLines }
    fileprivate var workoutsActive: Bool { showWorkouts && trackStyle.mode.drawsLines }
    fileprivate var coverageKind: TrackCoverageKind? {
        switch trackStyle.mode {
        case .heatmap: .heatmap
        case .fog: .fog
        case .dots, .lines: nil
        }
    }

    fileprivate var usesNativeBasemap: Bool {
        !mapType.hasPrefix("custom:") && mapType != "topographic"
    }

    fileprivate var presentationSystem: CoordinateReferenceSystem {
        MapCoordinatePresentation.targetSystem(
            mapType: mapType,
            customSourceSystem: customSource?.coordinateReferenceSystem,
            nativeSystem: nativeSystem)
    }

    fileprivate func displayedCoordinate(
        _ coordinate: CLLocationCoordinate2D
    ) -> CLLocationCoordinate2D {
        let value = MapCoordinatePresentation.display(
            CoordinateValue(latitude: coordinate.latitude,
                            longitude: coordinate.longitude),
            targetSystem: presentationSystem)
        return CLLocationCoordinate2D(latitude: value.latitude, longitude: value.longitude)
    }

    fileprivate func canonicalCoordinate(
        _ coordinate: CLLocationCoordinate2D
    ) -> CLLocationCoordinate2D {
        let value = MapCoordinatePresentation.canonical(
            CoordinateValue(latitude: coordinate.latitude,
                            longitude: coordinate.longitude),
            sourceSystem: presentationSystem)
        return CLLocationCoordinate2D(latitude: value.latitude, longitude: value.longitude)
    }

    fileprivate func displayedRegion(_ region: MKCoordinateRegion) -> MKCoordinateRegion {
        MKCoordinateRegion(center: displayedCoordinate(region.center), span: region.span)
    }

    fileprivate func canonicalRegion(_ region: MKCoordinateRegion) -> MKCoordinateRegion {
        MKCoordinateRegion(center: canonicalCoordinate(region.center), span: region.span)
    }

    func makeCoordinator() -> MapCoordinator { MapCoordinator(self) }

    static func dismantleUIView(_ mapView: MKMapView, coordinator: MapCoordinator) {
        coordinator.stopAnimations()
        coordinator.cancelPendingRoutePresentation(on: mapView)
        mapView.delegate = nil
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        context.coordinator.attachLifecycle(to: mapView)
        mapView.backgroundColor = MapBasePresentation.loadingBackground
        mapView.preferredConfiguration = MapBasePresentation.standardConfiguration(globeMode: false)
        mapView.pointOfInterestFilter = .excludingAll
        mapView.showsBuildings = MapBasePresentation.showsBuildings(for: mapType)
        mapView.showsTraffic = false
        mapView.showsCompass = false
        mapView.overrideUserInterfaceStyle = .dark
        mapView.showsUserLocation = false
        #if DEBUG
        MapDebugLog.log("makeUIView 创建 (frame=\(mapView.bounds.size))")
        #endif
        let dimLayer = UIView(frame: mapView.bounds)
        dimLayer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimLayer.backgroundColor = UIColor.black.withAlphaComponent(0.32)
        dimLayer.isUserInteractionEnabled = false
        dimLayer.isHidden = true
        mapView.addSubview(dimLayer)
        context.coordinator.dimLayer = dimLayer
        let single = UITapGestureRecognizer(target: context.coordinator,
                                            action: #selector(MapCoordinator.handleTap(_:)))
        let chromeShortcut = UITapGestureRecognizer(target: context.coordinator,
                                                    action: #selector(MapCoordinator.handleChromeShortcut(_:)))
        chromeShortcut.numberOfTouchesRequired = 2
        single.require(toFail: chromeShortcut)
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(MapCoordinator.noteUserGesture(_:)))
        let pinch = UIPinchGestureRecognizer(target: context.coordinator,
                                             action: #selector(MapCoordinator.noteUserGesture(_:)))
        for g in [single, chromeShortcut, pan, pinch] {
            g.delegate = context.coordinator
            mapView.addGestureRecognizer(g)
        }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        let c = context.coordinator
        let recordingDiagnostics = RecordingDiagnostics.shared
        var mapTraceID: String?
        let mapRequestUptime = ProcessInfo.processInfo.systemUptime
        var mapDiagnosticValues: [String: Double] = [:]
        if UserDefaults.standard.bool(forKey: "bgFootprints"),
           recordingDiagnostics.admitSample(key: "mapApply") {
            mapTraceID = "map-" + UUID().uuidString
            mapDiagnosticValues = ["contentToken": Double(contentToken),
                "routeCount": Double(routes.count), "dotCount": Double(dots.count),
                "renderedTrajectoryRevision": Double(renderedTrajectoryRevision ?? -1),
                "availableTrajectoryRevision": Double(DataRevisionStore.snapshot().trajectory)]
            recordingDiagnostics.record("mapRequested", batchID: mapTraceID, values: mapDiagnosticValues,
                labels: ["presentationSystem": presentationSystem.rawValue])
        }
        #if DEBUG
        let diagnosticStarted = CACurrentMediaTime()
        let mutationsBeforeUpdate = c.diagnosticMutationCount
        PerformanceDiagnostics.event("FootprintMapView.updateUIView")
        defer {
            PerformanceDiagnostics.recordDuration(
                "FootprintMapView.updateUIView",
                milliseconds: (CACurrentMediaTime() - diagnosticStarted) * 1_000,
                mainThread: true)
            if c.diagnosticMutationCount == mutationsBeforeUpdate {
                PerformanceDiagnostics.count("MapKit.updateUIView.noMutation")
            } else {
                PerformanceDiagnostics.count("MapKit.updateUIView.withMutation")
            }
        }
        #endif
        c.parent = self
        let styleChanged = c.styleBox.set(trackStyle)
        if c.lastPresentationSystem != presentationSystem {
            let previousSystem = c.lastPresentationSystem
            let center = mapView.centerCoordinate
            let canonical = MapCoordinatePresentation.canonical(
                CoordinateValue(latitude: center.latitude, longitude: center.longitude),
                sourceSystem: previousSystem)
            let displayed = MapCoordinatePresentation.display(
                canonical, targetSystem: presentationSystem)
            c.lastPresentationSystem = presentationSystem
            if mapView.userTrackingMode == .none {
                mapView.setCenter(CLLocationCoordinate2D(
                    latitude: displayed.latitude, longitude: displayed.longitude), animated: false)
            }
        }
        c.updateReviewHighlight(on: mapView, highlight: highlightedPhoto,
                                coordinate: highlightedPhoto.map {
                                    displayedCoordinate(CLLocationCoordinate2D(
                                        latitude: $0.latitude, longitude: $0.longitude))
                                })

        if camera != c.lastCamera {
            c.lastCamera = camera
            switch camera {
            case .none: break
            case .region(let region, let animated):
                #if DEBUG
                MapDebugLog.log("camera→region 中心(\(String(format: "%.3f", region.center.latitude)),\(String(format: "%.3f", region.center.longitude))) 跨度(\(String(format: "%.2f", region.span.latitudeDelta))) 动画=\(animated)")
                #endif
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                mapView.setRegion(displayedRegion(region), animated: animated)
            case .follow(let coord, let animated):
                #if DEBUG
                MapDebugLog.log("camera→follow 中心(\(String(format: "%.4f", coord.latitude)),\(String(format: "%.4f", coord.longitude))) 动画=\(animated)")
                #endif
                if c.requiresNativeCalibration, mapView.userLocation.location != nil {
                    mapView.showsUserLocation = true
                    mapView.setUserTrackingMode(.follow, animated: animated)
                } else {
                    if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                    }
                    mapView.setCenter(displayedCoordinate(coord), animated: animated)
                }
            case .center(let coord, let animated):
                #if DEBUG
                MapDebugLog.log("camera→center 中心(\(String(format: "%.4f", coord.latitude)),\(String(format: "%.4f", coord.longitude))) 动画=\(animated)")
                #endif
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                mapView.setCenter(displayedCoordinate(coord), animated: animated)
            case .userTracking(let followHeading, let animated):
                mapView.showsUserLocation = true
                mapView.setUserTrackingMode(followHeading ? .followWithHeading : .follow,
                                            animated: animated)
            case .pitch(let pitch, let animated):
                let next = mapView.camera.copy() as! MKMapCamera
                next.pitch = min(max(pitch, 0), 70)
                mapView.setCamera(next, animated: animated)
            case .north(let animated):
                let next = mapView.camera.copy() as! MKMapCamera
                next.heading = 0
                mapView.setCamera(next, animated: animated)
            }
        }

        c.updateEstimatedRoutes(on: mapView, routes: estimatedRoutes, visible: linesActive)
        c.updateStableLocation(
            on: mapView, coordinate: stableLocation.map(displayedCoordinate))
        c.calibrateNativeSystem(on: mapView)

        if contentToken != c.lastContentToken {
            c.lastContentToken = contentToken
            c.lastShowDots = dotsActive
            c.lastShowLines = linesActive
            c.lastShowWorkouts = workoutsActive
            c.lastCoverageSignature = coverageSignature
            c.lastShowPhotos = showPhotos
            let expectedToken = contentToken
            let historyCoordinates = liveHistoryCoordinates
            reconcileRoutePresentation(on: mapView, context: c) { [weak mapView, weak c] in
                guard let mapView, let c, c.lastContentToken == expectedToken else { return }
                replaceDotsOverlay(on: mapView, context: c)
                replaceCoverageOverlay(on: mapView, context: c)
                c.committedLiveHistoryCoordinates = historyCoordinates
                c.updateLiveTrack(on: mapView)
                replacePhotoAnnotations(on: mapView, context: c)
                if daySnapshotReady, !c.didReportDayPresentation, let dayReadStartedUptime {
                    c.didReportDayPresentation = true
                    let seconds = max(0, ProcessInfo.processInfo.systemUptime - dayReadStartedUptime)
                    var dayValues = ["durationSeconds": seconds,
                        "routeCount": Double(routes.count + workoutRoutes.count), "dotCount": Double(dots.count)]
                    if let appElapsed = MapStartupDiagnostics.shared.elapsedSeconds() { dayValues["sinceAppInitSeconds"] = appElapsed }
                    recordingDiagnostics.record("mapDayPresented", values: dayValues)
                    DispatchQueue.main.async { onDayPresented?(seconds) }
                }
                if let mapTraceID {
                    var values = mapDiagnosticValues
                    values["mapUpdateToApplySeconds"] = max(0,
                        ProcessInfo.processInfo.systemUptime - mapRequestUptime)
                    recordingDiagnostics.record("mapApplied", batchID: mapTraceID, values: values,
                        labels: ["presentationSystem": presentationSystem.rawValue])
                }
            }
        } else {
            if dotsActive != c.lastShowDots {
                c.lastShowDots = dotsActive
                replaceDotsOverlay(on: mapView, context: c)
            }
            if linesActive != c.lastShowLines {
                c.lastShowLines = linesActive
                setHistoricalLinesVisible(linesActive, on: mapView, context: c)
            }
            if workoutsActive != c.lastShowWorkouts {
                c.lastShowWorkouts = workoutsActive
                setWorkoutLinesVisible(workoutsActive, on: mapView, context: c)
            }
            if coverageSignature != c.lastCoverageSignature {
                c.lastCoverageSignature = coverageSignature
                replaceCoverageOverlay(on: mapView, context: c)
            }
            if showPhotos != c.lastShowPhotos {
                c.lastShowPhotos = showPhotos
                replacePhotoAnnotations(on: mapView, context: c)
            }
        }

        if styleChanged { c.restyleOverlays(on: mapView) }

        let mapConfigurationKey = [mapType, globeMode ? "globe" : "flat",
                                   customSource?.id.uuidString ?? "missing",
                                   customSource?.urlTemplate ?? "",
                                   presentationSystem.rawValue].joined(separator: "|")
        if mapConfigurationKey != c.lastMapConfigurationKey {
            c.lastMapConfigurationKey = mapConfigurationKey
            let isSatellite = mapType == "satellite"
            let isQuiet = mapType == MapBasePresentation.quietMapType
            c.dimLayer?.isHidden = !isSatellite
            c.setQuietWashVisible(isQuiet, on: mapView)
            mapView.backgroundColor = MapBasePresentation.loadingBackground
            mapView.showsBuildings = MapBasePresentation.showsBuildings(for: mapType)
            mapView.showsTraffic = false
            mapView.pointOfInterestFilter = .excludingAll
            if let previous = c.baseTileOverlay {
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.overlays.remove")
                c.diagnosticMutationCount += 1
                #endif
                mapView.removeOverlay(previous)
                c.baseTileOverlay = nil
            }
            if mapType == "topographic", let template = TopographicMapConfiguration.tileURLTemplate {
                mapView.preferredConfiguration = MapBasePresentation.standardConfiguration(
                    globeMode: globeMode
                )
                let tiles = MKTileOverlay(urlTemplate: template)
                tiles.canReplaceMapContent = true
                tiles.minimumZ = 0
                tiles.maximumZ = 20
                c.baseTileOverlay = tiles
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.overlays.add")
                c.diagnosticMutationCount += 1
                #endif
                mapView.addOverlay(tiles, level: .aboveRoads)

            } else if mapType.hasPrefix("custom:"), let customSource {
                mapView.preferredConfiguration = MapBasePresentation.standardConfiguration(
                    globeMode: globeMode
                )
                let tiles = ConfiguredTileOverlay(source: customSource)
                c.baseTileOverlay = tiles
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.overlays.add")
                c.diagnosticMutationCount += 1
                #endif
                mapView.addOverlay(tiles, level: .aboveRoads)
            } else if isSatellite {
                mapView.preferredConfiguration = MKImageryMapConfiguration()
            } else {
                mapView.preferredConfiguration = MapBasePresentation.standardConfiguration(
                    globeMode: globeMode
                )
            }
            let typeName = mapType == "topographic" ? "等高线" :
                (mapType.hasPrefix("custom:") ? "自定义" :
                    (isSatellite ? "卫星" : (isQuiet ? "静谧" : "标准")))
            appLog.info("[Map] 配置切换 → \(typeName)")
        }

        if markerToken != c.lastMarkerToken {
            c.lastMarkerToken = markerToken
            replacePhotoAnnotations(on: mapView, context: c)
        }
        c.updateLiveTrack(on: mapView)
    }

    private func replaceDotsOverlay(on mapView: MKMapView, context c: MapCoordinator) {
        if let old = c.dotsOverlay {
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.overlays.remove")
            c.diagnosticMutationCount += 1
            #endif
            mapView.removeOverlay(old)
            c.dotsOverlay = nil
        }
        guard dotsActive, !dots.isEmpty else { return }
        let overlay = FootprintDotsOverlay(dots: dots)
        c.dotsOverlay = overlay
        #if DEBUG
        PerformanceDiagnostics.count("MapKit.overlays.add")
        c.diagnosticMutationCount += 1
        #endif
        mapView.addOverlay(overlay, level: .aboveLabels)
    }

    fileprivate var coverageSignature: [Int] {
        [coverageKind.map { $0 == .heatmap ? 1 : 2 } ?? 0,
         showDots ? 1 : 0, showLines ? 1 : 0, showWorkouts ? 1 : 0]
    }

    private func replaceCoverageOverlay(on mapView: MKMapView, context c: MapCoordinator) {
        c.coverageTask?.cancel()
        c.coverageTask = nil
        c.coverageGeneration += 1
        let generation = c.coverageGeneration
        if let old = c.coverageOverlay {
            mapView.removeOverlay(old)
            c.coverageOverlay = nil
        }
        guard let kind = coverageKind else { return }
        var entries: [GroupedRouteEntry] = []
        func append(_ lines: [RouteLine]) {
            for route in lines {
                entries.append(GroupedRouteEntry(
                    state: MapRoutePresentationState(id: route.id, fingerprint: route.contentFingerprint),
                    geometry: route.renderGeometry, style: .today))
            }
        }
        if showLines { append(routes) }
        if showWorkouts { append(workoutRoutes) }
        let dotInput = showDots ? dots : []
        c.coverageTask = Task { @MainActor [weak mapView, weak c] in
            let preparation = Task.detached(priority: .userInitiated) {
                TrackCoverageOverlay(
                    kind: kind, routes: GroupedRouteOverlay(entries: entries, tag: 0),
                    dots: FootprintDotsOverlay(dots: dotInput))
            }
            let overlay = await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            guard !Task.isCancelled, let mapView, let c,
                  c.coverageGeneration == generation else { return }
            c.coverageOverlay = overlay
            mapView.addOverlay(overlay, level: .aboveRoads)
        }
    }

    private func replacePhotoAnnotations(on mapView: MKMapView, context c: MapCoordinator) {
        let existing = mapView.annotations.compactMap { $0 as? PhotoClusterAnnotation }
        guard showPhotos else {
            if !existing.isEmpty {
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.annotations.remove", by: existing.count)
                c.diagnosticMutationCount += existing.count
                #endif
                mapView.removeAnnotations(existing)
            }
            return
        }
        let desired = markers.map {
            PhotoClusterAnnotation(cluster: $0, displaySystem: presentationSystem)
        }
        var keptByID: [String: PhotoClusterAnnotation] = [:]
        var toRemove: [PhotoClusterAnnotation] = []
        for annotation in existing {
            if keptByID[annotation.cluster.id] == nil {
                keptByID[annotation.cluster.id] = annotation
            } else {
                toRemove.append(annotation)
            }
        }
        var toAdd: [PhotoClusterAnnotation] = []
        var retainedIDs = Set<String>()
        for annotation in desired {
            let id = annotation.cluster.id
            if let old = keptByID[id], !retainedIDs.contains(id),
               old.cluster.hasSameContent(as: annotation.cluster),
               old.coordinate.latitude == annotation.coordinate.latitude,
               old.coordinate.longitude == annotation.coordinate.longitude {
                retainedIDs.insert(id)
            } else {
                toAdd.append(annotation)
            }
        }
        toRemove += keptByID.values.filter { !retainedIDs.contains($0.cluster.id) }
        if !toRemove.isEmpty {
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.annotations.remove", by: toRemove.count)
            c.diagnosticMutationCount += toRemove.count
            #endif
            mapView.removeAnnotations(toRemove)
        }
        if !toAdd.isEmpty {
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.annotations.add", by: toAdd.count)
            c.diagnosticMutationCount += toAdd.count
            #endif
            mapView.addAnnotations(toAdd)
        }
        c.updatePhotoMarkerSizes(on: mapView)
    }

    private func desiredRoutePresentations() -> [DesiredRoutePresentation] {
        var result: [DesiredRoutePresentation] = []
        result.reserveCapacity(routes.count + workoutRoutes.count)
        for route in routes {
            let style = route.isToday ? ProfessionalLineStyle.today
                : ProfessionalLineStyle.history(freq: route.freq)
            result.append(DesiredRoutePresentation(
                state: MapRoutePresentationState(
                    id: route.id,
                    fingerprint: presentationFingerprint(route: route, style: style)),
                geometry: route.renderGeometry, style: style, visible: linesActive,
                modeSpans: route.modeSpans))
        }
        for route in workoutRoutes {
            let base = route.isToday ? ProfessionalLineStyle.today
                : ProfessionalLineStyle.history(freq: 3)
            let style = ProfessionalLineStyle(tag: 3, casing: base.casing, glow: base.glow,
                                              core: base.core, accent: base.accent)
            result.append(DesiredRoutePresentation(
                state: MapRoutePresentationState(
                    id: route.id,
                    fingerprint: presentationFingerprint(route: route, style: style)),
                geometry: route.renderGeometry, style: style, visible: workoutsActive,
                modeSpans: route.modeSpans))
        }
        return result
    }

    private static let routeGroupShardSize = 64

    private func desiredRouteGroups(
        from routes: [DesiredRoutePresentation]
    ) -> [DesiredRouteGroup] {
        var result: [DesiredRouteGroup] = []
        for tag in [0, 3] {
            let matching = routes.filter { $0.style.tag == tag }
            guard !matching.isEmpty else { continue }
            let entries = matching.map {
                GroupedRouteEntry(state: $0.state, geometry: $0.geometry, style: $0.style,
                                  modeSpans: $0.modeSpans)
            }
            let visible = matching.first?.visible ?? true
            var shard = 0
            var start = 0
            while start < entries.count {
                let end = min(start + Self.routeGroupShardSize, entries.count)
                let slice = Array(entries[start..<end])
                var fingerprint: UInt64 = 14_695_981_039_346_656_037
                for entry in slice {
                    fingerprint ^= entry.state.fingerprint
                    fingerprint &*= 1_099_511_628_211
                }
                result.append(DesiredRouteGroup(
                    state: MapRoutePresentationState(
                        id: "route-group:\(tag):\(shard)", fingerprint: fingerprint),
                    entries: slice, tag: tag, visible: visible))
                shard += 1
                start = end
            }
        }
        return result
    }

    private func presentationFingerprint(route: RouteLine,
                                         style: ProfessionalLineStyle) -> UInt64 {
        var value = route.contentFingerprint
        func mix(_ component: UInt64) {
            value ^= component
            value &*= 1_099_511_628_211
        }
        for stroke in [style.casing, style.glow, style.core] {
            mix(Double(stroke.alpha).bitPattern)
            mix(Double(stroke.width).bitPattern)
        }
        mix(UInt64(style.accent.rawValue))
        for span in route.modeSpans {
            mix(span.start.bitPattern)
            mix(span.end.bitPattern)
            mix(UInt64(span.mode.rawValue.utf8.reduce(0) { $0 &* 31 &+ UInt64($1) }))
        }
        mix(UInt64(bitPattern: Int64(themeColor.hash)))
        return value
    }

    private func reconcileRoutePresentation(
        on mapView: MKMapView,
        context c: MapCoordinator,
        completion: @escaping @MainActor () -> Void
    ) {
        let desiredRoutes = desiredRoutePresentations()
        let desiredGroups = desiredRouteGroups(from: desiredRoutes)
        let routeDiff = MapPresentationDiff.make(
            current: c.routeStates, desired: desiredRoutes.map(\.state))
        let currentGroupStates = c.routeGroupOrder.compactMap {
            c.routeGroupPresentations[$0]?.state
        }
        let groupDiff = MapPresentationDiff.make(
            current: currentGroupStates, desired: desiredGroups.map(\.state))
        #if DEBUG
        PerformanceDiagnostics.count("MapPresentation.diff.calls")
        PerformanceDiagnostics.count("MapPresentation.diff.added", by: routeDiff.added.count)
        PerformanceDiagnostics.count("MapPresentation.diff.removed", by: routeDiff.removed.count)
        PerformanceDiagnostics.count("MapPresentation.diff.changed", by: routeDiff.changed.count)
        PerformanceDiagnostics.count("MapPresentation.diff.unchanged", by: routeDiff.unchanged.count)
        PerformanceDiagnostics.count(
            "MapPresentation.logicalRouteCount", by: desiredRoutes.count)
        PerformanceDiagnostics.count(
            "MapPresentation.expectedOverlayCount", by: desiredGroups.count)
        PerformanceDiagnostics.count(
            "MapPresentation.expectedPolylineCount",
            by: MapOverlayAmplificationPolicy.polylineCount(
                forLogicalRouteCount: desiredRoutes.count))
        #endif

        let changedGroupIDs = Set(groupDiff.changed)
        let removedGroupIDs = Set(groupDiff.removed)
        let stagedDesired = desiredGroups.filter {
            c.routeGroupPresentations[$0.state.id] == nil
                || changedGroupIDs.contains($0.state.id)
        }

        c.cancelPendingRoutePresentation(on: mapView)
        guard !stagedDesired.isEmpty || !removedGroupIDs.isEmpty else {
            for item in desiredGroups {
                guard var existing = c.routeGroupPresentations[item.state.id] else { continue }
                existing.visible = item.visible
                c.routeGroupPresentations[item.state.id] = existing
                mapView.renderer(for: existing.overlay)?.alpha = item.visible ? 1 : 0
            }
            c.routeStates = desiredRoutes.map(\.state)
            c.routeGroupOrder = desiredGroups.map(\.state.id)
            completion()
            return
        }

        c.routePresentationGeneration += 1
        let generation = c.routePresentationGeneration
        c.routePresentationTask = Task { @MainActor [weak mapView, weak c] in
            guard let mapView, let c else { return }
            var staged: [String: PresentedRouteGroup] = [:]
            staged.reserveCapacity(stagedDesired.count)
            let desiredOrder = desiredGroups.map(\.state.id)

            for item in stagedDesired {
                guard !Task.isCancelled, c.routePresentationGeneration == generation else { return }
                let preparation = Task.detached(priority: .userInitiated) {
                    GroupedRouteOverlay(entries: item.entries, tag: item.tag)
                }
                let overlay = await withTaskCancellationHandler {
                    await preparation.value
                } onCancel: {
                    preparation.cancel()
                }
                guard !Task.isCancelled, c.routePresentationGeneration == generation else { return }
                let started = CACurrentMediaTime()
                let identifier = ObjectIdentifier(overlay)
                c.pendingRouteGroupOverlayIDs.insert(identifier)
                let presented = PresentedRouteGroup(
                    state: item.state, overlay: overlay, visible: item.visible)
                staged[item.state.id] = presented
                c.pendingRouteGroupPresentations[item.state.id] = presented
                c.insertRouteGroupOverlay(
                    overlay, groupID: item.state.id,
                    desiredGroupOrder: desiredOrder, on: mapView)
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.routeOverlay.create")
                PerformanceDiagnostics.count(
                    "GroupedRouteOverlay.logicalRoutes", by: item.entries.count)
                PerformanceDiagnostics.count("MapKit.overlays.add")
                PerformanceDiagnostics.count("MapKit.overlayBatches")
                c.diagnosticMutationCount += 1
                PerformanceDiagnostics.recordDuration(
                    "MapKit.overlayBatch.mainThread",
                    milliseconds: (CACurrentMediaTime() - started) * 1_000,
                    mainThread: true)
                #endif
                await Task.yield()
            }

            guard !Task.isCancelled, c.routePresentationGeneration == generation else { return }
            let obsolete = (removedGroupIDs.union(changedGroupIDs)).compactMap {
                c.routeGroupPresentations[$0]?.overlay
            }
            UIView.performWithoutAnimation {
                if !obsolete.isEmpty { mapView.removeOverlays(obsolete) }

                var next: [String: PresentedRouteGroup] = [:]
                next.reserveCapacity(desiredGroups.count)
                for item in desiredGroups {
                    if let replacement = staged[item.state.id] {
                        next[item.state.id] = replacement
                    } else if var existing = c.routeGroupPresentations[item.state.id] {
                        existing.visible = item.visible
                        next[item.state.id] = existing
                    }
                }
                c.routeGroupPresentations = next
                c.routeGroupOrder = desiredGroups.map(\.state.id)
                c.routeStates = desiredRoutes.map(\.state)
                for routeGroup in next.values {
                    c.pendingRouteGroupOverlayIDs.remove(ObjectIdentifier(routeGroup.overlay))
                    mapView.renderer(for: routeGroup.overlay)?.alpha = routeGroup.visible ? 1 : 0
                }
                c.pendingRouteGroupPresentations.removeAll()
            }
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.overlays.remove", by: obsolete.count)
            c.diagnosticMutationCount += obsolete.count
            #endif
            c.routePresentationTask = nil
            completion()
            appLog.info("[Map] 空间索引提交：新增=\(routeDiff.added.count) 变更=\(routeDiff.changed.count) 删除=\(routeDiff.removed.count) 保留=\(routeDiff.unchanged.count) overlays=\(desiredGroups.count)")
        }
    }
    private func setWorkoutLinesVisible(_ visible: Bool, on mapView: MKMapView,
                                        context c: MapCoordinator) {
        for overlay in mapView.overlays where c.tag(of: overlay) == 3 {
            mapView.renderer(for: overlay)?.alpha = visible ? 1 : 0
        }
    }

    private func setHistoricalLinesVisible(_ visible: Bool, on mapView: MKMapView,
                                           context c: MapCoordinator) {
        for overlay in mapView.overlays where c.tag(of: overlay) == 0 {
            mapView.renderer(for: overlay)?.alpha = visible ? 1 : 0
        }
    }
}

private final class ReviewPhotoHighlightAnnotation: NSObject, MKAnnotation {
    dynamic var coordinate: CLLocationCoordinate2D
    let assetID: String
    let thumbnailPath: String?

    init(coordinate: CLLocationCoordinate2D, assetID: String, thumbnailPath: String?) {
        self.coordinate = coordinate
        self.assetID = assetID
        self.thumbnailPath = thumbnailPath
    }
}

private final class WeakReviewPhotoHighlightView: @unchecked Sendable {
    weak var value: ReviewPhotoHighlightAnnotationView?
    init(_ value: ReviewPhotoHighlightAnnotationView) { self.value = value }
}

private final class ReviewPhotoHighlightAnnotationView: MKAnnotationView {
    private let preview = UIImageView()
    private let stem = UIView()
    private let anchor = UIView()
    private var loadID = UUID()
    private var configuredAssetID: String?
    private var activationHandler: ((String) -> Void)?

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        bounds = CGRect(x: 0, y: 0, width: 64, height: 72)
        centerOffset = CGPoint(x: 0, y: -32)
        backgroundColor = .clear
        canShowCallout = false
        displayPriority = .required
        collisionMode = .rectangle
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "map-selected-review-photo"

        stem.frame = CGRect(x: 31, y: 49, width: 2, height: 15)
        stem.backgroundColor = .white
        addSubview(stem)
        anchor.frame = CGRect(x: 27, y: 62, width: 10, height: 10)
        anchor.backgroundColor = .white
        anchor.layer.cornerRadius = 5
        addSubview(anchor)
        preview.frame = CGRect(x: 6, y: 0, width: 52, height: 52)
        preview.layer.cornerRadius = 11
        preview.layer.masksToBounds = true
        preview.layer.borderWidth = 3
        preview.layer.borderColor = UIColor.white.cgColor
        preview.backgroundColor = UIColor(white: 0.19, alpha: 1)
        preview.tintColor = .white
        preview.contentMode = .scaleAspectFit
        addSubview(preview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ highlight: ReviewPhotoHighlightAnnotation,
                   onActivate: @escaping (String) -> Void) {
        annotation = highlight
        activationHandler = onActivate
        accessibilityLabel = NSLocalizedString("回顾照片位置", comment: "Selected review photo on map")
        accessibilityHint = NSLocalizedString("双击查看这张照片", comment: "Open selected review photo")
        guard configuredAssetID != highlight.assetID else { return }
        configuredAssetID = highlight.assetID
        preview.image = UIImage(systemName: "photo.fill")
        preview.contentMode = .scaleAspectFit
        let requestID = UUID()
        loadID = requestID
        let assetID = highlight.assetID
        let path = highlight.thumbnailPath
        let target = WeakReviewPhotoHighlightView(self)
        Task.detached(priority: .userInitiated) {
            var image = path.flatMap(UIImage.init(contentsOfFile:))
            if image == nil {
                image = await PhotoThumbnailGenerator.image(localID: assetID)
            }
            let loadedImage = image
            await MainActor.run {
                guard let view = target.value, view.loadID == requestID else { return }
                if let loadedImage {
                    view.preview.image = loadedImage
                    view.preview.contentMode = .scaleAspectFill
                }
            }
        }
    }

    override func accessibilityActivate() -> Bool {
        guard let assetID = configuredAssetID, let activationHandler else { return false }
        activationHandler(assetID)
        return true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadID = UUID()
        configuredAssetID = nil
        activationHandler = nil
        preview.image = nil
    }
}

private final class StableLocationAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
}

private final class StableLocationAnnotationView: MKAnnotationView {
    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        backgroundColor = .clear
        isOpaque = false
        canShowCallout = false
        displayPriority = .required
        collisionMode = .circle
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowPath = UIBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3)).cgPath
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let outer = rect.insetBy(dx: 3, dy: 3)
        context.setFillColor(UIColor.white.cgColor)
        context.fillEllipse(in: outer)
        context.setFillColor(UIColor.systemBlue.cgColor)
        context.fillEllipse(in: outer.insetBy(dx: 3, dy: 3))
    }
}

private struct PresentedRouteGroup {
    let state: MapRoutePresentationState
    let overlay: GroupedRouteOverlay
    var visible: Bool
}

final class MapCoordinator: NSObject, MKMapViewDelegate {
    var didReportDayPresentation = false
    var parent: FootprintMapView
    var lastPresentationSystem: CoordinateReferenceSystem
    var lastContentToken = -1
    var lastShowDots = true
    var lastShowLines = false
    var lastShowWorkouts = true
    var lastShowPhotos = true
    var lastMarkerToken = -1
    private(set) var liveTrackPresentation: LiveTrackMapPresentation?
    var committedLiveHistoryCoordinates: [LiveTrackMeasurementKey: CoordinateValue] = [:]
    var lastCamera: MapCameraCommand = .none
    var lastRegionTime = Date.distantPast
    var overlayStyles: [ObjectIdentifier: ProfessionalLineStyle] = [:]
    fileprivate var routeStates: [MapRoutePresentationState] = []
    fileprivate var routeGroupPresentations: [String: PresentedRouteGroup] = [:]
    fileprivate var routeGroupOrder: [String] = []
    fileprivate var pendingRouteGroupPresentations: [String: PresentedRouteGroup] = [:]
    fileprivate var pendingRouteGroupOverlayIDs: Set<ObjectIdentifier> = []
    var routePresentationGeneration = 0
    var routePresentationTask: Task<Void, Never>?
    var dotsOverlay: FootprintDotsOverlay?
    var coverageOverlay: TrackCoverageOverlay?
    var coverageTask: Task<Void, Never>?
    var coverageGeneration = 0
    var lastCoverageSignature: [Int] = []
    let styleBox = TrackStyleBox()
    private var estimatedOverlays: [EstimatedRoutePolyline] = []
    private var estimatedAnnotations: [EstimatedRouteLabelAnnotation] = []
    private var estimatedSignature: UInt64 = 0
    var dimLayer: UIView?
    var baseTileOverlay: MKTileOverlay?
    var quietWashOverlay: QuietMapWashOverlay?
    var lastMapConfigurationKey = ""
    private var reviewHighlight: ReviewPhotoHighlightAnnotation?
    private var stableLocationAnnotation: StableLocationAnnotation?
    private var stableLocationTarget: CLLocationCoordinate2D?
    private let stableLocationAnimator = MapFrameAnimator()
    private var nativeCalibration = NativeMapCoordinateCalibration()
    private var lastCalibrationDiagnosticAt = Date.distantPast
    private var lastCalibrationDiagnosticReason = ""
    var requiresNativeCalibration: Bool {
        parent.calibrationEnabled && parent.usesNativeBasemap
            && nativeCalibration.confirmedSystem == nil
    }

    private func showsNativeLocation(on mapView: MKMapView) -> Bool {
        mapView.userTrackingMode != .none || requiresNativeCalibration
    }
    let renderActivity = MapRenderActivity()
    private var lifecycleObservers: [NSObjectProtocol] = []
    #if DEBUG
    var diagnosticMutationCount = 0
    #endif

    init(_ parent: FootprintMapView) {
        self.parent = parent
        lastPresentationSystem = parent.presentationSystem
    }

    func setQuietWashVisible(_ visible: Bool, on mapView: MKMapView) {
        if !visible {
            if let quietWashOverlay {
                mapView.removeOverlay(quietWashOverlay)
                self.quietWashOverlay = nil
            }
            return
        }
        guard quietWashOverlay == nil else { return }

        let wash = QuietMapWashOverlay()
        let firstDataOverlay = mapView.overlays.first {
            $0 is FootprintDotsOverlay || $0 is GroupedRouteOverlay
                || $0 is ZoomAwareRouteOverlay || $0 is LiveTrackOverlay
        }
        if let firstDataOverlay {
            mapView.insertOverlay(wash, below: firstDataOverlay)
        } else {
            mapView.addOverlay(wash, level: .aboveLabels)
        }
        quietWashOverlay = wash
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attachLifecycle(to mapView: MKMapView) {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.stopAnimations() }
            let changed = self.renderActivity.setActive(false)
            #if DEBUG
            PerformanceDiagnostics.event(
                changed ? "MapRenderActivity.deactivate"
                    : "MapRenderActivity.deactivate.noop")
            #endif
        })
        let reactivate: @Sendable (Notification) -> Void = { [weak self, weak mapView] _ in
            MainActor.assumeIsolated {
                guard let self, let mapView else { return }
                guard self.renderActivity.setActive(true) else {
                    #if DEBUG
                    PerformanceDiagnostics.event("MapRenderActivity.reactivate.noop")
                    #endif
                    return
                }
                #if DEBUG
                PerformanceDiagnostics.event("MapRenderActivity.reactivate")
                PerformanceDiagnostics.count(
                    "MapRenderActivity.overlaysInvalidated",
                    by: mapView.overlays.count)
                #endif
                for overlay in mapView.overlays {
                    mapView.renderer(for: overlay)?.setNeedsDisplay()
                }
            }
        }
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main, using: reactivate))
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main, using: reactivate))
    }

    func updateEstimatedRoutes(on mapView: MKMapView, routes: [EstimatedRouteLine], visible: Bool) {
        let desired = visible ? routes : []
        var signature: UInt64 = 14_695_981_039_346_656_037
        for route in desired {
            signature ^= route.fingerprint
            signature &*= 1_099_511_628_211
            signature ^= route.isToday ? 0x9E37_79B9 : 0
            signature &*= 1_099_511_628_211
        }
        signature ^= UInt64(desired.count)
        guard signature != estimatedSignature else { return }
        estimatedSignature = signature
        if !estimatedOverlays.isEmpty { mapView.removeOverlays(estimatedOverlays) }
        if !estimatedAnnotations.isEmpty { mapView.removeAnnotations(estimatedAnnotations) }
        estimatedOverlays = desired.map { route in
            var coordinates = route.coordinates
            let polyline = EstimatedRoutePolyline(coordinates: &coordinates, count: coordinates.count)
            polyline.isSolid = route.isSolid
            polyline.isToday = route.isToday
            polyline.isMetro = route.isMetro
            return polyline
        }
        estimatedAnnotations = []
        if !estimatedOverlays.isEmpty { mapView.addOverlays(estimatedOverlays, level: .aboveLabels) }
    }

    func tag(of overlay: MKOverlay) -> Int {
        if overlay is LiveTrackOverlay { return 1 }
        if let routeGroup = overlay as? GroupedRouteOverlay { return routeGroup.tag }
        return overlayStyles[ObjectIdentifier(overlay)]?.tag ?? -1
    }

    func updateLiveTrack(on mapView: MKMapView) {
        let snapshot = parent.liveTrack.handingOff(to: committedLiveHistoryCoordinates)
        if liveTrackPresentation == nil, !snapshot.points.isEmpty {
            let presentation = LiveTrackMapPresentation(mapView: mapView, activity: renderActivity)
            liveTrackPresentation = presentation
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["FP_LIVE_TRACK_FIXTURE"] == "1" {
                LiveTrackFixtureMetrics.presentation = presentation
                LiveTrackFixtureMetrics.overlayCreations += 1
            }
            #endif
            mapView.addOverlay(presentation.overlay, level: .aboveLabels)
            #if DEBUG
            diagnosticMutationCount += 1
            PerformanceDiagnostics.count("MapKit.liveOverlay.create")
            #endif
        }
        liveTrackPresentation?.update(snapshot, system: parent.presentationSystem,
            color: parent.trackStyle.preset.today.uiColor,
            showDots: parent.dotsActive,
            showLines: parent.linesActive || (parent.coverageKind != nil && (parent.showLines || parent.showDots)),
            reduceMotion: parent.reduceMotion || UIAccessibility.isReduceMotionEnabled,
            convert: parent.displayedCoordinate)
    }

    func stopAnimations() {
        stableLocationAnimator.finish()
        liveTrackPresentation?.finishAnimation()
    }

    func cancelPendingRoutePresentation(on mapView: MKMapView) {
        routePresentationTask?.cancel()
        routePresentationTask = nil
        routePresentationGeneration += 1
        let overlays = pendingRouteGroupPresentations.values.map(\.overlay)
        if !overlays.isEmpty {
            mapView.removeOverlays(overlays)
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.overlays.remove", by: overlays.count)
            diagnosticMutationCount += overlays.count
            #endif
        }
        for overlay in overlays {
            let identifier = ObjectIdentifier(overlay)
            pendingRouteGroupOverlayIDs.remove(identifier)
        }
        pendingRouteGroupPresentations.removeAll()
    }

    fileprivate func insertRouteGroupOverlay(
        _ overlay: GroupedRouteOverlay, groupID: String,
        desiredGroupOrder: [String], on mapView: MKMapView
    ) {
        let followingGroupIDs = desiredGroupOrder.firstIndex(of: groupID).map {
            desiredGroupOrder.dropFirst($0 + 1)
        } ?? desiredGroupOrder.dropFirst(desiredGroupOrder.count)
        let nextRouteGroup = followingGroupIDs.lazy.compactMap { id in
            self.pendingRouteGroupPresentations[id]?.overlay
                ?? self.routeGroupPresentations[id]?.overlay
        }.first
        let foregroundData = mapView.overlays.first { candidate in
            tag(of: candidate) == 1 || tag(of: candidate) == 2
                || dotsOverlay.map {
                    ObjectIdentifier($0) == ObjectIdentifier(candidate)
                } == true
        }
        if let anchor = nextRouteGroup ?? foregroundData {
            mapView.insertOverlay(overlay, below: anchor)
        } else {
            mapView.addOverlay(overlay, level: .aboveLabels)
        }
    }

    func updateReviewHighlight(on mapView: MKMapView, highlight: MapPhotoHighlight?,
                               coordinate: CLLocationCoordinate2D?) {
        guard let highlight, let coordinate else {
            if let old = reviewHighlight {
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.annotations.remove")
                diagnosticMutationCount += 1
                #endif
                mapView.removeAnnotation(old)
            }
            reviewHighlight = nil
            return
        }
        if let old = reviewHighlight,
           old.assetID == highlight.assetID,
           abs(old.coordinate.latitude - coordinate.latitude) < 0.000001,
           abs(old.coordinate.longitude - coordinate.longitude) < 0.000001 { return }
        if let old = reviewHighlight {
            #if DEBUG
            PerformanceDiagnostics.count("MapKit.annotations.remove")
            diagnosticMutationCount += 1
            #endif
            mapView.removeAnnotation(old)
        }
        let annotation = ReviewPhotoHighlightAnnotation(
            coordinate: coordinate, assetID: highlight.assetID,
            thumbnailPath: highlight.thumbnailPath)
        reviewHighlight = annotation
        #if DEBUG
        PerformanceDiagnostics.count("MapKit.annotations.add")
        diagnosticMutationCount += 1
        #endif
        mapView.addAnnotation(annotation)
        mapView.selectAnnotation(annotation, animated: true)
    }

    func updateStableLocation(on mapView: MKMapView,
                              coordinate: CLLocationCoordinate2D?) {
        let usesNativeUserLocation = showsNativeLocation(on: mapView)
        mapView.showsUserLocation = usesNativeUserLocation
            || (parent.calibrationEnabled && parent.usesNativeBasemap)
        mapView.view(for: mapView.userLocation)?.isHidden = !usesNativeUserLocation

        guard !usesNativeUserLocation,
              let coordinate,
              CLLocationCoordinate2DIsValid(coordinate) else {
            stableLocationAnimator.finish()
            stableLocationTarget = nil
            if let old = stableLocationAnnotation {
                mapView.removeAnnotation(old)
                stableLocationAnnotation = nil
                #if DEBUG
                PerformanceDiagnostics.count("MapKit.annotations.remove")
                diagnosticMutationCount += 1
                #endif
            }
            return
        }

        if let annotation = stableLocationAnnotation {
            if parent.reduceMotion || UIAccessibility.isReduceMotionEnabled {
                stableLocationAnimator.finish()
            }
            guard stableLocationTarget.map({
                abs($0.latitude - coordinate.latitude) > 0.0000001
                    || abs($0.longitude - coordinate.longitude) > 0.0000001
            }) ?? true
            else { return }
            stableLocationTarget = coordinate
            stableLocationAnimator.cancel()
            let from = MKMapPoint(annotation.coordinate), to = MKMapPoint(coordinate)
            guard !parent.reduceMotion, !UIAccessibility.isReduceMotionEnabled,
                  renderActivity.isActive, from.distance(to: to) < 500 else {
                stableLocationAnimator.finish()
                annotation.coordinate = coordinate
                return
            }
            stableLocationAnimator.animate(framesPerSecond: mapView.window?.windowScene?.screen.maximumFramesPerSecond ?? 60) {
                [weak annotation] progress in
                annotation?.coordinate = MKMapPoint(
                    x: from.x + (to.x - from.x) * progress,
                    y: from.y + (to.y - from.y) * progress).coordinate
            }
            return
        }

        let annotation = StableLocationAnnotation(coordinate: coordinate)
        stableLocationAnnotation = annotation
        stableLocationTarget = coordinate
        mapView.addAnnotation(annotation)
        #if DEBUG
        PerformanceDiagnostics.count("MapKit.annotations.add")
        diagnosticMutationCount += 1
        #endif
    }

    func calibrateNativeSystem(on mapView: MKMapView,
                               nativeLocation: CLLocation? = nil, now: Date = Date()) {
        guard parent.calibrationEnabled, parent.usesNativeBasemap else {
            recordCalibrationDiagnostic("inactiveOrCustomMap", on: mapView, now: now)
            return
        }
        guard let native = nativeLocation ?? mapView.userLocation.location else {
            recordCalibrationDiagnostic("awaitingNativeLocation", on: mapView, now: now)
            return
        }
        guard let raw = parent.calibrationLocations.min(by: {
                  abs($0.timestamp.timeIntervalSince(native.timestamp))
                      < abs($1.timestamp.timeIntervalSince(native.timestamp))
              }) else {
            recordCalibrationDiagnostic("awaitingStandardLocation", on: mapView, now: now)
            return
        }
        let observation = MapLocationObservation(latitude: native.coordinate.latitude,
            longitude: native.coordinate.longitude, timestamp: native.timestamp,
            horizontalAccuracy: native.horizontalAccuracy)
        let system = nativeCalibration.observe(canonical: raw, native: observation, now: now)
        recordCalibrationDiagnostic(nativeCalibration.diagnostic, on: mapView, now: now,
            raw: raw, native: observation)
        guard let system else { return }
        NativeMapPresentationEvidence.record(system, now: now)
        Task { @MainActor [weak self] in
            guard let self, self.parent.usesNativeBasemap,
                  self.nativeCalibration.confirmedSystem == system else { return }
            self.parent.onNativeSystemChanged(system)
        }
    }

    private func recordCalibrationDiagnostic(_ reason: String, on mapView: MKMapView,
                                             now: Date, raw: MapLocationObservation? = nil,
                                             native: MapLocationObservation? = nil) {
        guard reason != lastCalibrationDiagnosticReason
                || now.timeIntervalSince(lastCalibrationDiagnosticAt) >= 5 else { return }
        lastCalibrationDiagnosticReason = reason
        lastCalibrationDiagnosticAt = now
        var values: [String: Any] = ["reason": reason,
            "checkedAt": now.timeIntervalSince1970,
            "standardSampleCount": parent.calibrationLocations.count,
            "enabled": parent.calibrationEnabled,
            "nativeBasemap": parent.usesNativeBasemap,
            "showsUserLocation": mapView.showsUserLocation,
            "trackingMode": mapView.userTrackingMode.rawValue,
            "appliedSystem": parent.presentationSystem.rawValue]
        func include(_ key: String, _ number: Double?) {
            if let number, number.isFinite { values[key] = number }
        }
        include("rawAgeSeconds", raw.map { now.timeIntervalSince($0.timestamp) })
        include("nativeAgeSeconds", native.map { now.timeIntervalSince($0.timestamp) })
        include("rawAccuracyMeters", raw?.horizontalAccuracy)
        include("nativeAccuracyMeters", native?.horizontalAccuracy)
        if let raw, let native {
            include("pairTimeDifferenceSeconds", abs(raw.timestamp.timeIntervalSince(native.timestamp)))
        }
        include("untransformedResidualMeters", nativeCalibration.rawResidualMeters)
        include("transformedResidualMeters", nativeCalibration.transformedResidualMeters)
        UserDefaults.standard.set(values, forKey: "nativeMapCalibrationDiagnostic")
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        mapView.view(for: userLocation)?.isHidden = !showsNativeLocation(on: mapView)
        calibrateNativeSystem(on: mapView, nativeLocation: userLocation.location)
    }

    func applyEstimatedStyle(to renderer: MKPolylineRenderer, for estimated: EstimatedRoutePolyline) {
        let track = styleBox.current
        let style = estimated.isToday ? ProfessionalLineStyle.today
            : ProfessionalLineStyle.history(freq: 2)
        var base = estimated.isToday ? track.preset.today.uiColor : track.preset.lineColor.uiColor
        if estimated.isMetro, track.usesModeColors {
            let metro = TravelMode.metro.color
            base = (estimated.isToday ? metro.mixed(with: TrackRGB(1, 1, 1), 0.3) : metro).uiColor
        }
        let hidden = estimated.isMetro && track.hiddenModes.contains(.metro)
        renderer.strokeColor = base.withAlphaComponent(hidden ? 0 :
            min(1, style.core.alpha * (estimated.isSolid ? 1 : 0.8) * CGFloat(track.alphaScale)))
        renderer.lineWidth = TrackPalette.screenWidth(style.core.width) * CGFloat(track.sizeScale)
        if !estimated.isSolid {
            renderer.lineDashPattern = [0.01, NSNumber(value: Double(renderer.lineWidth) * 2.4)]
        }
    }

    func restyleOverlays(on mapView: MKMapView) {
        for overlay in mapView.overlays {
            if let estimated = overlay as? EstimatedRoutePolyline {
                if let renderer = mapView.renderer(for: estimated) as? MKPolylineRenderer {
                    applyEstimatedStyle(to: renderer, for: estimated)
                }
            } else if overlay is FootprintDotsOverlay || overlay is GroupedRouteOverlay
                        || overlay is TrackCoverageOverlay {
                mapView.renderer(for: overlay)?.setNeedsDisplay()
            }
        }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let presentation = liveTrackPresentation, overlay === presentation.overlay {
            return presentation.renderer
        }
        if overlay is QuietMapWashOverlay {
            return QuietMapWashRenderer(overlay: overlay)
        }
        if let tiles = overlay as? MKTileOverlay {
            return MKTileOverlayRenderer(tileOverlay: tiles)
        }
        if let dots = overlay as? FootprintDotsOverlay {
            return FootprintDotsRenderer(
                overlay: dots, styleBox: styleBox, renderActivity: renderActivity)
        }
        if let coverage = overlay as? TrackCoverageOverlay {
            switch coverage.kind {
            case .heatmap:
                return TrackHeatRenderer(overlay: coverage, styleBox: styleBox,
                                         renderActivity: renderActivity)
            case .fog:
                return TrackFogRenderer(overlay: coverage, styleBox: styleBox,
                                        renderActivity: renderActivity)
            }
        }
        if let estimated = overlay as? EstimatedRoutePolyline {
            let renderer = MKPolylineRenderer(polyline: estimated)
            renderer.lineCap = .round
            renderer.lineJoin = .round
            applyEstimatedStyle(to: renderer, for: estimated)
            return renderer
        }
        if let routeGroup = overlay as? GroupedRouteOverlay {
            #if DEBUG
            PerformanceDiagnostics.count("GroupedRouteRenderer.create")
            #endif
            let renderer = GroupedRouteRenderer(
                overlay: routeGroup, themeColor: parent.themeColor, styleBox: styleBox,
                renderActivity: renderActivity)
            if pendingRouteGroupOverlayIDs.contains(ObjectIdentifier(overlay)) {
                renderer.alpha = 0
            } else if routeGroup.tag == 0 {
                renderer.alpha = parent.linesActive ? 1 : 0
            } else if routeGroup.tag == 3 {
                renderer.alpha = parent.workoutsActive ? 1 : 0
            }
            return renderer
        }
        if let routeOverlay = overlay as? ZoomAwareRouteOverlay {
            let style = overlayStyles[ObjectIdentifier(overlay)]
                ?? .make(alpha: 0.6, width: 2, tag: 0)
            let renderer = ProfessionalPolylineRenderer(
                routeOverlay: routeOverlay, style: style,
                themeColor: parent.themeColor,
                renderActivity: renderActivity)
            if style.tag == 0 {
                renderer.alpha = parent.showLines ? 1 : 0
            } else if style.tag == 3 {
                renderer.alpha = parent.showWorkouts ? 1 : 0
            }
            return renderer
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
        if annotation is MKUserLocation {
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: "NativeLocationCalibration")
                        as? MKUserLocationView)
                ?? MKUserLocationView(annotation: annotation, reuseIdentifier: "NativeLocationCalibration")
            view.annotation = annotation
            view.isHidden = !showsNativeLocation(on: mapView)
            return view
        }
        if annotation is StableLocationAnnotation {
            let reuseID = "StableLocation"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseID)
                        as? StableLocationAnnotationView)
                ?? StableLocationAnnotationView(annotation: annotation,
                                                reuseIdentifier: reuseID)
            view.annotation = annotation
            return view
        }
        if let estimated = annotation as? EstimatedRouteLabelAnnotation {
            let reuseID = "EstimatedRouteLabel"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseID)
                        as? EstimatedRouteLabelView)
                ?? EstimatedRouteLabelView(annotation: estimated, reuseIdentifier: reuseID)
            view.annotation = estimated
            view.configure(text: estimated.title ?? "")
            return view
        }
        if let highlight = annotation as? ReviewPhotoHighlightAnnotation {
            let reuseID = "ReviewPhotoHighlight"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseID)
                        as? ReviewPhotoHighlightAnnotationView)
                ?? ReviewPhotoHighlightAnnotationView(annotation: highlight, reuseIdentifier: reuseID)
            view.configure(highlight, onActivate: { [weak self] assetID in
                self?.parent.onHighlightedPhotoTap(assetID)
            })
            return view
        }
        guard let photo = annotation as? PhotoClusterAnnotation else { return nil }
        let reuseID = "PhotoClusterAnnotation"
        let view = (mapView.dequeueReusableAnnotationView(withIdentifier: reuseID)
                    as? PhotoClusterAnnotationView)
            ?? PhotoClusterAnnotationView(annotation: photo, reuseIdentifier: reuseID)
        view.configure(
            annotation: photo,
            size: PhotoClusterAnnotationView.markerSize(for: mapView.region.span.latitudeDelta),
            onActivate: { [weak self] cluster in self?.parent.onMarkerTap(cluster) }
        )
        return view
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard view.annotation is PhotoClusterAnnotation else { return }
        mapView.deselectAnnotation(view.annotation, animated: false)
    }

    func updatePhotoMarkerSizes(on mapView: MKMapView) {
        let size = PhotoClusterAnnotationView.markerSize(for: mapView.region.span.latitudeDelta)
        for annotation in mapView.annotations {
            (mapView.view(for: annotation) as? PhotoClusterAnnotationView)?.setMarkerSize(size)
        }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        updatePhotoMarkerSizes(on: mapView)
        let rotated = abs(mapView.camera.heading) > 1.5
        if rotated != lastReportedRotated {
            lastReportedRotated = rotated
            parent.onHeadingChanged(rotated)
        }
        let now = Date()
        if !userInteracting, now.timeIntervalSince(lastRegionTime) > 0.25 {
            lastRegionTime = now
            parent.onRegionChanged(parent.canonicalRegion(mapView.region))
        }
    }

    private(set) var userInteracting = false
    private var lastPanEndedAt = Date.distantPast
    private var activeGestures: Set<ObjectIdentifier> = []
    private var lastReportedRotated = false

    @objc func noteUserGesture(_ g: UIGestureRecognizer) {
        let gestureID = ObjectIdentifier(g)
        switch g.state {
        case .began, .changed:
            let wasInteracting = userInteracting
            activeGestures.insert(gestureID)
            userInteracting = !activeGestures.isEmpty
            if !wasInteracting, let mapView = g.view as? MKMapView {
                if mapView.userTrackingMode != .none {
                    mapView.setUserTrackingMode(.none, animated: false)
                }
                parent.onCameraMoved(parent.canonicalCoordinate(mapView.centerCoordinate))
            }
        case .ended, .cancelled, .failed:
            activeGestures.remove(gestureID)
            userInteracting = !activeGestures.isEmpty
            if !userInteracting, let mapView = g.view as? MKMapView {
                lastRegionTime = Date()
                parent.onCameraMoved(parent.canonicalCoordinate(mapView.centerCoordinate))
                parent.onRegionChanged(parent.canonicalRegion(mapView.region))
                updatePhotoMarkerSizes(on: mapView)
            }
            if g is UIPanGestureRecognizer {
                lastPanEndedAt = Date()
            }
        default: break
        }
    }

    @objc func handleChromeShortcut(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        parent.onDoubleTap()
    }

    @objc func handleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, let mapView = g.view as? MKMapView else { return }
        guard Date().timeIntervalSince(lastPanEndedAt) > 0.12 else { return }
        let loc = g.location(in: mapView)
        if let highlight = reviewHighlight,
           let view = mapView.view(for: highlight),
           view.frame.contains(loc) {
            parent.onHighlightedPhotoTap(highlight.assetID)
            return
        }
        if let hit = mapView.annotations.compactMap({ annotation -> (PhotoClusterAnnotation, CGFloat)? in
            guard let photo = annotation as? PhotoClusterAnnotation,
                  let view = mapView.view(for: annotation),
                  view.frame.insetBy(dx: -4, dy: -4).contains(loc) else { return nil }
            let center = CGPoint(x: view.frame.midX, y: view.frame.midY)
            return (photo, hypot(center.x - loc.x, center.y - loc.y))
        }).min(by: { $0.1 < $1.1 })?.0 {
            parent.onMarkerTap(hit.cluster)
            return
        }
        parent.onTap(parent.canonicalCoordinate(
            mapView.convert(loc, toCoordinateFrom: mapView)))
    }
}

extension MapCoordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
