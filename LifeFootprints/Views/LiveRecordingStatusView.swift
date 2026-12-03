import SwiftUI

/// Freshness ticks are isolated from the map and do not drive its camera or geometry.
struct LiveRecordingStatusView: View {
    var color: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { timeline in
            let service = LocationService.shared
            RecordingStatusLabel(state: .evaluate(
                enabled: service.isBackgroundLocationEnabled,
                fullAccuracy: service.hasFullAccuracy, paused: service.systemLocationPaused,
                latest: service.liveTrackSnapshot.points.last,
                moving: service.trackingState == .moving || service.trackingState == .confirmingMovement,
                now: timeline.date), color: color)
        }
    }
}

struct RecordingStatusLabel: View {
    var state: LiveRecordingState
    var color: Color

    private var title: LocalizedStringKey {
        switch state {
        case .off: "记录已关闭"
        case .waiting: "等待定位"
        case .recording: "正在记录"
        case .weakSignal: "定位信号较弱"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(state == .recording ? color : (state == .weakSignal ? .orange : .secondary))
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("live-recording-status")
    }
}
