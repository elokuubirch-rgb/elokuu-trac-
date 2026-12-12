import Foundation
import CoreGraphics

public enum TrackHeatRaster {
    public static let maximumSamples = 40_000
    public static let stampPeak = 40.0

    public static func lookupTable(stops: [TrackRGB]) -> [UInt8] {
        let colors = stops.isEmpty ? [TrackRGB(1, 1, 1)] : stops
        var table = [UInt8](repeating: 0, count: 256 * 4)
        for index in 0..<256 {
            let t = Double(index) / 255
            let position = t * Double(colors.count - 1)
            let lower = min(colors.count - 1, Int(position))
            let upper = min(colors.count - 1, lower + 1)
            let color = colors[lower].mixed(with: colors[upper], position - Double(lower))
            let alpha = min(1, Double(index) / 64)
            table[index * 4] = UInt8((color.r * alpha * 255).rounded())
            table[index * 4 + 1] = UInt8((color.g * alpha * 255).rounded())
            table[index * 4 + 2] = UInt8((color.b * alpha * 255).rounded())
            table[index * 4 + 3] = UInt8((alpha * 255).rounded())
        }
        return table
    }

    public static func samples(polyline: [CGPoint], spacing: CGFloat, within rect: CGRect,
                               into result: inout [CGPoint]) {
        guard spacing > 0 else { return }
        guard polyline.count > 1 else {
            if let point = polyline.first, rect.contains(point) { result.append(point) }
            return
        }
        for index in 1..<polyline.count {
            let a = polyline[index - 1], b = polyline[index]
            guard let range = clippedRange(a, b, rect) else { continue }
            let dx = b.x - a.x, dy = b.y - a.y
            let length = hypot(dx, dy) * (range.upperBound - range.lowerBound)
            let count = max(1, Int(length / spacing))
            for step in 0...count {
                let t = range.lowerBound + (range.upperBound - range.lowerBound) * CGFloat(step) / CGFloat(count)
                result.append(CGPoint(x: a.x + dx * t, y: a.y + dy * t))
            }
        }
    }

    private static func clippedRange(_ a: CGPoint, _ b: CGPoint, _ rect: CGRect) -> ClosedRange<CGFloat>? {
        var low: CGFloat = 0, high: CGFloat = 1
        let dx = b.x - a.x, dy = b.y - a.y
        let edges: [(CGFloat, CGFloat)] = [
            (-dx, a.x - rect.minX), (dx, rect.maxX - a.x),
            (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)
        ]
        for (p, q) in edges {
            if p == 0 {
                if q < 0 { return nil }
            } else {
                let t = q / p
                if p < 0 { low = max(low, t) } else { high = min(high, t) }
            }
        }
        return low <= high ? low...high : nil
    }

    public static func render(points: [CGPoint], width: Int, height: Int, radius: CGFloat,
                              table: [UInt8]) -> CGImage? {
        guard width > 0, height > 0, width * height <= 4_194_304, table.count == 1024 else { return nil }
        let stride = max(1, (points.count + maximumSamples - 1) / maximumSamples)
        let weight = Double(stride)
        let reach = max(1, Int(radius.rounded(.up)))
        let diameter = reach * 2 + 1
        var stamp = [Double](repeating: 0, count: diameter * diameter)
        for y in 0..<diameter {
            for x in 0..<diameter {
                let d2 = Double((x - reach) * (x - reach) + (y - reach) * (y - reach))
                let r2 = Double(reach * reach)
                if d2 < r2 {
                    let falloff = 1 - d2 / r2
                    stamp[y * diameter + x] = falloff * falloff * stampPeak * weight
                }
            }
        }
        var heat = [UInt16](repeating: 0, count: width * height)
        var index = 0
        while index < points.count {
            let point = points[index]
            index += stride
            let cx = Int(point.x.rounded()), cy = Int(point.y.rounded())
            guard cx > -reach, cy > -reach, cx < width + reach, cy < height + reach else { continue }
            for sy in 0..<diameter {
                let y = cy - reach + sy
                guard y >= 0, y < height else { continue }
                for sx in 0..<diameter {
                    let x = cx - reach + sx
                    guard x >= 0, x < width else { continue }
                    let value = stamp[sy * diameter + sx]
                    if value > 0 {
                        let sum = Double(heat[y * width + x]) + value
                        heat[y * width + x] = UInt16(min(255, sum))
                    }
                }
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for offset in 0..<(width * height) {
            let level = Int(heat[offset]) * 4
            pixels[offset * 4] = table[level]
            pixels[offset * 4 + 1] = table[level + 1]
            pixels[offset * 4 + 2] = table[level + 2]
            pixels[offset * 4 + 3] = table[level + 3]
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

public enum TrackFogRaster {
    public static let featherFraction: CGFloat = 0.35
    public static let featherSteps = 5

    public static func paint(in context: CGContext, rect: CGRect, fogColor: CGColor,
                             polylines: [[CGPoint]], dots: [CGPoint], clearWidth: CGFloat) {
        context.saveGState()
        context.setFillColor(fogColor)
        context.fill(rect)
        context.setBlendMode(.destinationOut)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let linePath = CGMutablePath()
        for line in polylines where line.count > 1 { linePath.addLines(between: line) }
        let steps = featherSteps
        for step in 1...steps {
            let width = clearWidth * (1 - featherFraction * CGFloat(step - 1) / CGFloat(steps - 1))
            let alpha = 1 / CGFloat(steps - step + 1)
            context.setAlpha(alpha)
            context.setLineWidth(width)
            if !linePath.isEmpty {
                context.addPath(linePath)
                context.strokePath()
            }
            let radius = width / 2
            for point in dots {
                context.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                              width: width, height: width))
            }
            context.fillPath()
        }
        context.restoreGState()
    }
}
