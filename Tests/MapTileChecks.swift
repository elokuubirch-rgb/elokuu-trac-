import Foundation
import CoreLogic

func runMapTileChecks() {
    let key = MapTileKey(layer: "mt-outdoor-v4", z: 12, x: 3417, y: 1785)
    check(key.cacheKey == "mt-outdoor-v4/12/3417/1785", "瓦片-缓存键不含密钥")
    check(MapTileKey(layer: "a/../b", z: 1, x: 0, y: 0).cacheKey == "a____b/1/0/0", "瓦片-图层名净化")
    let parent = key.ancestor(levels: 2)
    check(parent == MapTileKey(layer: "mt-outdoor-v4", z: 10, x: 854, y: 446), "瓦片-上级瓦片")
    check(key.ancestor(levels: 13) == nil && key.ancestor(levels: 0) == nil, "瓦片-上级越界")
    let origin = parent!.unitOrigin
    check(abs(origin.x - 854.0 / 1024) < 1e-12 && abs(parent!.unitSize - 1.0 / 1024) < 1e-12, "瓦片-单位矩形")
    check(key.unitOrigin.x >= origin.x && key.unitOrigin.x + key.unitSize <= origin.x + parent!.unitSize + 1e-12,
          "瓦片-子块落在上级内")

    let idA = UUID()
    check(MapTileLayerID.custom(id: idA, template: "https://a/{z}/{x}/{y}") !=
          MapTileLayerID.custom(id: idA, template: "https://b/{z}/{x}/{y}"), "瓦片-模板变化换缓存")
    check(MapTileLayerID.stableHash("abc") == MapTileLayerID.stableHash("abc"), "瓦片-哈希稳定")

    check(MapTilerStyle.extras.count == 5 && MapTilerStyle.isTiled("topographic")
          && MapTilerStyle.isTiled("maptiler:winter-v2") && !MapTilerStyle.isTiled("standard"), "图层-MapTiler样式表")
    check(MapTilerStyle.usesAppleBase("satellite") && !MapTilerStyle.usesAppleBase("topographic"), "图层-苹果底图判断")
    check(MapCoordinatePresentation.targetSystem(mapType: "maptiler:topo-v2", customSourceSystem: nil,
                                                 nativeSystem: .gcj02) == .wgs84, "图层-MapTiler用WGS84")

    check(MapTileZoom.level(worldWidth: 268_435_456, zoomScale: 1.0 / 1_048_576, minimum: 0, maximum: 20) == 0,
          "瓦片-缩放级0")
    check(MapTileZoom.level(worldWidth: 268_435_456, zoomScale: 1.0, minimum: 0, maximum: 20) == 20, "瓦片-缩放级上限")
    check(MapTileZoom.level(worldWidth: 268_435_456, zoomScale: 1.0 / 16, minimum: 0, maximum: 20) == 16, "瓦片-缩放级中间")

    let ring = MapTileGrid.cells(minX: 0.5, minY: 0.5, maxX: 0.5001, maxY: 0.5001, z: 4, ring: 1, limit: 100)
    check(ring.count == 9 && ring.first == MapTileGrid.Cell(x: 8, y: 8), "预取-一圈九块且中心优先", "\(ring.count)")
    let edge = MapTileGrid.cells(minX: 0.0, minY: 0.0, maxX: 0.01, maxY: 0.01, z: 3, ring: 1, limit: 100)
    check(edge.contains(MapTileGrid.Cell(x: 7, y: 0)) && !edge.contains(where: { $0.y < 0 }), "预取-横向环绕纵向截断")
    check(MapTileGrid.cells(minX: 0, minY: 0, maxX: 1, maxY: 1, z: 6, ring: 1, limit: 40).count == 40, "预取-数量上限")

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let files = (0..<10).map {
        MapTileCacheFile(path: "f\($0)", bytes: 100, modified: now.addingTimeInterval(Double($0)))
    }
    check(MapTileCachePolicy.evictions(files: files, capBytes: 1_000).isEmpty, "缓存-未超限不删")
    let victims = MapTileCachePolicy.evictions(
        files: files + [MapTileCacheFile(path: "new", bytes: 100, modified: now.addingTimeInterval(99))],
        capBytes: 1_000)
    check(victims == ["f0", "f1", "f2"], "缓存-超限从最旧删到八成", "\(victims)")
}
