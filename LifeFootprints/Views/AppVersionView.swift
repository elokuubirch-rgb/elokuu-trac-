import SwiftUI

struct AppVersionView: View {
    @Environment(\.locale) private var locale
    private let info = AppBuildInfo.current

    var body: some View {
        Form {
            Section {
                LabeledContent("版本", value: info.versionText)
                    .accessibilityIdentifier("app-version-value")
                if let manifest = info.manifest {
                    LabeledContent("版本系列") { Text(series(manifest.sourceVariant)) }
                    LabeledContent("构建编号", value: manifest.releaseID)
                        .textSelection(.enabled)
                    if let date = info.builtAt {
                        LabeledContent("构建时间") {
                            Text(date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))
                        }
                    }
                    LabeledContent("交付状态") { Text(status(manifest.deliveryStatus)) }
                } else {
                    Text(info.state == .invalid ? "版本标记与安装包不匹配。" : "此构建未包含可核验的版本标记。")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("app-version-unmarked")
                }
            } header: { Text("版本信息") }
            footer: {
                if info.manifest?.deliveryStatus != "ready", info.manifest != nil {
                    Text("功能范围尚未完成整合。")
                }
            }
            if let manifest = info.manifest {
                Section {
                    DisclosureGroup("构建详情") {
                        LabeledContent("源码指纹") { Text(manifest.sourceSHA256).font(.caption.monospaced()).textSelection(.enabled) }
                        LabeledContent("代码提交") { Text(manifest.gitCommit).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                }
            }
        }
        .navigationTitle("版本信息")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func series(_ variant: String) -> LocalizedStringKey {
        switch variant {
        case "recovery-map-time": "记录恢复与地图时间版"
        case "recovery": "记录恢复版"
        case "map-trip": "地图与行程整合版"
        case "v5-foundation": "V5基础整合版"
        case "desktop": "桌面开发分支"
        default: "已登记版本"
        }
    }
    private func status(_ status: String) -> LocalizedStringKey {
        switch status {
        case "ready": "已验证交付"
        case "requestedScopeValidated": "本次更新已验证"
        case "priorDelivery": "历史交付版"
        default: "待整合"
        }
    }
}
