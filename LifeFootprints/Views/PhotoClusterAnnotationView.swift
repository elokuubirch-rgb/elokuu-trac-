import UIKit
import MapKit

final class PhotoClusterAnnotationView: MKAnnotationView {
    private static let glowCache = NSCache<NSNumber, UIImage>()
    private static let dotSide: CGFloat = 44
    private static let photoSide: CGFloat = 64

    private let glowView = UIImageView()
    private let dotLabel = UILabel()
    private let photoContainer = UIView()
    private let photoView = UIImageView()
    private let badge = UILabel()
    private var photoCluster: PhotoCluster?
    private var activationHandler: ((PhotoCluster) -> Void)?
    private var thumbnail: UIImage?
    private var loadID = UUID()
    private var isPhotoMode = false
    private var photoSize: CGFloat = 40
    private var collisionInset: CGFloat = 0

    override var alignmentRectInsets: UIEdgeInsets {
        UIEdgeInsets(top: collisionInset, left: collisionInset, bottom: collisionInset, right: collisionInset)
    }

    static func zoom(for mapView: MKMapView) -> Double {
        PhotoMarkerLogic.zoomLevel(longitudeSpan: mapView.region.span.longitudeDelta,
                                   viewWidth: Double(mapView.bounds.width))
    }

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        isOpaque = false
        collisionMode = .rectangle
        canShowCallout = false

        glowView.contentMode = .scaleAspectFit
        dotLabel.font = .systemFont(ofSize: 9, weight: .bold)
        dotLabel.textColor = .white
        dotLabel.textAlignment = .center
        dotLabel.adjustsFontSizeToFitWidth = true
        dotLabel.minimumScaleFactor = 0.6

        photoContainer.layer.shadowColor = UIColor.black.cgColor
        photoContainer.layer.shadowOpacity = 0.3
        photoContainer.layer.shadowRadius = 4
        photoContainer.layer.shadowOffset = CGSize(width: 0, height: 2)
        photoView.contentMode = .scaleAspectFill
        photoView.clipsToBounds = true
        photoView.layer.borderColor = UIColor.white.cgColor
        photoView.layer.borderWidth = 1.5
        photoContainer.addSubview(photoView)

        badge.font = .systemFont(ofSize: 11, weight: .bold)
        badge.textColor = .white
        badge.textAlignment = .center
        badge.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        badge.layer.cornerRadius = 9
        badge.clipsToBounds = true

        addSubview(glowView)
        addSubview(dotLabel)
        addSubview(photoContainer)
        addSubview(badge)
        applyPresentation(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadID = UUID()
        photoCluster = nil
        activationHandler = nil
        thumbnail = nil
        photoView.image = nil
        isPhotoMode = false
    }

    func configure(annotation: PhotoClusterAnnotation, zoom: Double,
                   onActivate: @escaping (PhotoCluster) -> Void) {
        self.annotation = annotation
        let cluster = annotation.cluster
        photoCluster = cluster
        activationHandler = onActivate
        isAccessibilityElement = true
        accessibilityTraits = .button
        let labelFormat = NSLocalizedString("%@，%ld 张照片", comment: "Map photo cluster accessibility label")
        accessibilityLabel = String.localizedStringWithFormat(
            labelFormat, cluster.name, cluster.count)
        accessibilityValue = cluster.locationEvidence.map {
            NSLocalizedString($0, comment: "Photo position evidence")
        }
        accessibilityHint = NSLocalizedString("双击打开照片组", comment: "Map photo cluster accessibility hint")
        displayPriority = MKFeatureDisplayPriority(
            min(1_000, 650 + Float(log10(Double(max(cluster.count, 1)))) * 110)
        )
        photoSize = CGFloat(PhotoMarkerLogic.photoDiameter(count: cluster.count))
        glowView.image = Self.glowImage(count: cluster.count, warm: cluster.includesToday)
        dotLabel.text = PhotoMarkerLogic.showsDotCount(count: cluster.count) ? String(cluster.count) : nil
        badge.text = PhotoMarkerLogic.showsBadge(count: cluster.count) ? String(cluster.count) : nil
        isPhotoMode = PhotoMarkerLogic.showsPhoto(zoom: zoom, currentlyPhoto: false)
        thumbnail = nil
        photoView.image = nil
        if isPhotoMode { loadThumbnail(for: cluster) } else { loadID = UUID() }
        applyPresentation(animated: false)
    }

    override func accessibilityActivate() -> Bool {
        guard let photoCluster, let activationHandler else { return false }
        activationHandler(photoCluster)
        return true
    }

    func updateZoom(_ zoom: Double) {
        let next = PhotoMarkerLogic.showsPhoto(zoom: zoom, currentlyPhoto: isPhotoMode)
        guard next != isPhotoMode, let photoCluster else { return }
        isPhotoMode = next
        if next, thumbnail == nil { loadThumbnail(for: photoCluster) }
        applyPresentation(animated: true)
    }

    private static func glowImage(count: Int, warm: Bool) -> UIImage {
        let bucket = PhotoMarkerLogic.dotBucket(count: count)
        let key = NSNumber(value: bucket * 2 + (warm ? 1 : 0))
        if let cached = glowCache.object(forKey: key) { return cached }
        let diameter = CGFloat(bucket)
        let side = diameter * 2.4
        var base = TrackPalette.history
        if warm {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            var wr: CGFloat = 0, wg: CGFloat = 0, wb: CGFloat = 0
            base.getRed(&r, green: &g, blue: &b, alpha: &a)
            TrackPalette.today.getRed(&wr, green: &wg, blue: &wb, alpha: &a)
            base = UIColor(red: r + (wr - r) * 0.5, green: g + (wg - g) * 0.5,
                           blue: b + (wb - b) * 0.5, alpha: 1)
        }
        let core = base.blended(withWhite: 0.55)
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            let colors = [core.cgColor, base.withAlphaComponent(0.85).cgColor,
                          base.withAlphaComponent(0.28).cgColor, base.withAlphaComponent(0).cgColor]
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray,
                                            locations: [0, 0.38, 0.62, 1]) else { return }
            let center = CGPoint(x: side / 2, y: side / 2)
            context.cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                                 endCenter: center, endRadius: side / 2, options: [])
        }
        glowCache.setObject(image, forKey: key)
        return image
    }

    private func applyPresentation(animated: Bool) {
        let side = isPhotoMode ? Self.photoSide : Self.dotSide
        let showsPhoto = isPhotoMode && thumbnail != nil
        let glowSide = glowView.image?.size.width ?? 0
        bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let center = CGPoint(x: side / 2, y: side / 2)
        glowView.bounds = CGRect(x: 0, y: 0, width: glowSide, height: glowSide)
        glowView.center = center
        dotLabel.bounds = CGRect(x: 0, y: 0, width: 26, height: 12)
        dotLabel.center = center
        photoContainer.bounds = CGRect(x: 0, y: 0, width: photoSize, height: photoSize)
        photoContainer.center = center
        photoView.frame = photoContainer.bounds
        photoView.layer.cornerRadius = photoSize / 2
        photoContainer.layer.shadowPath = UIBezierPath(ovalIn: photoContainer.bounds).cgPath
        let textWidth = ((badge.text ?? "") as NSString).size(withAttributes: [.font: badge.font as Any]).width
        badge.bounds = CGRect(x: 0, y: 0, width: max(18, textWidth + 10), height: 18)
        badge.center = CGPoint(x: center.x + photoSize / 2 - 3, y: center.y - photoSize / 2 + 3)
        let content = isPhotoMode ? photoSize : CGFloat(PhotoMarkerLogic.dotDiameter(count: photoCluster?.count ?? 1))
        let inset = (side - content) / 2
        collisionInset = inset

        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let glowScale: CGFloat = showsPhoto ? (reduceMotion ? 1 : 0.4) : 1
        let photoScale: CGFloat = showsPhoto || reduceMotion ? 1 : 0.4
        let changes = {
            self.glowView.alpha = showsPhoto ? 0 : 1
            self.dotLabel.alpha = showsPhoto ? 0 : 1
            self.glowView.transform = CGAffineTransform(scaleX: glowScale, y: glowScale)
            self.photoContainer.alpha = showsPhoto ? 1 : 0
            self.badge.alpha = showsPhoto ? 1 : 0
            self.photoContainer.transform = CGAffineTransform(scaleX: photoScale, y: photoScale)
            self.badge.transform = CGAffineTransform(scaleX: photoScale, y: photoScale)
        }
        guard animated, window != nil else {
            changes()
            return
        }
        if reduceMotion {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: changes)
        } else {
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
        }
    }

    private func loadThumbnail(for cluster: PhotoCluster) {
        let requestID = UUID()
        loadID = requestID
        let path = cluster.thumbPath
        let samples = cluster.sampleIds ?? []
        let pixels = photoSize * UIScreen.main.scale * 1.5
        Task.detached(priority: .utility) {
            var image: UIImage?
            if let path, let fileImage = UIImage(contentsOfFile: path) {
                let target = CGSize(width: pixels, height: pixels * fileImage.size.height / max(fileImage.size.width, 1))
                image = fileImage.preparingThumbnail(of: target) ?? fileImage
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
                guard let self, self.loadID == requestID, let loadedImage else { return }
                self.thumbnail = loadedImage
                self.photoView.image = loadedImage
                self.applyPresentation(animated: true)
            }
        }
    }
}

private extension UIColor {
    func blended(withWhite fraction: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return UIColor(red: r + (1 - r) * fraction, green: g + (1 - g) * fraction,
                       blue: b + (1 - b) * fraction, alpha: 1)
    }
}
