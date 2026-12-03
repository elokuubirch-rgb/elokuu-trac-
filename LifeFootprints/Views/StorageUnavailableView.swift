import SwiftUI

struct StorageUnavailableView: View {
    let storage: ApplicationStorage
    @AppStorage("theme") private var themeRaw = AppTheme.crimson.rawValue
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    if storage.isOpening { ProgressView().accessibilityLabel("正在打开数据") }
                    else { Image(systemName: "externaldrive.badge.exclamationmark").font(.largeTitle) }
                    Text(storage.isOpening ? LocalizedStringKey("正在打开数据") : LocalizedStringKey("暂时无法打开数据"))
                        .font(.title2.weight(.semibold))
                        .accessibilityIdentifier("storage-recovery-title")
                    Text("原有数据不会被替换。解锁设备或释放存储空间后，可以重新尝试。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重新尝试") { storage.retryNow() }
                        .buttonStyle(.borderedProminent)
                        .disabled(storage.isOpening)
                        .accessibilityIdentifier("retry-storage-button")
                    if !storage.diagnostic.isEmpty {
                        ShareLink(item: storage.diagnostic) {
                            Label("分享诊断信息", systemImage: "square.and.arrow.up")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("store-startup-diagnostics")
                    }
                    if storage.canCancelPendingRestore {
                        Button("取消待执行的恢复") { storage.cancelPendingRestore() }
                            .frame(minHeight: 44)
                            .disabled(storage.isOpening)
                            .accessibilityIdentifier("cancel-pending-restore-button")
                    }
                    if let message = storage.message {
                        DisclosureGroup("详细信息") { Text(message).font(.footnote).textSelection(.enabled) }
                    }
                    if !storage.diagnostic.isEmpty {
                        Text("诊断信息仅包含错误类型与代码，不包含照片、轨迹或数据库内容。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(24).frame(maxWidth: 420)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme(rawValue: themeRaw)?.color ?? .red)
    }
}
