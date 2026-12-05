import Foundation
import CoreGraphics
import CoreLogic

func runTrackStyleChecks() {
    let style = TrackStyle()
    check(style.mode == .lines && style.presetID == "lavender", "轨迹样式-默认连线与薰衣草")
    check(style.sizeScale == 1 && style.alphaScale == 1, "轨迹样式-默认大小与不透明度不改变现有宽度和透明度")
    let lavender = TrackColorPreset.lavender
    check(lavender.historyStops == [TrackRGB(0.53, 0.49, 0.91)]
          && lavender.today == TrackRGB(0.98, 0.66, 0.15), "轨迹样式-默认配色等于现有历史紫与今日琥珀")
    check(TrackColorPreset.all.count >= 8 && Set(TrackColorPreset.all.map(\.id)).count == TrackColorPreset.all.count,
          "轨迹样式-预设至少8个且id唯一")
    check(TrackColorPreset.preset(id: "missing") == lavender, "轨迹样式-未知预设回退薰衣草")

    var edited = TrackStyle(mode: .fog, presetID: "aurora", size: 2, opacity: -1)
    check(edited.size == 1 && edited.opacity == 0, "轨迹样式-构造时大小和不透明度被限制在0到1")
    edited.setSize(.nan)
    edited.setOpacity(0.25)
    check(edited.size == 0.5 && edited.opacity == 0.25, "轨迹样式-非法数值回到中间值")

    let restored = TrackStyle.decoded(edited.encoded())
    check(restored == edited, "轨迹样式-编码后解码一致")
    check(TrackStyle.decoded(nil) == TrackStyle(), "轨迹样式-无存档时用默认")
    check(TrackStyle.decoded(Data("{\"mode\":\"heatmap\",\"size\":9}".utf8))
          == TrackStyle(mode: .heatmap, presetID: "lavender", size: 1, opacity: 0.5),
          "轨迹样式-缺字段补默认且越界被限制")
    check(TrackStyle.decoded(Data("garbage".utf8)) == TrackStyle(), "轨迹样式-损坏存档回默认")

    check(TrackRenderMode.lines.drawsLines && TrackRenderMode.dots.drawsDots && !TrackRenderMode.dots.drawsLines
          && TrackRenderMode.fog.drawsCoverage && !TrackRenderMode.fog.drawsDots, "轨迹样式-各模式绘制内容")

    let table = TrackHeatRaster.lookupTable(stops: TrackColorPreset.aurora.historyStops)
    check(table.count == 1024 && table[3] == 0 && table[1023] == 255, "热图-色表首项透明末项不透明")
    var samples: [CGPoint] = []
    TrackHeatRaster.samples(polyline: [CGPoint(x: -100, y: 5), CGPoint(x: 100, y: 5)], spacing: 5,
                            within: CGRect(x: 0, y: 0, width: 50, height: 10), into: &samples)
    check(!samples.isEmpty && samples.allSatisfy { $0.x >= 0 && $0.x <= 50 } && samples.count <= 12,
          "热图-折线采样只保留视野内的点")
    let image = TrackHeatRaster.render(points: [CGPoint(x: 20, y: 20)], width: 40, height: 40, radius: 8, table: table)
    check(image?.width == 40, "热图-生成指定尺寸图像")
}
