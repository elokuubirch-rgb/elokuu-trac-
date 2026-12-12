import SwiftUI

struct RecordingStorageBanner: View {
    @State private var health = RecordingHealthStore.shared
    @State private var dismissedIssue: RecordingStorageIssue?

    private var issue: RecordingStorageIssue? {
        guard let value = health.snapshot.storageIssue, value != dismissedIssue else { return nil }
        switch value {
        case .diskFull, .queueFull, .database: return value
        default: return nil
        }
    }

    private func text(_ issue: RecordingStorageIssue) -> LocalizedStringKey {
        switch issue {
        case .diskFull, .queueFull: return "记录空间不足，新的位置暂时没存下"
        default: return "位置暂时没存下，正在重试"
        }
    }

    var body: some View {
        if let issue {
            Button { dismissedIssue = issue } label: {
                Label(text(issue), systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityIdentifier("recording-storage-banner")
        }
    }
}
