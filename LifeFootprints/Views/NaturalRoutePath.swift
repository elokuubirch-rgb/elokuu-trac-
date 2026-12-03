import MapKit

/// Display-only interpolation through every anchor. Control points stay in a
/// two-metre corridor of each measured edge, with no extrapolation or U-turn loops.
enum NaturalRoutePath {
    static func make(points: [MKMapPoint], curved: Bool,
                     convert: (MKMapPoint) -> CGPoint) -> CGPath? {
        guard points.count >= 2 else { return nil }
        let result = CGMutablePath()
        result.move(to: convert(points[0]))
        for index in 0..<(points.count - 1) {
            let start = points[index], end = points[index + 1]
            guard curved else { result.addLine(to: convert(end)); continue }
            let dx = end.x - start.x, dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length.isFinite, length > 0,
                  abs(dx) < MKMapSize.world.width / 2 else {
                result.addLine(to: convert(end))
                continue
            }
            let corridor = 2 * MKMapPointsPerMeterAtLatitude(start.coordinate.latitude)
            let before = index > 0 ? points[index - 1] : start
            let after = index + 2 < points.count ? points[index + 2] : end
            let first = control(anchor: start, tangentX: end.x - before.x,
                tangentY: end.y - before.y, edgeX: dx, edgeY: dy,
                length: length, corridor: corridor, sign: 1)
            let second = control(anchor: end, tangentX: after.x - start.x,
                tangentY: after.y - start.y, edgeX: dx, edgeY: dy,
                length: length, corridor: corridor, sign: -1)
            result.addCurve(to: convert(end), control1: convert(first), control2: convert(second))
        }
        return result
    }

    private static func control(anchor: MKMapPoint, tangentX: Double, tangentY: Double,
                                edgeX: Double, edgeY: Double, length: Double,
                                corridor: Double, sign: Double) -> MKMapPoint {
        let magnitude = hypot(tangentX, tangentY)
        guard magnitude.isFinite, magnitude > 0, corridor.isFinite else { return anchor }
        let tx = tangentX / magnitude, ty = tangentY / magnitude
        let ex = edgeX / length, ey = edgeY / length
        // At reversals or contradictory tangents, keep the measured corner.
        guard tx * ex + ty * ey > 0 else { return anchor }
        let normal = abs(tx * ey - ty * ex)
        let handle = min(length / 3, normal > 0.000001 ? corridor / normal : length / 3)
        return MKMapPoint(x: anchor.x + sign * tx * handle,
                          y: anchor.y + sign * ty * handle)
    }
}
