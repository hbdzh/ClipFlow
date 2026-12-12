import AppKit
import Foundation
import SwiftUI

struct StorageVolumePreview: Codable, Sendable, Identifiable {
    let volumeIndex: Int
    let itemIndices: [Int]
    let estimatedOutputBytes: UInt64
    let availableStorageBytes: UInt64
    let requiredStorageBytes: UInt64
    let sufficient: Bool
    var id: Int { volumeIndex }
}
struct StoragePreviewResponse: Codable, Sendable {
    let schemaVersion: Int
    let operation: String
    let ready: Bool
    let volumes: [StorageVolumePreview]
    let errors: [QueueRejection]
}
struct ExportSpacePreview: Identifiable {
    let id: String
    let response: StoragePreviewResponse
    let exports: [ActiveExport]
}

extension WorkspaceModel {
    func prepareStoragePreview() async {
        guard let pending = pendingQueue, pendingQueueNeedsConfirmation,
              !isSubmitting, !stopping, !unconfirmedCleanup else { return }
        isSubmitting = true; issue = nil; closed = false
        status = "正在读取目标卷可用空间与 Core 输出预算；尚未提交任务。"
        defer { isSubmitting = false; updatePhase() }
        do {
            let config = pending.exports[0].draft.configuration
            if queueConfiguration != config {
                guard queueRequests.isEmpty else { throw CheckFailure(message: "队列会话配置已冻结；请安全关闭后重新打开工作区更换组件。") }
                try await exportBridge.close(); queueConfiguration = nil
                guard !stopping else { return }
                connection = try await exportBridge.connect(backend: config)
                queueConfiguration = config
            }
            guard !stopping else { return }
            let response = try await exportBridge.storagePreview(items: pending.exports.map(queueRequest))
            guard !stopping, pendingQueue?.token == pending.token else { return }
            if response.errors.contains(where: { $0.code == "CLEANUP_FAILED" }) {
                unconfirmedCleanup = true
                issue = friendlyError(JobFailure(code: "CLEANUP_FAILED", message: ""))
                status = "空间检查未完成；会话与文件访问已保留，请安全关闭。"
                return
            }
            if queueCancelRequested {
                discardStoragePreview()
                status = "已取消空间检查，未提交本批任务。"
                return
            }
            storagePreview = ExportSpacePreview(id: pending.token, response: response, exports: pending.exports)
            status = response.ready ? "请确认输出空间后再开始导出；尚未提交任务。" : "空间检查未通过，尚未提交任务。"
        } catch {
            guard !stopping else { return }
            discardStoragePreview()
            issue = "空间检查未完成：\(error.localizedDescription)"
            status = "本次未提交，请修正原因或选择其他位置。"
        }
    }
    private func discardStoragePreview() {
        guard pendingQueueNeedsConfirmation, let pending = pendingQueue else { return }
        for item in pending.exports { releaseQueueLeases(item.id) }
        pendingQueue = nil; pendingQueueNeedsConfirmation = false; storagePreview = nil
    }
    func cancelStoragePreview() {
        guard !isSubmitting, !stopping, !unconfirmedCleanup, pendingQueueNeedsConfirmation else { return }
        discardStoragePreview()
        status = "已取消这次导出确认；未提交新任务。"
    }
    func confirmStoragePreview() async {
        guard !isSubmitting, !stopping, !unconfirmedCleanup, pendingQueueNeedsConfirmation,
              let value = storagePreview, value.response.ready, pendingQueue?.token == value.id else { return }
        pendingQueueNeedsConfirmation = false; storagePreview = nil
        await resolveQueueSubmission()
    }
}

struct ExportSpaceConfirmation: View {
    @ObservedObject var model: WorkspaceModel
    let preview: ExportSpacePreview
    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
    private func folders(for volume: StorageVolumePreview) -> [String] {
        let paths = volume.itemIndices.compactMap { index in
            preview.exports.indices.contains(index) ? preview.exports[index].destinationURL.deletingLastPathComponent().path : nil
        }
        return Set(paths).sorted()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: preview.response.ready ? "square.and.arrow.up" : "exclamationmark.triangle")
                    .font(.title2).foregroundStyle(preview.response.ready ? Color.accentColor : .orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.response.ready ? "确认导出" : "暂时无法导出").font(.title2.weight(.semibold))
                    Text("共 \(preview.exports.count) 项，确认前不会创建任务或文件。").foregroundStyle(.secondary)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("导出项目").font(.headline)
                        ForEach(preview.exports, id: \.id) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.destinationURL.lastPathComponent).font(.headline).lineLimit(2).truncationMode(.middle)
                                    .help(item.destinationURL.lastPathComponent)
                                Text("源文件  \(item.draft.sourceName)").font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(item.draft.sourceName)
                                Text("\(item.draft.mode.title) · \(timeText(item.draft.range.startUs))–\(timeText(item.draft.range.endUs)) 秒")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                if item.draft.mode.transcodePreset != nil {
                                    Text(item.draft.audioSelection.mode == "none" ? "无音轨" : item.draft.audioSelection.mode == "one" ? "音轨：来源轨道 \(item.draft.audioSelection.streamIndex ?? -1)" : "保留全部支持音轨")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let transform = item.draft.videoTransform {
                                    Text("画面：\(transform.rotationDegrees)° · 缩放 \(transform.scalePercent)% · 位置 X \(transform.offsetX) / Y \(transform.offsetY) 像素")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                    Divider()
                    ForEach(preview.response.volumes) { volume in
                        VStack(alignment: .leading, spacing: 7) {
                            Label(preview.response.volumes.count == 1 ? "输出位置" : "输出位置 \(volume.volumeIndex + 1)", systemImage: "folder").font(.headline)
                            ForEach(folders(for: volume), id: \.self) { path in
                                Text(path).font(.caption).textSelection(.enabled)
                            }
                            spaceRow("当前可用空间", volume.availableStorageBytes)
                                .accessibilityIdentifier("storage-available-\(volume.volumeIndex)")
                            spaceRow("预计输出占用", volume.estimatedOutputBytes)
                                .accessibilityIdentifier("storage-output-budget-\(volume.volumeIndex)")
                            spaceRow("所需空间（含预留）", volume.requiredStorageBytes).fontWeight(.medium)
                                .accessibilityIdentifier("storage-required-\(volume.volumeIndex)")
                            if !volume.sufficient { Text("目标卷空间不足，请取消导出。").foregroundStyle(.orange) }
                        }
                    }
                    ForEach(Array(preview.response.errors.enumerated()), id: \.offset) { _, error in
                        let name = preview.exports.indices.contains(error.index) ? preview.exports[error.index].draft.sourceName : "本批任务"
                        Text("\(name) · \(model.friendlyError(JobFailure(code: error.code, message: error.message)))").foregroundStyle(.orange)
                    }
                }.padding(.trailing, 8)
            }.frame(maxHeight: 330)
            Text("所需空间包含临时文件和清理余量。导出前会再次检查可用空间。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Spacer()
                Button("取消") { model.cancelStoragePreview() }.keyboardShortcut(.cancelAction)
                Button("开始导出") { Task { await model.confirmStoragePreview() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!preview.response.ready || model.isSubmitting || model.stopping)
                    .accessibilityIdentifier("confirm-storage-export")
            }
        }.padding(24).frame(width: 660)
    }

    private func spaceRow(_ title: String, _ size: UInt64) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(bytes(size)).monospacedDigit()
        }
    }
}
