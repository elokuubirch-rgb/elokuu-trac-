import MapKit
import UIKit

class SharedTileOverlay: MKTileOverlay {
    let layerID: String
    private let urlsForTile: (Int, Int, Int) -> [URL]
    private var prefetchWork: DispatchWorkItem?

    init(layerID: String, minimumZoom: Int, maximumZoom: Int,
         urlsForTile: @escaping (Int, Int, Int) -> [URL]) {
        self.layerID = layerID
        self.urlsForTile = urlsForTile
        super.init(urlTemplate: nil)
        canReplaceMapContent = true
        minimumZ = minimumZoom
        maximumZ = maximumZoom
    }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        urlsForTile(path.z, path.x, path.y).first ?? URL(string: "https://invalid.invalid")!
    }

    override func loadTile(at path: MKTileOverlayPath,
                           result: @escaping (Data?, (any Error)?) -> Void) {
        let key = MapTileKey(layer: layerID, z: path.z, x: path.x, y: path.y)
        MapTileLoader.shared.load(key, urls: urlsForTile(path.z, path.x, path.y), completion: result)
    }

    func zoomLevel(zoomScale: Double) -> Int {
        MapTileZoom.level(worldWidth: MKMapSize.world.width, zoomScale: zoomScale,
                          minimum: minimumZ, maximum: maximumZ)
    }

    func schedulePrefetch(visibleRect: MKMapRect, zoomScale: Double) {
        prefetchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let z = zoomLevel(zoomScale: zoomScale)
            let world = MKMapSize.world
            let cells = MapTileGrid.cells(
                minX: visibleRect.minX / world.width, minY: visibleRect.minY / world.height,
                maxX: visibleRect.maxX / world.width, maxY: visibleRect.maxY / world.height,
                z: z, ring: 1, limit: 40)
            for cell in cells {
                MapTileLoader.shared.prefetch(
                    MapTileKey(layer: layerID, z: z, x: cell.x, y: cell.y),
                    urls: urlsForTile(z, cell.x, cell.y))
            }
        }
        prefetchWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6, execute: work)
    }
}

final class MapTilerTileOverlay: SharedTileOverlay {
    init(mapID: String, apiKey: String) {
        let escaped = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        let scale = UIScreen.main.scale > 1 ? "@2x" : ""
        super.init(layerID: MapTileLayerID.mapTiler(mapID), minimumZoom: 0, maximumZoom: 20) { z, x, y in
            ["webp", "png"].compactMap {
                URL(string: "https://api.maptiler.com/maps/\(mapID)/256/\(z)/\(x)/\(y)\(scale).\($0)?key=\(escaped)")
            }
        }
    }
}

final class ConfiguredTileOverlay: SharedTileOverlay {
    init(source: CustomMapSource) {
        let retina = UIScreen.main.scale > 1 ? "@2x" : ""
        let template = source.urlTemplate
        let tms = source.scheme == .tms
        super.init(layerID: MapTileLayerID.custom(id: source.id, template: template),
                   minimumZoom: source.minimumZoom, maximumZoom: source.maximumZoom) { z, x, rawY in
            let y = tms ? (1 << z) - 1 - rawY : rawY
            let subdomain = ["a", "b", "c"][abs(x + y) % 3]
            let value = template
                .replacingOccurrences(of: "{z}", with: String(z))
                .replacingOccurrences(of: "{x}", with: String(x))
                .replacingOccurrences(of: "{y}", with: String(y))
                .replacingOccurrences(of: "{s}", with: subdomain)
                .replacingOccurrences(of: "{r}", with: retina)
            return URL(string: value).map { [$0] } ?? []
        }
    }
}

final class SharedTileRenderer: MKTileOverlayRenderer {
    private let shared: SharedTileOverlay

    init(overlay: SharedTileOverlay) {
        shared = overlay
        super.init(tileOverlay: overlay)
    }

    override func canDraw(_ mapRect: MKMapRect, zoomScale: MKZoomScale) -> Bool {
        _ = super.canDraw(mapRect, zoomScale: zoomScale)
        return true
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        if super.canDraw(mapRect, zoomScale: zoomScale) {
            super.draw(mapRect, zoomScale: zoomScale, in: context)
            return
        }
        let z = shared.zoomLevel(zoomScale: Double(zoomScale))
        let world = MKMapSize.world
        let n = 1 << z
        let first = (
            x: max(Int(mapRect.minX / world.width * Double(n)), 0),
            y: max(Int(mapRect.minY / world.height * Double(n)), 0))
        let last = (
            x: min(Int(mapRect.maxX / world.width * Double(n)), n - 1),
            y: min(Int(mapRect.maxY / world.height * Double(n)), n - 1))
        guard first.x <= last.x, first.y <= last.y, (last.x - first.x + 1) * (last.y - first.y + 1) <= 64 else { return }
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        for y in first.y...last.y {
            for x in first.x...last.x {
                let tile = MapTileKey(layer: shared.layerID, z: z, x: x, y: y)
                let tileRect = mapRectFor(tile)
                var source: MapTileKey?
                if MapTileLoader.shared.cachedImage(tile) != nil {
                    source = tile
                } else {
                    for levels in 1...3 {
                        if let parent = tile.ancestor(levels: levels),
                           MapTileLoader.shared.cachedImage(parent) != nil {
                            source = parent
                            break
                        }
                    }
                }
                guard let source, let image = MapTileLoader.shared.cachedImage(source) else { continue }
                context.saveGState()
                context.clip(to: rect(for: tileRect))
                image.draw(in: rect(for: mapRectFor(source)))
                context.restoreGState()
            }
        }
    }

    private func mapRectFor(_ key: MapTileKey) -> MKMapRect {
        let world = MKMapSize.world
        let origin = key.unitOrigin
        return MKMapRect(x: origin.x * world.width, y: origin.y * world.height,
                         width: key.unitSize * world.width, height: key.unitSize * world.height)
    }
}
