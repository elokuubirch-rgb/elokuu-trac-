import MapKit
import UIKit

/// Runs only during a short transition. Frames never enter SwiftUI observation.
@MainActor
final class MapFrameAnimator: NSObject {
    @MainActor private final class Target: NSObject {
        weak var owner: MapFrameAnimator?
        @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
    }
    private var link: CADisplayLink?
    private let target = Target()
    private var startedAt: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0.24
    private var update: ((CGFloat) -> Void)?
    var isRunning: Bool { link != nil }
    #if DEBUG
    private(set) var frameIntervals: [Double] = []
    private var previousFrame: CFTimeInterval?
    #endif

    func animate(duration: CFTimeInterval = 0.24, framesPerSecond: Int = 60,
                 update: @escaping (CGFloat) -> Void) {
        finish()
        self.duration = duration
        self.update = update
        startedAt = CACurrentMediaTime()
        target.owner = self
        let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
        let rate = Float(max(30, framesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: rate, preferred: rate)
        self.link = link
        update(0)
        link.add(to: .main, forMode: .common)
    }

    func finish() {
        link?.invalidate()
        link = nil
        let last = update
        update = nil
        last?(1)
        #if DEBUG
        previousFrame = nil
        #endif
    }

    func cancel() {
        link?.invalidate()
        link = nil
        update = nil
        #if DEBUG
        previousFrame = nil
        #endif
    }

    private func tick(_ link: CADisplayLink) {
        let elapsed = max(0, link.targetTimestamp - startedAt)
        let progress = min(1, elapsed / duration)
        #if DEBUG
        if let previousFrame, frameIntervals.count < 1_000 {
            frameIntervals.append((link.timestamp - previousFrame) * 1_000)
        }
        previousFrame = link.timestamp
        #endif
        update?(CGFloat(1 - pow(1 - progress, 3)))
        if progress >= 1 { finish() }
    }

    deinit { link?.invalidate() }
}

final class LiveTrackOverlay: NSObject, MKOverlay {
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    // Fixed bounds let one overlay accept future positions without removal/re-addition.
    let boundingMapRect = MKMapRect.world
}

struct LiveTrackCurve {
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
    let pending: Bool

    func path(at progress: CGFloat) -> CGPath {
        func lerp(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * progress, y: a.y + (b.y - a.y) * progress)
        }
        let a = lerp(start, control1), b = lerp(control1, control2), c = lerp(control2, end)
        let d = lerp(a, b), e = lerp(b, c)
        let path = CGMutablePath()
        path.move(to: start)
        path.addCurve(to: lerp(d, e), control1: a, control2: d)
        return path
    }
}

/// Immutable CGPaths are prepared once per measurement; only the last edge grows per frame.
final class LiveTrackRenderer: MKOverlayRenderer {
    private struct Dot {
        let point: CGPoint
        let pending: Bool
        let arriving: Bool
    }
    private struct Drawing {
        var confirmed: CGPath?
        var pending: CGPath?
        var newEdge: LiveTrackCurve?
        var dots: [Dot] = []
        var latitude: Double = 0
        var color = UIColor.systemRed.cgColor
        var showDots = true
        var showLines = true
        var dotsVisible = false
        var progress: CGFloat = 1
    }
    private let lock = NSLock()
    private var drawing = Drawing()
    private let activity: MapRenderActivity
    #if DEBUG
    private var drawingDurations: [Double] = []
    var drawDurations: [Double] { lock.withLock { drawingDurations } }
    #endif

    init(overlay: LiveTrackOverlay, activity: MapRenderActivity) {
        self.activity = activity
        super.init(overlay: overlay)
    }

    func prepare(_ snapshot: LiveTrackSnapshot, color: UIColor, showDots: Bool,
                 showLines: Bool, animatedEdgeID: UUID?,
                 convert: (CLLocationCoordinate2D) -> CLLocationCoordinate2D) -> MKMapRect {
        let confirmed = CGMutablePath(), pending = CGMutablePath()
        let locations = snapshot.points.map { point -> MKMapPoint in
            let coordinate = point.presentationCoordinate.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            } ?? point.measurement.coordinate
            return MKMapPoint(convert(coordinate))
        }
        var next = Drawing()
        next.color = color.cgColor
        next.showDots = showDots
        next.showLines = showLines
        next.latitude = locations.last?.coordinate.latitude ?? 0
        var bounds = MKMapRect.null
        for location in locations {
            bounds = bounds.union(MKMapRect(x: location.x, y: location.y, width: 1, height: 1))
        }
        var start = 0
        while start < locations.count {
            var end = start + 1
            while end < locations.count && snapshot.points[end].segment == snapshot.points[start].segment {
                end += 1
            }
            let section = Array(locations[start..<end])
            let path = NaturalRoutePath.make(points: section, curved: true, convert: { self.point(for: $0) })
            var anchor = CGPoint.zero
            var index = start
            path?.applyWithBlock { element in
                let item = element.pointee
                if item.type == .moveToPoint { anchor = item.points[0]; return }
                guard item.type == .addCurveToPoint || item.type == .addLineToPoint else { return }
                index += 1
                let destination = item.type == .addCurveToPoint ? item.points[2] : item.points[0]
                let curve = LiveTrackCurve(start: anchor,
                    control1: item.type == .addCurveToPoint ? item.points[0] : anchor,
                    control2: item.type == .addCurveToPoint ? item.points[1] : destination,
                    end: destination, pending: !snapshot.points[index].isFinalized)
                if snapshot.points[index].id == animatedEdgeID {
                    next.newEdge = curve
                } else {
                    let target = curve.pending ? pending : confirmed
                    target.addPath(curve.path(at: 1))
                }
                anchor = destination
            }
            start = end
        }
        next.confirmed = confirmed
        next.pending = pending
        next.dots = snapshot.points.indices.compactMap { index in
            guard !snapshot.points[index].isHistoryAnchor else { return nil }
            return Dot(point: point(for: locations[index]), pending: !snapshot.points[index].isFinalized,
                       arriving: snapshot.points[index].id == animatedEdgeID)
        }
        lock.withLock {
            next.dotsVisible = drawing.dotsVisible
            drawing = next
        }
        return bounds
    }

    func setProgress(_ value: CGFloat, dirtyRect: MKMapRect) {
        lock.withLock { drawing.progress = value }
        if !dirtyRect.isNull { setNeedsDisplay(dirtyRect) }
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard activity.isActive, zoomScale > 0 else { return }
        #if DEBUG
        let started = CACurrentMediaTime()
        defer {
            lock.withLock {
                if drawingDurations.count < 2_000 { drawingDurations.append((CACurrentMediaTime() - started) * 1_000) }
            }
        }
        #endif
        let state = lock.withLock { () -> Drawing in
            let meters = MKMetersPerMapPointAtLatitude(drawing.latitude) / zoomScale
            drawing.dotsVisible = drawing.showDots && FootprintDotsRenderer.shouldShowDots(
                metersPerScreenPoint: meters, previouslyVisible: drawing.dotsVisible)
            return drawing
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect(for: mapRect))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(2.2 / zoomScale)
        context.setStrokeColor(state.color)
        if state.showLines {
            for (path, alpha) in [(state.confirmed, CGFloat(0.72)), (state.pending, CGFloat(0.45))] {
                guard let path else { continue }
                context.setAlpha(alpha)
                context.addPath(path)
                context.strokePath()
            }
            if let curve = state.newEdge {
                context.setAlpha(curve.pending ? 0.45 : 0.72)
                context.addPath(curve.path(at: state.progress))
                context.strokePath()
            }
        }
        if state.dotsVisible {
            context.setFillColor(state.color)
            let radius = 3.5 / zoomScale
            for dot in state.dots {
                context.setAlpha((dot.pending ? 0.58 : 1)
                    * (dot.arriving ? 0.35 + 0.65 * state.progress : 1))
                context.fillEllipse(in: CGRect(x: dot.point.x - radius, y: dot.point.y - radius,
                                              width: radius * 2, height: radius * 2))
            }
        }
    }
}

/// One native overlay for the whole bounded live projection, independent of history.
@MainActor
final class LiveTrackMapPresentation {
    let overlay = LiveTrackOverlay()
    let renderer: LiveTrackRenderer
    let animator = MapFrameAnimator()
    private weak var mapView: MKMapView?
    private let activity: MapRenderActivity
    private var previous = LiveTrackSnapshot.empty
    private var previousSystem: CoordinateReferenceSystem?
    private var previousColor: UIColor?
    private var previousDots: Bool?
    private var previousLines: Bool?
    private var bounds = MKMapRect.null
    #if DEBUG
    private(set) var updateDurations: [Double] = []
    var liveOverlayCount: Int { mapView?.overlays.filter { $0 is LiveTrackOverlay }.count ?? 0 }
    #endif

    init(mapView: MKMapView, activity: MapRenderActivity) {
        self.mapView = mapView
        self.activity = activity
        renderer = LiveTrackRenderer(overlay: overlay, activity: activity)
    }

    func update(_ snapshot: LiveTrackSnapshot, system: CoordinateReferenceSystem,
                color: UIColor, showDots: Bool, showLines: Bool, reduceMotion: Bool,
                convert: (CLLocationCoordinate2D) -> CLLocationCoordinate2D) {
        guard let mapView else { return }
        if reduceMotion || !activity.isActive { animator.finish() }
        guard snapshot != previous || previousSystem != system || previousColor != color
                || previousDots != showDots || previousLines != showLines else { return }
        #if DEBUG
        let started = CACurrentMediaTime()
        defer { if updateDurations.count < 2_000 { updateDurations.append((CACurrentMediaTime() - started) * 1_000) } }
        #endif
        animator.finish()
        let newest = snapshot.points.last
        let predecessor = snapshot.points.dropLast().last
        let oldNewest = previous.points.last
        let followsAnchor = predecessor != nil && (predecessor?.id == oldNewest?.id
            || (oldNewest == nil && predecessor?.isHistoryAnchor == true))
        let grows = newest != nil && newest?.id != oldNewest?.id
            && followsAnchor && predecessor?.segment == newest?.segment
            && previousSystem == system && showLines && !reduceMotion && activity.isActive
        let newBounds = renderer.prepare(snapshot, color: color, showDots: showDots,
            showLines: showLines, animatedEdgeID: grows ? newest?.id : nil, convert: convert)
        let screenPadding = mapView.visibleMapRect.width / max(1, mapView.bounds.width) * 12
        let curvePadding = 2 * MKMapPointsPerMeterAtLatitude(newest?.measurement.coordinate.latitude ?? 0)
        let padding = max(2, screenPadding + curvePadding)
        let dirty = newBounds.union(bounds).insetBy(dx: -padding, dy: -padding)
        bounds = newBounds
        previous = snapshot
        previousSystem = system
        previousColor = color
        previousDots = showDots
        previousLines = showLines
        renderer.setProgress(grows ? 0 : 1, dirtyRect: dirty)
        if grows, let newest, let predecessor {
            func position(_ point: LiveTrackPoint) -> MKMapPoint {
                let coordinate = point.presentationCoordinate.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                } ?? point.measurement.coordinate
                return MKMapPoint(convert(coordinate))
            }
            let a = position(predecessor), b = position(newest)
            let edgeRect = MKMapRect(x: min(a.x, b.x), y: min(a.y, b.y),
                width: max(1, abs(a.x - b.x)), height: max(1, abs(a.y - b.y)))
                .insetBy(dx: -padding, dy: -padding)
            animator.animate(framesPerSecond: mapView.window?.windowScene?.screen.maximumFramesPerSecond ?? 60) {
                [weak renderer] progress in renderer?.setProgress(progress, dirtyRect: edgeRect)
            }
        }
    }

    func finishAnimation() { animator.finish() }
}
