import AppKit
import AVFoundation
import SwiftUI

// The production workspace follows the structure of the approved visual prototype.
struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceModel
    let preview: PreviewController
    @State private var previewReady = false
    @ObservedObject private var navigation = WorkspaceNavigation.shared
    @ObservedObject private var ai = AISeparationModel.shared
    private let audition = AISeparationModel.shared.audition
    @State private var waveformRevision = 0
    @ObservedObject private var shutdown = ApplicationShutdown.shared
    @State private var visibility: NavigationSplitViewVisibility = .all
    @State private var retryAfterDismiss: UUID?
    private var hasInspector: Bool {
        audio ? ai.sourceURL != nil || ai.componentIssue != nil || ai.canConfigure || ai.isRunning : model.mediaInfo != nil
    }
    @State private var tab = 0
    @State private var dropTargeted = false
    private var audio: Bool { navigation.selection == 1 }

    var body: some View {
        StudioWorkspaceLayout(visibility: $visibility, inspectorPresented: .constant(navigation.inspector && hasInspector)) {
            StudioSidebar(model: model, ai: ai, audio: audio)
        } content: {
            VStack(spacing: 14) {
                if audio {
                    if let issue = ai.issue ?? ai.historyIssue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if ai.previousAttemptInterrupted { Text("上次分离未完成，请重新开始。").foregroundStyle(.secondary) }
                    if ai.sourceURL == nil {
                        StudioImportView(audio: true, enabled: ai.canChooseSource) { Task { await ai.chooseSource() } }
                    } else { StudioAudioContent(model: ai, audition: audition) }
                } else {
                    if model.sourceURL == nil {
                        StudioImportView(audio: false, enabled: model.canImport, action: model.chooseInput)
                    } else if model.mediaInfo == nil {
                        if let asset = model.assets.first(where: { $0.id == model.selectedAssetId }) {
                            if ["waiting", "probing"].contains(asset.state) {
                                ProgressView("正在读取 \(asset.url.lastPathComponent)…").padding(60)
                            } else {
                                ContentUnavailableView {
                                    Label(asset.state == "cancelled" ? "已停止读取" : "素材无法打开", systemImage: "film")
                                } description: { Text(asset.url.lastPathComponent) } actions: {
                                    Button("移除素材") { Task { await model.removeAsset(id: asset.id) } }.disabled(!model.canRemoveAsset(asset.id))
                                    Button("导入其他媒体…") { model.chooseInput() }.disabled(!model.canImport)
                                }
                            }
                        }
                    } else { StudioEditingContent(model: model, preview: preview) }
                    if let issue = model.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
            }.frame(maxHeight: .infinity, alignment: (audio ? ai.sourceURL == nil : model.mediaInfo == nil) ? .center : .top)
        } inspector: {
            StudioInspector(model: model, previewReady: previewReady, ai: ai, audio: audio, tab: $tab)
        }
        .frame(minWidth: 1050, minHeight: 680)
        // The library and inspector do not depend on every playback tick.
        .onReceive(preview.$ready.removeDuplicates()) { previewReady = $0 }
        .onReceive(audition.$waveformResetRevision.removeDuplicates()) { waveformRevision = $0 }
        .focusedSceneValue(\.workspaceCommands, WorkspaceCommandState(
            audio: audio, inspector: navigation.inspector, hasInspector: hasInspector,
            canEdit: !audio && model.canEdit, canMark: !audio && model.canEdit && previewReady,
            canImport: audio ? ai.canChooseSource : model.canImport,
            canSubmit: audio ? ai.canStart : model.canExport,
            canBatch: !audio && model.canSubmitBatch, canExportAudio: audio && ai.canExport
        ))
        .toolbar {
            ToolbarItem(placement: .principal) {
                StudioWorkspacePicker(selection: $navigation.selection)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { navigation.importCurrent() } label: { Label(audio ? "选择音频" : "导入媒体", systemImage: "plus") }
                    .disabled(audio ? !ai.canChooseSource : !model.canImport).accessibilityIdentifier("import-media")
                    .help(audio ? "选择音频  ⌘O" : "导入媒体  ⌘O")
                Button { navigation.toolsPresented = true } label: { Label("媒体组件", systemImage: "gearshape") }
                    .help("媒体组件")
                Button { navigation.tasksPresented = true } label: { Label("任务详情", systemImage: "list.bullet.rectangle") }
                    .help("任务详情  ⌘J")
                Button { navigation.inspector.toggle() } label: { Label("检查器", systemImage: "sidebar.right") }.disabled(!hasInspector)
                    .help(navigation.inspector && hasInspector ? "隐藏检查器  ⌥⌘I" : "显示检查器  ⌥⌘I")
            }
        }
        .sheet(isPresented: $navigation.tasksPresented, onDismiss: {
            guard let id = retryAfterDismiss else { return }
            retryAfterDismiss = nil
            model.chooseRetryOutput(id)
        }) {
            StudioTaskSheet(model: model, ai: ai, audio: audio, presented: $navigation.tasksPresented, retryAfterDismiss: $retryAfterDismiss)
        }
        .sheet(isPresented: $navigation.toolsPresented) { StudioToolsSheet(model: model, presented: $navigation.toolsPresented) }
        .sheet(item: $model.storagePreview, onDismiss: { model.cancelStoragePreview() }) { value in
            ExportSpaceConfirmation(model: model, preview: value).interactiveDismissDisabled()
        }
        .dropDestination(for: URL.self) { urls, _ in
            if audio {
                guard ai.canChooseSource else { return false }
                Task { await ai.chooseAudioURLs(urls) }
                return true
            }
            guard model.canImport else { return false }
            Task { await model.importURLs(urls) }; return true
        } isTargeted: { dropTargeted = $0 && (audio ? ai.canChooseSource : model.canImport) }
        .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, lineWidth: 3).background(.tint.opacity(0.08)).allowsHitTesting(false) } }
        .background { if !audio { PlaybackKeyboard(model: model, preview: preview) } }
        .task(id: "\(audio)|\(ai.resultDirectory?.absoluteString ?? "")|\(waveformRevision)") {
            if audio, let directory = ai.resultDirectory { await audition.loadWaveforms(directory: directory) }
        }
        .task(id: "\(audio)|\(ai.sourceURL?.absoluteString ?? "")|\(ai.isRunning)|\(waveformRevision)") {
            if audio, !ai.isRunning, let source = ai.sourceURL { await audition.loadSourceWaveform(url: source) }
        }
        .onDisappear { Task { await ai.stopAudition() } }
        .onChange(of: navigation.selection) { _, selection in
            if selection == 1 { preview.pause() }
            else { audition.pause() }
        }
        .safeAreaInset(edge: .bottom) {
            if model.pendingQueue != nil && !model.pendingQueueNeedsConfirmation && !model.isSubmitting && !model.unconfirmedCleanup {
                HStack {
                    Text("导出提交结果待确认。")
                    Button("重新读取提交回执") { Task { await model.resolveQueueSubmission() } }
                }.padding(10)
            }
            if !audio && (model.isImporting || model.isPreparingAudioPreview || model.isSubmitting || model.isExporting || model.isConnecting) {
                HStack {
                    ProgressView().controlSize(.small)
                    if model.isImporting || model.isPreparingAudioPreview {
                        Text(model.importActivity).lineLimit(1).truncationMode(.middle)
                        Button("停止导入") { Task { await model.cancelImport() } }
                    }
                    if model.isSubmitting || model.isExporting || model.isConnecting {
                        let message = model.isExporting && !model.isSubmitting ? model.queueActivity : model.status
                        Text(message).lineLimit(1).truncationMode(.middle).help(message)
                    }
                    Spacer()
                    if model.isSubmitting && model.pendingQueue != nil {
                        Button("取消本批提交") { model.cancelPendingSubmission() }.disabled(model.queueCancelRequested)
                    }
                    if model.isExporting { Button("查看任务") { navigation.tasksPresented = true } }
                }.padding(10).background(.bar)
            }
            if audio && ai.isRunning && !navigation.inspector {
                HStack { ProgressView().controlSize(.small); Text(ai.status); Spacer()
                    if ai.canCancel { Button("取消任务") { Task { await ai.cancel() } } }
                }.padding(10).background(.bar)
            }
            if let issue = shutdown.issue {
                HStack { Text(issue).foregroundStyle(.orange); Spacer(); Button("重试安全关闭") { Task { try? await shutdown.shutdown() } } }.padding(12)
            }
        }
    }
}

struct StudioRecentTaskRow: View {
    let item: WorkspaceTask
    @ObservedObject var model: WorkspaceModel
    private var title: String { item.state == "succeeded" ? item.destinationName : item.sourceName }

    var body: some View {
        HStack(spacing: 9) {
            StudioTaskSymbol(state: item.state)
                .frame(width: 22, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(studioState(item.state))
                    Text("·")
                    Text(item.createdAt, format: .dateTime.hour().minute())
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.state == "succeeded" {
                Menu {
                    actions
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("任务操作")
                .accessibilityLabel("任务操作，\(title)")
            }
        }
        .padding(.vertical, 3)
        .help("素材：" + item.sourceName + "\n输出：" + item.destinationName)
        .contextMenu { if item.state == "succeeded" { actions } }
    }

    @ViewBuilder private var actions: some View {
        Button("打开结果", systemImage: "arrow.up.forward.app") { model.openResult(taskId: item.id) }
        Button("在 Finder 显示", systemImage: "folder") { model.revealResult(taskId: item.id) }
        Divider()
        Button("重新授权…", systemImage: "key") { model.reauthorizeResult(taskId: item.id) }
    }
}

struct StudioEditingContent: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var preview: PreviewController
    private var geometry: VideoPreviewGeometry? {
        guard model.strategy == .transcodeStandard, model.connection?.capabilities.features["video_transform_v1"]?.available == true,
              model.mediaInfo?.core003DisplayMetadataSupported == true,
              let stream = model.mediaInfo?.streams.first(where: { $0.codecType == "video" }), stream.sampleAspectRatio == "1:1",
              let width = stream.width, let height = stream.height else { return nil }
        return VideoPreviewGeometry(sourceWidth: width, sourceHeight: height, transform: model.videoTransform)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.sourceURL?.lastPathComponent ?? "开始创作").font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                    Text((model.mediaInfo?.isAudioOnly == true ? "音频素材" : "视频素材") + " · " + studioTime(model.mediaInfo?.durationUs ?? 0, precise: true)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if let info = model.mediaInfo {
                    Text(info.streams.filter { $0.codecType == "video" }.map { stream in (stream.codecName ?? "视频").uppercased() + (stream.width.map { "   \($0) × \(stream.height ?? 0)" } ?? "") }.joined(separator: " "))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }.padding(.bottom, 4)
            StudioVideoStage(audioOnly: model.mediaInfo?.isAudioOnly == true) {
                ZStack {
                    Color.black
                    if model.mediaInfo?.isAudioOnly == true {
                        LinearGradient(colors: [Color.indigo.opacity(0.45), Color.blue.opacity(0.18)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        if preview.ready {
                            VStack(spacing: 12) {
                                Image(systemName: "headphones").font(.system(size: 38, weight: .light))
                                Text("原音试听").font(.headline)
                            }.foregroundStyle(.white)
                        }
                    } else if let geometry {
                        TransformedNativePreview(player: preview.player, geometry: geometry, transform: model.videoTransform)
                    } else { NativePreview(player: preview.player) }
                    if !preview.ready {
                        Label(preview.status, systemImage: "play.rectangle").foregroundStyle(.white.opacity(0.85)).padding()
                    }
                }
            } controls: {
                HStack(spacing: 12) {
                    Button { preview.togglePlayback() } label: { Image(systemName: preview.playing ? "pause.fill" : "play.fill") }
                        .buttonStyle(.plain).disabled(!preview.ready || model.stopping || model.unconfirmedCleanup).accessibilityIdentifier("preview-play").accessibilityLabel(preview.playing ? "暂停" : "播放")
                        .help(preview.playing ? "暂停" : "播放")
                    Text(studioTime(preview.positionUs, precise: true)).font(.callout.monospacedDigit()).accessibilityIdentifier("preview-position")
                    if let info = model.mediaInfo, info.durationUs > 0 {
                        Slider(value: Binding(get: { Double(preview.positionUs) }, set: { value in
                            guard let us = Int64(exactly: value.rounded()) else { return }; preview.scrub(to: us)
                        }), in: 0...Double(info.durationUs)).tint(.white).disabled(!preview.ready).accessibilityLabel("预览播放位置")
                    } else { Spacer() }
                    Text(studioTime(model.mediaInfo?.durationUs ?? 0)).foregroundStyle(.white.opacity(0.78)).font(.callout.monospacedDigit())
                    if model.mediaInfo?.isAudioOnly != true {
                        Button { Task { await model.stepPreviewFrame(direction: -1) } } label: { Image(systemName: "backward.frame") }.disabled(!model.canStepPreviewFrame).help("上一帧  ⌥←").accessibilityLabel("上一帧")
                        Button { Task { await model.stepPreviewFrame(direction: 1) } } label: { Image(systemName: "forward.frame") }.disabled(!model.canStepPreviewFrame).help("下一帧  ⌥→").accessibilityLabel("下一帧")
                    }
                }.buttonStyle(.plain)
            }
            if !model.videoTransform.isIdentity && geometry == nil {
                Label("当前预览显示原画，未应用画面变换。", systemImage: "eye.slash").foregroundStyle(.secondary)
            }
            if model.mediaInfo?.isAudioOnly != true { timeline }
            if let task = model.displayedTasks.first(where: { $0.sourceAssetId == model.selectedAssetId }),
               task.state == "succeeded" {
                HStack {
                    Label(task.destinationName, systemImage: "checkmark.circle.fill")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("查看详情") { WorkspaceNavigation.shared.tasksPresented = true }
                    Button("在 Finder 显示") { model.revealResult(taskId: task.id) }
                }.controlSize(.small)
            }

        }
    }
    private func jumpButton(_ title: String, time: Int64) -> some View {
        Button {
            preview.pause()
            preview.scrub(to: time)
        } label: {
            Text("\(title)  \(studioTime(time, precise: true))")
        }
        .buttonStyle(.link).disabled(!preview.ready || model.stopping || model.unconfirmedCleanup)
        .help("跳到" + title)
    }

    private var timeline: some View {
        StudioContentCard {
            HStack {
                Label("时间线", systemImage: "film").font(.headline); Spacer()
                Button { model.resetRange() } label: { Label("重置区间", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.borderless).disabled(!model.canEdit).help("重置区间  ⇧⌘R")
            }
            if let info = model.mediaInfo, info.durationUs > 0 {
                TimelineRangeControl(duration: info.durationUs,
                    start: Binding(get: { parseTimeText(model.startText) ?? 0 }, set: { model.startText = timeText($0) }),
                    end: Binding(get: { parseTimeText(model.endText) ?? info.durationUs }, set: { model.endText = timeText($0) }),
                    position: preview.positionUs, enabled: model.canEdit, thumbnails: preview.timelineThumbnails) { time in
                    guard preview.ready else { return }
                    preview.scrub(to: time)
                }.id(model.selectedAssetId)
                if let range = model.selectedRange {
                    HStack(spacing: 6) {
                        jumpButton("入点", time: range.startUs)
                        Spacer(minLength: 0)
                        Text("选中  \(studioTime(range.endUs - range.startUs, precise: true))")
                            .foregroundStyle(.primary).fontWeight(.medium)
                        Spacer(minLength: 0)
                        jumpButton("出点", time: range.endUs)
                    }.font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
                }
            } else { Text("导入视频后可定位播放位置并选择区间。").font(.callout).foregroundStyle(.secondary) }
        }.accessibilityIdentifier("editing-timeline")
    }
}

func studioTime(_ us: Int64, precise: Bool = false) -> String {
    let seconds = max(0, us / 1_000_000)
    let clock = seconds < 3600 ? String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
        : String(format: "%lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
    return precise ? clock + String(format: ".%03lld", max(0, us % 1_000_000) / 1000) : clock
}

struct StudioInspector: View {
    @ObservedObject var model: WorkspaceModel
    let previewReady: Bool
    @ObservedObject var ai: AISeparationModel
    let audio: Bool
    @Binding var tab: Int
    var body: some View {
        StudioInspectorLayout(audio: audio || model.mediaInfo?.isAudioOnly == true, tab: $tab) {
            if audio { audioSettings }
            else {
                if model.mediaInfo?.isAudioOnly == true {
                    Label("原音试听", systemImage: "waveform").font(.headline)
                    Text("纯音频不参与视频批处理。切换到音源分离可分别试听人声与伴奏。").foregroundStyle(.secondary)
                    if let stream = model.mediaInfo?.streams.first(where: { $0.codecType == "audio" }) {
                        LabeledContent("编码", value: stream.codecName?.uppercased() ?? "未知")
                        if let rate = stream.sampleRate { LabeledContent("采样率", value: rate + " Hz") }
                        if let count = stream.channels { LabeledContent("声道", value: String(count)) }
                    }
                } else if tab == 0 {
                    rangeSettings
                    if model.connection?.capabilities.features["video_transform_v1"]?.available == true || !model.videoTransform.isIdentity {
                        Divider(); videoSettings
                    }
                }
                else { outputAudioSettings }
                if model.mediaInfo?.isAudioOnly != true { Divider(); outputSettings }
            }
        } action: {
            if !audio && model.mediaInfo?.isAudioOnly == true {
                Button {
                    guard let url = model.sourceURL else { return }
                    Task {
                        await ai.chooseAudioURLs([url])
                        if ai.sourceURL == url || ai.issue != nil { WorkspaceNavigation.shared.selection = 1 }
                    }
                } label: { Label("在音源分离中打开", systemImage: "waveform").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!ai.canChooseSource)
            } else {
                Button {
                    if audio { Task { await ai.requestStart() } } else { model.chooseOutput() }
                } label: { Label(audio ? (ai.resultDirectory != nil ? "重新分离" : "开始分离") : "选择位置并导出…", systemImage: audio ? "waveform" : "square.and.arrow.up").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(audio ? !ai.canStart : !model.canExport)
                    .accessibilityIdentifier(audio ? "ai-start" : "export-media")
            }
        }
    }
    private var videoSettings: some View {
        StudioTransformControls(rotation: $model.videoTransform.rotationDegrees,
                                scale: $model.videoTransform.scalePercent,
                                offsetX: $model.videoTransform.offsetX,
                                offsetY: $model.videoTransform.offsetY,
                                controlsEnabled: model.canEdit && model.strategy == .transcodeStandard && model.connection?.capabilities.features["video_transform_v1"]?.available == true,
                                resetEnabled: model.canEdit && !model.videoTransform.isIdentity,
                                showModeWarning: !model.videoTransform.isIdentity && model.strategy != .transcodeStandard) {
            model.videoTransform = .identity
        }
    }
    private var rangeSettings: some View {
        StudioTrimControls(start: $model.startText, end: $model.endText,
                           editingEnabled: model.canEdit, pointsEnabled: previewReady && model.canEdit,
                           issue: model.rangeIssue, setInPoint: model.setInPoint, setOutPoint: model.setOutPoint)
    }
    private var outputAudioSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("音频设置").font(.headline)
            if model.mediaInfo?.streams.contains(where: { $0.codecType == "audio" }) != true {
                Text("此视频没有音轨。").foregroundStyle(.secondary)
            } else if model.strategy.transcodePreset != nil {
                Picker("输出音轨", selection: $model.audioSelection) {
                    Text("保留全部支持音轨").tag(AudioSelection.all); Text("无音轨").tag(AudioSelection.none)
                    ForEach(model.mediaInfo?.streams.filter { $0.codecType == "audio" } ?? [], id: \.index) { stream in
                        Text("轨道 \(stream.index) · \(stream.language ?? "未标语言")").tag(AudioSelection.one(index: stream.index))
                    }
                }.accessibilityIdentifier("audio-selection")
            } else { Text("转码时可选择音轨，剪辑时保留全部支持的音轨。").font(.callout).foregroundStyle(.secondary) }
        }
    }
    private var outputSettings: some View {
        StudioExportControls(selection: $model.strategy,
                             fast: .streamCopyV1, accurate: .accurateReencode,
                             standard: .transcodeStandard, compact: .transcode720p,
                             editingEnabled: model.canEdit, isReencoded: model.strategy.isReencoded) {
            if model.strategy.transcodePreset != nil {
                Text(model.strategy == .transcode720p ? "按比例缩小至 720p 以内，不放大小尺寸视频。" : "按原始尺寸转码，使用 H.264 视频编码。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.strategy == .streamCopyV1 && model.supportsPacketCheck {
                Toggle("逐帧深度校验", isOn: $model.deepCopyCheck).disabled(!model.canEdit)
                Text(model.deepCopyCheck ? "逐帧比对源片段和导出视频，耗时较长。" : "核对所有音视频包和时间戳，解码检查片头和片尾。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.needsComponentCheck {
                Text("媒体组件已变更，请重新检测。").foregroundStyle(.orange)
            } else if !model.supports(model.strategy) {
                Text("当前组件不支持此模式，请更换导出模式或检查媒体组件。").foregroundStyle(.orange)
            } else if model.mediaInfo?.core003DisplayMetadataSupported == false {
                Text("当前视频的色彩标记、显示信息或编辑时间线不满足导出要求。").foregroundStyle(.orange)
            }
            if let range = model.selectedRange {
                HStack {
                    Text("片段时长").foregroundStyle(.secondary)
                    Spacer()
                    Text(studioTime(range.endUs - range.startUs, precise: true)).monospacedDigit()
                }
            }
            if model.batchVideoCount > 1 {
                Divider()
                Text("批量处理").font(.headline)
                Text("每份视频使用各自的区间、音轨和导出模式。").font(.caption).foregroundStyle(.secondary)
                Button { model.chooseBatchOutput() } label: {
                    Label("导出已勾选的 \(model.batchCount) 份视频…", systemImage: "square.stack").frame(maxWidth: .infinity)
                }
                    .disabled(!model.canSubmitBatch).accessibilityIdentifier("batch-export")
            }

        }
    }
    private var audioSettings: some View {
        StudioSeparationSettings(modelName: "人声与伴奏 · UMX-HQ") {
                Text(ai.componentStatus).font(.caption).foregroundStyle(ai.configurationReady ? Color.secondary : Color.orange)
                if ai.canConfigure {
                    Button("导入模型数据…") { Task { await ai.configure() } }.disabled(!ai.canChooseSource).accessibilityIdentifier("ai-configure")
                }
                Link("模型来源与许可", destination: URL(string: "https://zenodo.org/records/3370489")!).font(.caption)
                if let issue = ai.componentIssue { Text(issue).font(.caption).foregroundStyle(.orange) }
        } status: {
            if ai.isRunning {
                HStack {
                    ProgressView().controlSize(.small)
                    if ai.canCancel { Button("取消任务") { Task { await ai.cancel() } } }
                }
            }
            Text(ai.status).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("ai-status")

        }
    }
}

struct StudioAudioContent: View {
    @ObservedObject var model: AISeparationModel
    @ObservedObject var audition: StemPlaybackController
    @State private var sourceDuration = 0.0
    private var displayedDuration: Double { audition.duration > 0 ? audition.duration : sourceDuration }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioAudioHeading(title: model.sourceURL?.lastPathComponent ?? "音源分离",
                               subtitle: model.sourceURL == nil ? "选择音频后开始分离" : "人声与伴奏 · UMX-HQ")
            StudioWaveformPanel {
                if let duration = Int64(exactly: (displayedDuration * 1_000_000).rounded()), duration > 0 {
                    StudioTimeRuler(duration: duration)
                        .environment(\.colorScheme, .dark)
                        .padding(.leading, 110).padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 5)
                }
                sourceTrack
                if model.resultDirectory != nil {
                    track(.vocals, color: .cyan)
                    track(.accompaniment, color: .mint)
                }
            }
            .modifier(AIAuditionKeyboard(model: model))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { transport; Spacer(); playbackPosition }
                VStack(spacing: 10) { HStack { transport }; HStack { playbackPosition } }
            }
            if model.resultDirectory != nil { results }
            if let issue = audition.issue ?? audition.waveformIssue ?? audition.sourceWaveformIssue {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
        }
        .task(id: model.sourceURL) { await loadDuration() }
    }
    @ViewBuilder private var transport: some View {
        if let source = model.sourceURL {
            Button { Task { await audition.toggleSource(url: source) } } label: {
                Label(audition.isSourcePlaying ? "暂停原音" : "播放原音", systemImage: audition.isSourcePlaying ? "pause.fill" : "play.fill")
            }.auditionIdentifier("ai-play-source").disabled(audition.loading || !model.canChooseSource)
        }
        if let directory = model.resultDirectory {
            Button { Task { await audition.toggleMix(directory: directory) } } label: {
                Label(audition.isMixPlaying ? "暂停混音" : "播放混音", systemImage: audition.isMixPlaying ? "pause.fill" : "play.fill")
            }.auditionIdentifier("ai-play-mix").disabled(audition.loading || !model.canExport)
        }
    }
    @ViewBuilder private var playbackPosition: some View {
        Text("\(studioSeconds(audition.seconds)) / \(studioSeconds(displayedDuration))").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        if displayedDuration > 0 {
            Slider(value: Binding(get: { min(audition.seconds, displayedDuration) }, set: { value in Task { await audition.seek(to: value, unloadedDuration: displayedDuration) } }), in: 0...displayedDuration)
                .frame(width: 120).disabled(audition.loading).accessibilityLabel("试听播放位置").accessibilityIdentifier("ai-seek")
        }
    }
    private func loadDuration() async {
        sourceDuration = 0
        guard let url = model.sourceURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let value = try? await AVURLAsset(url: url).load(.duration).seconds
        guard !Task.isCancelled, model.sourceURL == url, let value, value.isFinite, value > 0 else { return }
        sourceDuration = value
    }
    private var sourceTrack: some View {
        HStack(spacing: 0) {
            Label("原始音频", systemImage: "waveform").font(.callout.weight(.medium)).foregroundStyle(.white)
                .frame(width: 110, alignment: .leading).padding(.leading, 18)
            StudioWaveform(peaks: audition.sourceWaveform, color: .white.opacity(0.8), progress: progress, height: model.resultDirectory == nil ? 136 : 66) { fraction in
                Task { await audition.seek(to: displayedDuration * fraction, unloadedDuration: displayedDuration) }
            }.padding(.trailing, 18)
        }.frame(height: model.resultDirectory == nil ? 172 : 79).background(.white.opacity(0.025))
    }
    private func track(_ stem: StemPlaybackController.Stem, color: Color) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Label(stem.title, systemImage: stem == .vocals ? "mic" : "music.note").font(.callout.weight(.medium)).foregroundStyle(.white)
                HStack {
                    Toggle("静音", isOn: Binding(get: { audition.mutedStems.contains(stem) }, set: { audition.setMuted($0, for: stem) })).accessibilityLabel("静音\(stem.title)")
                    Toggle("独奏", isOn: Binding(get: { audition.soloedStems.contains(stem) }, set: { audition.setSoloed($0, for: stem) })).accessibilityLabel("独奏\(stem.title)")
                }.toggleStyle(.button).controlSize(.mini).environment(\.colorScheme, .dark).disabled(!model.canExport)
            }.frame(width: 110, alignment: .leading).padding(.leading, 18)
            StudioWaveform(peaks: audition.waveforms[stem] ?? [], color: color, progress: progress) { fraction in
                Task { await audition.seek(to: displayedDuration * fraction, unloadedDuration: displayedDuration) }
            }.padding(.trailing, 18)
        }.frame(height: 79).background(.white.opacity(0.045))
            .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.08)).frame(height: 1) }
    }
    private var progress: Double { displayedDuration > 0 ? min(max(audition.seconds / displayedDuration, 0), 1) : 0 }
    private var results: some View {
        StudioContentCard {
            HStack {
                Text("分离结果").font(.headline)
                if model.resultDirectory != nil { Label(model.exportedStems ? "双轨已导出" : "分离完成", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
                Spacer()
                Button("导出两条音轨…") { Task { await model.exportResult() } }.disabled(!model.canExport).accessibilityIdentifier("ai-export")
            }
            if let directory = model.resultDirectory {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { result(.vocals, directory: directory); result(.accompaniment, directory: directory) }
                    VStack(spacing: 12) { result(.vocals, directory: directory); result(.accompaniment, directory: directory) }
                }
                HStack {
                    Button("导出混音…") { Task { await model.exportMixResult() } }.auditionIdentifier("ai-export-mix").disabled(!model.canExport || audition.loading)
                    if model.isMixExporting { ProgressView().controlSize(.small); Text(model.status).font(.caption); Button("取消") { Task { await model.cancel() } } }
                }
                Text("混音遵循静音和独奏设置；每轨音量为 50%。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func result(_ stem: StemPlaybackController.Stem, directory: URL) -> some View {
        Button { Task { await audition.toggle(stem, directory: directory) } } label: {
            HStack(spacing: 12) {
                Image(systemName: stem == .vocals ? "mic" : "music.note").font(.title3).foregroundStyle(stem == .vocals ? Color.accentColor : .mint)
                    .frame(width: 42, height: 42).background((stem == .vocals ? Color.accentColor : .mint).opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 4) { Text(stem.title).font(.callout.weight(.semibold)); Text("WAV · 44.1 kHz").font(.caption).foregroundStyle(.secondary) }
                Spacer(); Image(systemName: audition.playing == stem ? "pause.circle.fill" : "play.circle.fill").font(.title2).foregroundStyle(.secondary)
            }.padding(12).frame(maxWidth: .infinity).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).auditionIdentifier(stem == .vocals ? "ai-play-vocals" : "ai-play-accompaniment").disabled(audition.loading || !model.canExport)
    }
}

struct StudioWaveform: View {
    let peaks: [Float]
    let color: Color
    let progress: Double
    var height: CGFloat = 66
    let seek: (Double) -> Void
    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                var grid = Path()
                for index in 0...4 {
                    let x = CGFloat(index) * size.width / 4
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                grid.move(to: CGPoint(x: 0, y: size.height / 2))
                grid.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(grid, with: .color(.white.opacity(0.11)), lineWidth: 1)
                var path = Path()
                for (index, peak) in peaks.enumerated() {
                    let x = (CGFloat(index) + 0.5) * size.width / CGFloat(max(peaks.count, 1))
                    let h = max(1, CGFloat(min(max(peak, 0), 1)) * size.height * 0.48)
                    path.move(to: CGPoint(x: x, y: size.height / 2 - h)); path.addLine(to: CGPoint(x: x, y: size.height / 2 + h))
                }
                context.stroke(path, with: .color(color), lineWidth: max(0.5, min(2, size.width / CGFloat(max(peaks.count, 1)) * 0.65)))
                if !peaks.isEmpty {
                    var line = Path(); let x = size.width * progress
                    line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(line, with: .color(.white.opacity(0.8)), lineWidth: 1)
                }
            }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onEnded { value in
                guard !peaks.isEmpty, geometry.size.width > 0 else { return }; seek(min(max(value.location.x / geometry.size.width, 0), 1))
            })
            if peaks.isEmpty { Text("等待音频波形").font(.caption).foregroundStyle(.white.opacity(0.45)).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.frame(height: height)
    }
}
private func studioSeconds(_ value: Double) -> String {
    guard value.isFinite, value >= 0 else { return "00:00" }
    let seconds = Int(value); return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

private struct StudioTaskSymbol: View {
    let state: String
    var body: some View {
        Group {
            switch state {
            case "succeeded": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case "failed", "unconfirmed", "interrupted": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case "cancelled": Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            case "running": Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tint)
            default: Image(systemName: "clock").foregroundStyle(.secondary)
            }
        }.font(.body).accessibilityHidden(true)
    }
}

struct StudioTaskSheet: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var ai: AISeparationModel
    let audio: Bool
    @Binding var presented: Bool
    @Binding var retryAfterDismiss: UUID?
    @ObservedObject private var ledger = RecentTaskLedger.shared
    @State private var confirmingClear = false
    @State private var confirmingCancel = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text("任务详情").font(.title2.bold()); Spacer(); Button("完成") { presented = false }.keyboardShortcut(.cancelAction) }
            if audio {
                Text(ai.status).font(.callout)
                if let issue = ai.issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                if ai.canCancel { Button("取消任务") { Task { await ai.cancel() } } }
                if let issue = ai.historyIssue ?? ledger.persistenceIssue { Text(issue).foregroundStyle(.orange) }
                List(ledger.aiTasks) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(item.sourceName).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(item.createdAt, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                        }
                        if item.resultDirectoryName != nil {
                            HStack { StudioAudioHistoryActions(item: item, ai: ai) }.controlSize(.small).buttonStyle(.bordered)
                        } else {
                            Text(item.state == "succeeded" ? "已分离，未导出双轨" : studioState(item.state)).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }.overlay { if ledger.aiTasks.isEmpty { Text("暂无分离记录").foregroundStyle(.secondary) } }
            } else {
                HStack {
                    let count = model.tasks.filter { $0.sessionId == model.queueSessionId && !$0.terminal }.count
                    Text(count > 0 ? "正在处理或排队的导出任务共 \(count) 项" : "导出记录 · \(model.tasks.count) 项")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if count > 0 {
                        Button("取消全部导出…") { confirmingCancel = true }
                            .disabled(model.stopping || model.unconfirmedCleanup || model.pendingQueue != nil)
                            .alert("取消所有正在处理和排队的导出？", isPresented: $confirmingCancel) {
                                Button("继续处理", role: .cancel) {}
                                Button("取消全部导出", role: .destructive) { Task { await model.cancelQueue() } }
                            } message: { Text("已完成的文件会保留，音源分离任务不受影响。") }
                    }
                }
                if let issue = model.issue ?? ledger.persistenceIssue {
                    ScrollView { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }.frame(maxHeight: 64)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.displayedTasks.isEmpty {
                            ContentUnavailableView("暂无导出记录", systemImage: "tray", description: Text("开始导出后，可以在这里查看进度和结果。"))
                                .frame(minHeight: 270)
                        }
                        ForEach(model.displayedTasks) { item in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 8) {
                                    StudioTaskSymbol(state: item.state)
                                    Text(item.destinationName.isEmpty ? item.sourceName : item.destinationName)
                                        .font(.headline).lineLimit(1).truncationMode(.middle)
                                        .help(item.destinationName)
                                    Spacer()
                                    Text(studioState(item.state)).font(.callout).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Text(item.mode.title).lineLimit(1)
                                    Spacer()
                                    Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                                }.font(.callout).foregroundStyle(.secondary)
                                DisclosureGroup("素材与区间") {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(item.sourceName).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                                        Text("请求 \(timeText(item.requestedRange.startUs))–\(timeText(item.requestedRange.endUs)) 秒")
                                            .font(.caption.monospacedDigit())
                                        if item.state == "succeeded", let actual = item.actualRange { Text("实际 \(timeText(actual.startUs))–\(timeText(actual.endUs)) 秒").font(.caption.monospacedDigit()) }
                                        if let deviation = item.rangeDeviation {
                                            Text("偏差  \(deviation)").font(.caption.monospacedDigit())
                                            Text("负值表示提前，正值表示延后。").font(.caption).foregroundStyle(.secondary)
                                        }
                                        if item.state == "succeeded", let result = item.result {
                                            if let delta = result.validation?.audioVideoEndDifferenceUs,
                                               result.outputMediaInfo?.streams.contains(where: { $0.codecType == "audio" }) == true {
                                                Text("音视频结束时间最大差值  \(timeText(delta)) 秒").font(.caption.monospacedDigit())
                                            }
                                            if let plan = result.transcodePlan {
                                                Text("画布 \(plan.canvasWidth) × \(plan.canvasHeight) · 内容 \(plan.contentWidth) × \(plan.contentHeight) · \(plan.selectedSourceAudioStreamIndices.count) 条音轨")
                                                    .font(.caption)
                                                if plan.paddingRight > 0 || plan.paddingBottom > 0 {
                                                    Text("右侧补边 \(plan.paddingRight) 像素 · 底部补边 \(plan.paddingBottom) 像素").font(.caption)
                                                }
                                            }
                                        }
                                    }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                                }.font(.callout)
                                if let error = item.failure, item.state != "cancelled" { Text(model.friendlyError(error)).font(.caption).foregroundStyle(.orange) }
                                HStack {
                                    if item.sessionId == model.queueSessionId, !item.terminal, let order = model.queueSnapshot?.queuedJobIds.firstIndex(of: item.coreJobId ?? "") {
                                        Button("上移") { Task { await model.moveQueuedTask(item.id, offset: -1) } }.disabled(order == 0)
                                        Button("下移") { Task { await model.moveQueuedTask(item.id, offset: 1) } }.disabled(order + 1 == model.queuedTasks.count)
                                    }
                                    if !item.terminal { Button("取消任务") { Task { await model.cancelQueue(taskID: item.id) } }.disabled(item.state == "cancelling") }
                                    if ["failed", "cancelled"].contains(item.state), item.sessionId == model.queueSessionId, model.assets.contains(where: { $0.id == item.sourceAssetId }) {
                                        Button("重试并另存为…") { retryAfterDismiss = item.id; presented = false }.disabled(model.isSubmitting || model.pendingQueue != nil || model.stopping || model.unconfirmedCleanup)
                                    }
                                    if item.state == "succeeded" {
                                        Button("打开") { model.openResult(taskId: item.id) }
                                        Button("在 Finder 显示") { model.revealResult(taskId: item.id) }
                                        Button("重新授权…") { model.reauthorizeResult(taskId: item.id) }
                                    }
                                }.controlSize(.small)
                            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)) }
                        }
                    }
                }
            }
            Divider()
            Button("清除已结束的记录…") { confirmingClear = true }
                .disabled(model.isSubmitting || model.pendingQueue != nil || model.unconfirmedCleanup || model.stopping || ai.isRunning ||
                    (!model.tasks.contains(where: \.terminal) && !ledger.aiTasks.contains(where: \.terminal) && ledger.persistenceIssue == nil))
                .help("清除剪辑和音源分离中已结束的记录")
                .alert("清除剪辑与音源分离的任务记录？", isPresented: $confirmingClear) {
                    Button("取消", role: .cancel) {}
                    Button("清除记录", role: .destructive) { model.clearHistory() }
                } message: { Text("仅清除已结束的记录。正在处理的任务、源文件和导出的文件都会保留。") }
        }.padding(24).frame(width: 600, height: 480)
    }
}
struct StudioToolsSheet: View {
    @ObservedObject var model: WorkspaceModel
    @Binding var presented: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text("媒体组件").font(.title2.bold()); Spacer(); Button("完成") { presented = false }.keyboardShortcut(.cancelAction) }
            Text("媒体工具").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow { Text("FFmpeg"); TextField("路径", text: $model.ffmpegPath).disabled(model.active); Button("选择…") { model.chooseTool(ffmpeg: true) }.disabled(model.active) }
                GridRow { Text("ffprobe"); TextField("路径", text: $model.ffprobePath).disabled(model.active); Button("选择…") { model.chooseTool(ffmpeg: false) }.disabled(model.active) }
            }
            if model.isConnecting {
                ProgressView("正在检测媒体组件…").controlSize(.small)
            } else if model.needsComponentCheck {
                Text("请重新检测以确认可用的导出模式。").font(.callout).foregroundStyle(.secondary)
            } else if let connection = model.connection {
                Divider()
                Text("可用功能").font(.headline)
                Text("Core \(connection.version.coreVersion) · \(connection.capabilities.mediaBackend.ffmpegVersion ?? "不可用")").font(.caption).foregroundStyle(.secondary)
                ForEach(ExportStrategy.allCases.filter { $0 != .legacyStreamCopy }, id: \.self) { mode in
                    HStack {
                        Text(mode.title)
                        Spacer()
                        Label(model.supports(mode) ? "可用" : "不可用", systemImage: model.supports(mode) ? "checkmark.circle" : "minus.circle")
                            .foregroundStyle(model.supports(mode) ? Color.green : .secondary)
                    }
                }
            }
            if let issue = model.issue { Text(issue).foregroundStyle(.orange).lineLimit(3) }
            Divider()
            HStack {
                Button("恢复随附组件") { Task { await model.restoreBundledTools() } }.disabled(model.active)
                Spacer()
                Button("重新检测") { Task { await model.connect() } }.disabled(model.active)
            }
        }.padding(24).frame(width: 620)
    }
}

func studioState(_ state: String) -> String {
    ["waiting": "等待读取", "probing": "正在读取", "queued": "等待处理", "running": "处理中",
     "cancelling": "正在取消", "cancelled": "已取消", "succeeded": "已完成", "failed": "未完成",
     "interrupted": "上次会话已中断", "unconfirmed": "结果未确认"][state] ?? state
}

private extension View {
    @ViewBuilder func auditionIdentifier(_ id: String) -> some View {
        #if MEDIASTUDIO_PRODUCTION
        accessibilityIdentifier(id)
        #else
        accessibilityIdentifier(id).background {
            if CommandLine.arguments.contains("--exercise-buttons") {
                AuditionTestMarker(name: id).allowsHitTesting(false)
            }
        }
        #endif
    }
}
