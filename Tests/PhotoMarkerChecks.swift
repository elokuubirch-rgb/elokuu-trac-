import Foundation
import CoreLogic

func runPhotoMarkerChecks() {
    check(PhotoMarkerLogic.dotDiameter(count: 1) == 8 && PhotoMarkerLogic.dotDiameter(count: 0) == 8,
          "照片标记-单张圆点最小8pt")
    check(PhotoMarkerLogic.dotDiameter(count: 10_000) == 22 && PhotoMarkerLogic.dotDiameter(count: 5_000_000) == 22,
          "照片标记-圆点最大22pt")
    var previous = 0.0
    var monotonic = true
    for count in [1, 2, 5, 20, 100, 1_000, 9_000] {
        let value = PhotoMarkerLogic.dotDiameter(count: count)
        if value < previous { monotonic = false }
        previous = value
    }
    check(monotonic, "照片标记-圆点随数量单调增大")
    check(PhotoMarkerLogic.dotBucket(count: 1) == 8 && PhotoMarkerLogic.dotBucket(count: 10_000) == 22,
          "照片标记-圆点档位范围8到22")
    check(PhotoMarkerLogic.photoDiameter(count: 1) == 40 && PhotoMarkerLogic.photoDiameter(count: 100_000) == 52,
          "照片标记-缩略图直径40到52pt")
    check(!PhotoMarkerLogic.showsDotCount(count: 49) && PhotoMarkerLogic.showsDotCount(count: 50),
          "照片标记-圆点数字仅大簇显示")
    check(!PhotoMarkerLogic.showsBadge(count: 1) && PhotoMarkerLogic.showsBadge(count: 2),
          "照片标记-角标仅多张显示")
    let zoom13 = PhotoMarkerLogic.zoomLevel(longitudeSpan: 360 * 390 / (256 * 8192), viewWidth: 390)
    check(abs(zoom13 - 13) < 0.001, "照片标记-缩放级别换算")
    check(PhotoMarkerLogic.zoomLevel(longitudeSpan: 0, viewWidth: 390) == 0, "照片标记-无效跨度回到0")
    check(!PhotoMarkerLogic.showsPhoto(zoom: 13, currentlyPhoto: false)
          && PhotoMarkerLogic.showsPhoto(zoom: 13.3, currentlyPhoto: false),
          "照片标记-圆点切到照片需越过13.3")
    check(PhotoMarkerLogic.showsPhoto(zoom: 12.8, currentlyPhoto: true)
          && !PhotoMarkerLogic.showsPhoto(zoom: 12.6, currentlyPhoto: true),
          "照片标记-照片切回圆点需低于12.7")
}
