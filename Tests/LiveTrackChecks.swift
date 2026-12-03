import Foundation
import CoreLogic

func runLiveTrackChecks() {
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    var pipeline = CoreLocationPipeline()
    for index in 0..<2 {
        let sample = RawLocationSample(latitude: 31, longitude: 121 + Double(index) * 0.0001,
            timestamp: base.addingTimeInterval(Double(index) * 3), speed: 3,
            horizontalAccuracy: 5, source: .standard)
        let output = pipeline.process(sample, now: sample.timestamp,
                                      wantsDisplay: true, wantsTrack: true)
        check(output.finalizedTrackPoints.isEmpty, "实时轨迹-前两点尚未完成五点纠错")
        check(pipeline.liveTrackSnapshot.points.count == index + 1,
              "实时轨迹-第\(index + 1)个真实测量立即可见",
              "visible=\(pipeline.liveTrackSnapshot.points.count)")
        check(pipeline.liveTrackSnapshot.points.last?.id == sample.observationID,
              "实时轨迹-末点身份来自测量而非平滑蓝点")
    }
}
