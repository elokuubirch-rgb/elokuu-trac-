import SwiftUI

/// One read-only presentation shared by Stats and the native diagnostic Form.
struct RecordingDurationRows: View {
    let summary: RecordingDurationSummary?
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            duration("确认移动时长", summary?.movingDuration, id: "recording-moving-duration")
            duration("确认停留时长", summary?.stationaryDuration, id: "recording-stationary-duration")
            duration("状态待确认时长", summary?.unclassifiedDuration, id: "recording-unclassified-duration")
            duration("定位缺口时长", summary?.gapDuration, id: "recording-gap-duration")
            row("采样覆盖率") {
                if let coverage = summary?.coverage {
                    Text(coverage, format: .percent.precision(.fractionLength(1)))
                        .accessibilityIdentifier("recording-coverage-value")
                } else {
                    Text("暂无足够定位证据").foregroundStyle(.secondary)
                        .accessibilityIdentifier("recording-coverage-empty")
                }
            }
            if let first = summary?.firstObservationAt {
                row("时长统计开始") {
                    Text(first, format: .dateTime.year().month().day().hour().minute())
                }
            }
            if let last = summary?.lastObservationAt {
                row("时长统计截至") {
                    Text(last, format: .dateTime.year().month().day().hour().minute())
                }
            }
            DisclosureGroup("统计口径") {
                Text("时长按标准定位记录计算。覆盖率按相邻标准定位之间的有效时间计算，包含状态待确认时间；连续确认静止允许最长 120 秒间隔，其余为 30 秒。低精度、中断和超时计为缺口；关闭记录期间、首点之前和末点之后不计入。导入轨迹不计入此项，历史记录不补算。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("recording-duration-note")
            }
        }
    }

    private func duration(_ title: LocalizedStringKey, _ value: TimeInterval?, id: String) -> some View {
        row(title) {
            if let value {
                Text(Duration.seconds(value).formatted(.units(allowed: [.hours, .minutes, .seconds],
                    width: .abbreviated, maximumUnitCount: 2).locale(locale)))
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .accessibilityIdentifier(id)
            } else { Text("暂无记录").foregroundStyle(.secondary).accessibilityIdentifier(id) }
        }
    }

    @ViewBuilder private func row<Value: View>(_ title: LocalizedStringKey,
                                               @ViewBuilder value: () -> Value) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                value().foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else { LabeledContent(title, content: value) }
    }
}
