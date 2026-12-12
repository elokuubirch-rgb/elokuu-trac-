import Foundation
import CoreLogic

func runStorageChecks() {
    let sample = RawLocationSample(latitude: 22.5, longitude: 114.05, timestamp: Date(timeIntervalSince1970: 1_800_000_000),
                                   horizontalAccuracy: 8, source: .standard)
    let runID = UUID()
    let plain = RecordingEnvelope(sample: sample, receivedAt: Date(timeIntervalSince1970: 1_800_000_001),
                                  receivedUptime: 42, runID: runID, configuration: LocationFilterConfiguration())
    let plainData = try? RecordingCodec.encode(plain)
    let plainBack = plainData.flatMap { try? RecordingCodec.decode(RecordingEnvelope.self, from: $0) }
    check(plainBack?.configuration == LocationFilterConfiguration() && plainBack?.runID == runID
          && plainBack?.sample.latitude == 22.5, "暂存-默认配置可还原")
    check((plainData?.count ?? .max) < 700, "暂存-默认配置不再整份写入")

    var custom = LocationFilterConfiguration()
    custom.trackMaxAccuracy = 55
    let tuned = RecordingEnvelope(sample: sample, receivedAt: Date(), receivedUptime: 1, runID: runID, configuration: custom)
    let tunedBack = (try? RecordingCodec.encode(tuned)).flatMap { try? RecordingCodec.decode(RecordingEnvelope.self, from: $0) }
    check(tunedBack?.configuration.trackMaxAccuracy == 55, "暂存-自定义配置整份保留")

    if let full = try? JSONSerialization.jsonObject(with: RecordingCodec.encode(tuned)) as? [String: Any],
       var legacy = Optional(full) {
        legacy["configuration"] = try? JSONSerialization.jsonObject(with: RecordingCodec.encode(LocationFilterConfiguration()))
        let data = try? JSONSerialization.data(withJSONObject: legacy)
        let back = data.flatMap { try? RecordingCodec.decode(RecordingEnvelope.self, from: $0) }
        check(back?.configuration == LocationFilterConfiguration(), "暂存-旧格式仍能读")
    } else {
        check(false, "暂存-旧格式仍能读")
    }

    let half = StorageUsageItem(id: "journal", bytes: 200, limit: 1_000)
    let busy = StorageUsageItem(id: "journal", bytes: 700, limit: 1_000)
    check(StorageUsagePolicy.warning(items: [half], freeDeviceBytes: 50_000_000_000) == .none, "空间-正常不提醒")
    check(StorageUsagePolicy.warning(items: [busy], freeDeviceBytes: 50_000_000_000) == .journalNearlyFull, "空间-暂存过六成提醒")
    check(StorageUsagePolicy.warning(items: [half], freeDeviceBytes: 100_000_000) == .deviceNearlyFull, "空间-手机快满提醒")
    check(StorageUsageItem(id: "db", bytes: 5).fraction == nil, "空间-无上限不算比例")
}
