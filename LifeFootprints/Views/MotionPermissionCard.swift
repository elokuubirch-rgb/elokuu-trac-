import SwiftUI

struct MotionPermissionCard: View {
    let onContinue: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "figure.walk.motion")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            Text("让轨迹更准")
                .font(.title3.weight(.semibold))
            Text("Trace 用手机的运动检测分清走路、骑车和坐车。这样等红灯不断线，下车走路也能补上。不会上传。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button(action: onContinue) {
                    Text("继续").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("motion-permission-continue")
                Button(action: onLater) {
                    Text("以后再说").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("motion-permission-later")
            }
            .controlSize(.large)
        }
        .padding(24)
        .presentationDetents([.height(340)])
        .interactiveDismissDisabled()
    }
}
