import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct RestoreBackupView: View {
    @Environment(\.modelContext) private var context
    @State private var showImporter = false
    @State private var candidate: TraceRestoreCandidate?
    @State private var preparation: Task<Void, Never>?
    @State private var isPreparing = false
    @State private var showConfirmation = false
    @State private var error: String?
    @State private var scheduled = false
    @AppStorage("traceRestoreLastOutcome") private var lastOutcome = ""

    private var store: URL { context.container.configurations.first!.url }

    var body: some View {
        Form {
            Section {
                Text("恢复会完整替换本机的足迹、照片索引、运动路线、偏好与回顾记录。系统相册原图不会被修改。")
                Text("确认后将在下次启动时恢复。请先为当前数据创建备份；恢复前的记录不会合并到新库。")
                    .foregroundStyle(.secondary)
            }
            if scheduled {
                Section {
                    Label("恢复已准备好", systemImage: "checkmark.circle")
                    Text("请关闭并重新打开 Trace 以完成恢复。")
                    Button("取消待执行的恢复", role: .destructive) {
                        do { try TraceRestoreRequest.cancel(for: store); scheduled = false }
                        catch { self.error = error.localizedDescription }
                    }
                    .accessibilityIdentifier("cancel-pending-restore")
                }
            } else {
                Section {
                    Button("选择 Trace 备份") { showImporter = true }
                        .disabled(isPreparing)
                        .accessibilityIdentifier("choose-trace-backup")
                    if isPreparing {
                        ProgressView("正在校验并准备恢复…")
                        Button("取消") { preparation?.cancel() }
                    }
                    if let candidate {
                        LabeledContent("备份时间", value: candidate.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("记录数量", value: candidate.recordCount.formatted())
                        Button("准备替换本机数据", role: .destructive) { showConfirmation = true }
                            .disabled(isPreparing)
                            .accessibilityIdentifier("confirm-trace-restore")
                    }
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("restore-error") }
            }
            if lastOutcome == "completed" {
                Section { Text("上次恢复已完成") }
            } else if lastOutcome == "rolledBack" {
                Section { Text("上次恢复中断，已回到恢复前的数据") }
            }
        }
        .navigationTitle("恢复 Trace 备份")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { scheduled = FileManager.default.fileExists(atPath: TraceRestoreRequest.directory(for: store).path) }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            prepare(url)
        }
        .alert("替换本机 Trace 数据？", isPresented: $showConfirmation) {
            Button("取消", role: .cancel) {}
            Button("确认替换", role: .destructive) { schedule() }
        } message: {
            Text("选中的备份将完整替换当前记录、偏好与回顾历史。下次启动时应用，系统相册和 Apple 健康原始数据不受影响。")
        }
        .onDisappear {
            preparation?.cancel()
            if let candidate { try? FileManager.default.removeItem(at: candidate.directory) }
            candidate = nil
        }
    }

    private func prepare(_ url: URL) {
        if let candidate { try? FileManager.default.removeItem(at: candidate.directory) }
        candidate = nil
        error = nil
        isPreparing = true
        preparation = Task {
            let work = Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try TraceRestoreRequest.prepare(url)
            }
            do {
                let prepared = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
                if Task.isCancelled { try? FileManager.default.removeItem(at: prepared.directory) }
                else { candidate = prepared }
            } catch is CancellationError {
                // Cancellation keeps the current store untouched.
            } catch { self.error = error.localizedDescription }
            isPreparing = false
            preparation = nil
        }
    }

    private func schedule() {
        guard let candidate else { return }
        let live = store
        isPreparing = true
        preparation = Task {
            let work = Task.detached(priority: .userInitiated) {
                try TraceRestoreRequest.schedule(candidate, for: live)
            }
            do {
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try? FileManager.default.removeItem(at: candidate.directory)
                self.candidate = nil
                scheduled = true
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
            isPreparing = false
            preparation = nil
        }
    }
}
