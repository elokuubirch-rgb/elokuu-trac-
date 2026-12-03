import SwiftUI

struct StoreStartupFailureView: View {
    let diagnostic: String
    let isRetrying: Bool
    let retry: () -> Void
    var cancelPendingRestore: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label("暂时无法打开 Trace 数据", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("store-startup-failure")
                Text("原有数据文件已保留。你可以重试，或分享诊断信息以排查问题。")
                    .foregroundStyle(.secondary)
                Button(action: retry) {
                    Text("重试")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .opacity(isRetrying ? 0 : 1)
                        .overlay {
                            if isRetrying { ProgressView() }
                        }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRetrying)
                .accessibilityIdentifier("store-startup-retry")
                ShareLink(item: diagnostic) {
                    Label("分享诊断信息", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("store-startup-diagnostics")
                if let cancelPendingRestore {
                    Button("取消待执行的恢复", action: cancelPendingRestore)
                        .frame(minHeight: 44)
                        .disabled(isRetrying)
                }
                Text("诊断信息仅包含错误类型与代码，不包含照片、轨迹或数据库内容。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemBackground))
    }
}

struct StoreOpeningView: View {
    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("正在准备 Trace 数据…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
        .accessibilityIdentifier("store-opening")
    }
}
