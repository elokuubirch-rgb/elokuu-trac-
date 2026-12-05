import Foundation
import CoreLogic

private let hash = String(repeating: "ab", count: 32)

private func indexJSON(extra: String = "") -> Data {
    Data("""
    {"version":1,"updated":"2026-12-05","cities":[
    {"id":"shenzhen","name":"深圳","nameEn":"Shenzhen","bbox":[22.38,113.76,22.87,114.66],
     "files":{"metro":"cities/shenzhen/metro.json","tunnels":"cities/shenzhen/tunnels.json","signals":"cities/shenzhen/signals.json"},
     "sha256":{"metro":"\(hash)","tunnels":"\(hash)","signals":"\(hash)"},"bytes":{"metro":10,"tunnels":20,"signals":30}},
    {"id":"hongkong","name":"香港","nameEn":"Hong Kong","bbox":[22.19,113.83,22.56,114.43],
     "files":{"tunnels":"cities/hongkong/tunnels.json"},"sha256":{"tunnels":"\(hash)"},"bytes":{"tunnels":5}}\(extra)
    ]}
    """.utf8)
}

func runRegionDataChecks() {
    let index = RegionIndex.decode(indexJSON())
    check(index?.cities.count == 2 && index?.cities.first?.totalBytes == 60, "城市数据-索引解码")
    check(RegionIndex.decode(Data("garbage".utf8)) == nil, "城市数据-损坏索引返回空")
    check(RegionIndex.decode(Data(#"{"version":2,"updated":"x","cities":[]}"#.utf8)) == nil, "城市数据-版本不符返回空")
    let bad = indexJSON(extra: """
    ,{"id":"../evil","name":"x","nameEn":"x","bbox":[1,1,2,2],"files":{"tunnels":"cities/../evil/tunnels.json"},
      "sha256":{"tunnels":"\(hash)"},"bytes":{"tunnels":1}},
    {"id":"flip","name":"x","nameEn":"x","bbox":[5,1,2,2],"files":{"tunnels":"cities/flip/tunnels.json"},
      "sha256":{"tunnels":"\(hash)"},"bytes":{"tunnels":1}},
    {"id":"shorthash","name":"x","nameEn":"x","bbox":[1,1,2,2],"files":{"tunnels":"cities/shorthash/tunnels.json"},
      "sha256":{"tunnels":"abc"},"bytes":{"tunnels":1}},
    {"id":"wrongpath","name":"x","nameEn":"x","bbox":[1,1,2,2],"files":{"tunnels":"cities/other/tunnels.json"},
      "sha256":{"tunnels":"\(hash)"},"bytes":{"tunnels":1}}
    """)
    check(RegionIndex.decode(bad)?.cities.map(\.id) == ["shenzhen", "hongkong"], "城市数据-非法城市条目被丢弃")

    if let index {
        check(RegionPicker.pick(latitude: 22.54, longitude: 114.06, in: index)?.id == "shenzhen", "城市数据-深圳坐标选深圳")
        check(RegionPicker.pick(latitude: 22.30, longitude: 114.17, in: index)?.id == "hongkong", "城市数据-香港坐标选香港")
        check(RegionPicker.pick(latitude: 22.52, longitude: 114.15, in: index)?.id == "shenzhen", "城市数据-重叠区取中心更近的城市")
        check(RegionPicker.pick(latitude: 39.9, longitude: 116.4, in: index) == nil, "城市数据-不在任何城市内返回空")
        check(RegionPicker.pick(latitude: 99, longitude: 0, in: index) == nil, "城市数据-非法坐标返回空")
    }

    let city = RegionCity(id: "x", name: "x", nameEn: "x", bbox: [0, 0, 1, 1],
                          files: ["metro": "m", "tunnels": "t"], sha256: ["metro": hash, "tunnels": hash],
                          bytes: ["metro": 1, "tunnels": 1])
    let local = RegionLocalCity(id: "x", name: "x", nameEn: "x", bbox: [0, 0, 1, 1], updated: 1,
                                sha256: ["metro": hash.uppercased(), "tunnels": String(repeating: "cd", count: 32)],
                                bytes: [:])
    check(RegionSync.pendingKinds(for: city, local: nil, fileExists: { _ in true }) == ["metro", "tunnels"], "城市数据-首次下载全部文件")
    check(RegionSync.pendingKinds(for: city, local: local, fileExists: { _ in true }) == ["tunnels"], "城市数据-只更新哈希变化的文件")
    check(RegionSync.pendingKinds(for: city, local: local, fileExists: { $0 != "metro" }) == ["metro", "tunnels"], "城市数据-文件丢失时重新下载")
    check(RegionSync.matches(expected: hash, actual: hash.uppercased()), "城市数据-哈希比较忽略大小写")
    check(!RegionSync.matches(expected: hash, actual: "00"), "城市数据-哈希不同拒绝")

    let now = 1_800_000_000.0
    check(RegionSchedule.indexIsStale(fetchedAt: nil, now: now), "城市数据-从未下载索引视为过期")
    check(!RegionSchedule.indexIsStale(fetchedAt: now - 6 * 24 * 3600, now: now), "城市数据-6天内不重复下载索引")
    check(RegionSchedule.indexIsStale(fetchedAt: now - 8 * 24 * 3600, now: now), "城市数据-超过7天重新下载索引")
    check(RegionSchedule.indexIsStale(fetchedAt: now + 100, now: now), "城市数据-时钟回拨视为过期")
    check(RegionSchedule.mayAttempt(lastAttempt: nil, now: now) && !RegionSchedule.mayAttempt(lastAttempt: now - 60, now: now)
          && RegionSchedule.mayAttempt(lastAttempt: now - 700, now: now), "城市数据-尝试间隔防抖")

    let mirrors = RegionMirrors.urls(path: "cities/shenzhen/metro.json").map(\.absoluteString)
    check(mirrors == ["https://cdn.jsdelivr.net/gh/elokuubirch-rgb/trace-map-data@main/cities/shenzhen/metro.json",
                      "https://raw.githubusercontent.com/elokuubirch-rgb/trace-map-data/main/cities/shenzhen/metro.json"],
          "城市数据-镜像顺序先jsDelivr后GitHub原始地址")
    let state = RegionLocalState(indexFetchedAt: 5, cities: ["x": local])
    check((try? JSONEncoder().encode(state)).flatMap { try? JSONDecoder().decode(RegionLocalState.self, from: $0) } == state,
          "城市数据-本地状态编码解码一致")
}
