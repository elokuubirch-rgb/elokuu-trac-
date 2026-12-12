import SwiftUI

enum StorageUsageScanner {
    static func scan() -> (items: [StorageUsageItem], free: Int64?) {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let storeBytes = ["default.store", "default.store-wal", "default.store-shm"]
            .reduce(Int64(0)) { $0 + fileSize(support.appendingPathComponent($1)) }
        let items = [
            StorageUsageItem(id: "database", bytes: storeBytes),
            StorageUsageItem(id: "journal", bytes: folderSize(support.appendingPathComponent("Recording")),
                             limit: StorageUsagePolicy.journalLimit),
            StorageUsageItem(id: "region", bytes: folderSize(support.appendingPathComponent("RegionData"))),
            StorageUsageItem(id: "cache", bytes: folderSize(caches)),
        ]
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return (items, values?.volumeAvailableCapacityForImportantUsage)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
    }

    private static func folderSize(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }
}

struct StorageUsageView: View {
    @State private var items: [StorageUsageItem] = []
    @State private var free: Int64?
    @State private var loading = true

    private func title(_ id: String) -> LocalizedStringKey {
        switch id {
        case "database": return "足迹、照片与运动"
        case "journal": return "记录暂存"
        case "region": return "城市数据"
        default: return "缓存"
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var warning: StorageWarning {
        StorageUsagePolicy.warning(items: items, freeDeviceBytes: free)
    }

    var body: some View {
        Form {
            if warning != .none {
                Section {
                    Label(warning == .deviceNearlyFull ? "手机空间快满了，记录可能存不下"
                          : "记录暂存快满了，会自动清理已存好的旧点",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            Section {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(title(item.id))
                            Spacer()
                            Text(item.limit.map { "\(size(item.bytes)) / \(size($0))" } ?? size(item.bytes))
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        if let fraction = item.fraction {
                            ProgressView(value: fraction)
                                .tint(fraction >= StorageUsagePolicy.journalWarningFraction ? .orange : .accentColor)
                        }
                    }
                }
                if let free {
                    HStack {
                        Text("手机剩余空间")
                        Spacer()
                        Text(size(free)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            } footer: {
                Text("记录暂存满 60% 时，会自动删除已经存进足迹的旧点。")
            }
        }
        .overlay { if loading { ProgressView() } }
        .navigationTitle("存储空间")
        .task {
            let result = await Task.detached(priority: .utility) { StorageUsageScanner.scan() }.value
            items = result.items
            free = result.free
            loading = false
        }
    }
}
