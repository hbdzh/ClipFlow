import AppKit
import SwiftUI

struct StudioImportView: View {
    let audio: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            StudioImportSymbol(audio: audio).padding(.bottom, 24)
            Text(audio ? "拖入音频，分离人声与伴奏" : "拖入视频开始剪辑")
                .font(.system(size: 23, weight: .semibold))
            Text(audio ? "支持最长 1 小时的音频，可试听并导出 WAV。" : "可一次导入多个文件，分别剪辑或批量转码。")
                .foregroundStyle(.secondary).padding(.top, 8)
            Button(action: action) {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                    Text(audio ? "选择音频…" : "导入媒体…").fontWeight(.medium)
                    Text("⌘O").opacity(0.8).font(.callout).padding(.leading, 4).accessibilityHidden(true)
                }.padding(.horizontal, 12).padding(.vertical, 3)
            }
            .controlSize(.large).buttonStyle(.borderedProminent).disabled(!enabled)
            .help(audio ? "选择音频  ⌘O" : "导入媒体  ⌘O")
            .padding(.top, 24)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
    }
}

// The two layers echo the video and waveform plates of the app icon.
private struct StudioImportSymbol: View {
    let audio: Bool
    var body: some View {
        ZStack {
            plate(audio ? "film" : "waveform", colors: [.indigo, .purple])
                .rotationEffect(.degrees(10)).offset(x: 20, y: 12).opacity(0.8)
            plate(audio ? "waveform" : "film", colors: [.cyan, .blue, .indigo])
                .rotationEffect(.degrees(-9)).offset(x: -18, y: -10)
        }.frame(width: 114, height: 85).accessibilityHidden(true)
    }

    private func plate(_ symbol: String, colors: [Color]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return Image(systemName: symbol).font(.system(size: 30, weight: .medium))
            .foregroundStyle(.white).frame(width: 76, height: 54)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
            .overlay { shape.strokeBorder(.white.opacity(0.35), lineWidth: 1) }
            .shadow(color: colors[1].opacity(0.2), radius: 9, y: 5)
    }
}

struct StudioSidebar: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var ai: AISeparationModel
    @ObservedObject private var ledger = RecentTaskLedger.shared
    @State private var query = ""
    let audio: Bool

    private func matches(_ name: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query)
    }
    var body: some View {
        VStack(spacing: 0) {
            if !audio && !model.assets.isEmpty {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索素材", text: $query).textFieldStyle(.plain)
                        .onExitCommand { query = "" }
                        .onSubmit {
                            guard !query.isEmpty, let first = model.assets.first(where: { matches($0.url.lastPathComponent) }),
                                  first.id != model.selectedAssetId else { return }
                            Task { await model.selectAsset(id: first.id) }
                        }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清除搜索")
                    }
                }.padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
            List(selection: Binding<UUID?>(
                get: { audio ? nil : model.selectedAssetId },
                set: { id in
                    guard !audio, let id, id != model.selectedAssetId else { return }
                    Task { await model.selectAsset(id: id) }
                }
            )) {
                if audio { audioRows } else { mediaRows }
            }.listStyle(.sidebar)
            if !audio && model.batchVideoCount > 1 {
                Divider()
                let visible = model.assets.filter { $0.canJoinBatch && matches($0.url.lastPathComponent) }
                let checked = visible.count(where: \.includedInBatch)
                let hidden = model.batchCount - checked
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("已勾选 \(model.batchCount) / \(model.batchVideoCount)").monospacedDigit()
                        Spacer()
                        let all = checked == visible.count && checked > 0
                        Button(query.isEmpty ? (all ? "取消全选" : "全选视频") : (all ? "取消匹配项" : "勾选匹配项")) {
                            model.setBatchIncluded(!all, matching: query)
                        }
                        .buttonStyle(.link).disabled(visible.isEmpty)
                        .help(query.isEmpty ? "对媒体库中的全部视频生效" : "仅更改搜索结果中的视频")
                    }
                    if hidden > 0 {
                        Button("含 \(hidden) 项被搜索隐藏的视频") { query = "" }
                            .buttonStyle(.link).font(.caption).help("清除搜索，显示全部视频")
                    }
                }.font(.callout).padding(12)
            }
        }
        .onChange(of: model.assets.count) { old, new in if new > old || new == 0 { query = "" } }
    }

    @ViewBuilder private var mediaRows: some View {
        let filtered = query.isEmpty ? model.assets : model.assets.filter { matches($0.url.lastPathComponent) }
        let showBatch = model.batchVideoCount > 1
        Section {
            if filtered.isEmpty {
                if model.assets.isEmpty {
                    Button { model.chooseInput() } label: {
                        Label("导入媒体…", systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(!model.canImport)
                } else {
                    Text("没有匹配的素材").font(.callout).foregroundStyle(.secondary)
                }
            }
            ForEach(filtered) { item in
                HStack(spacing: 6) {
                    StudioSidebarRow(name: item.url.lastPathComponent, detail: item.info.map { studioTime($0.durationUs) } ?? studioState(item.state),
                                     icon: item.failure != nil ? "exclamationmark.triangle" : item.info?.isAudioOnly == true ? "waveform" : "film",
                                     selected: model.selectedAssetId == item.id)
                    if item.canJoinBatch && showBatch {
                        Toggle("批处理", isOn: Binding(get: { item.includedInBatch }, set: { value in
                            if value != item.includedInBatch { model.toggleBatchAsset(item.id) }
                        })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("批处理，\(item.url.lastPathComponent)")
                            .help(item.includedInBatch ? "从批处理中移除" : "加入批处理")
                    }
                }
                .tag(item.id)
                .help(item.url.lastPathComponent)
                .contextMenu {
                    if item.canJoinBatch && showBatch {
                        Button(item.includedInBatch ? "从批处理中移除" : "加入批处理") { model.toggleBatchAsset(item.id) }
                    }
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                    Divider()
                    Button("移除素材") { Task { await model.removeAsset(id: item.id) } }
                        .disabled(!model.canRemoveAsset(item.id))
                }
            }
        } header: {
            HStack {
                Text("媒体库").badge(model.assets.count)
                Spacer()
                if !model.assets.isEmpty {
                    Button { model.chooseInput() } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("导入媒体…").accessibilityLabel("导入媒体").disabled(!model.canImport)
                }
            }
        }
        Section("最近任务") {
            if model.tasks.isEmpty { Text("暂无导出记录").font(.callout).foregroundStyle(.secondary) }
            ForEach(model.displayedTasks.prefix(5)) { item in StudioRecentTaskRow(item: item, model: model) }
            if !model.tasks.isEmpty {
                Button { WorkspaceNavigation.shared.tasksPresented = true } label: {
                    HStack {
                        Text("查看全部任务")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.medium))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary).padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private var audioRows: some View {
        Section("当前音频") {
            Button { Task { await ai.chooseSource() } } label: {
                StudioSidebarRow(name: ai.sourceURL?.lastPathComponent ?? "选择音频…",
                                 detail: ai.sourceURL == nil ? "从本机导入" : "点按更换音频", icon: "waveform", selected: false)
            }.buttonStyle(.plain).disabled(!ai.canChooseSource).accessibilityIdentifier("ai-import")
        }
        Section("最近分离") {
            if ledger.aiTasks.isEmpty { Text("暂无分离记录").font(.callout).foregroundStyle(.secondary) }
            ForEach(ledger.aiTasks) { item in
                if item.resultDirectoryName != nil {
                    DisclosureGroup {
                        StudioAudioHistoryActions(item: item, ai: ai)
                    } label: { StudioSidebarRow(name: item.sourceName, detail: "已导出", icon: "waveform", selected: false) }
                } else {
                    StudioSidebarRow(name: item.sourceName, detail: item.state == "succeeded" ? "已分离 · 未导出双轨" : studioState(item.state), icon: "waveform", selected: false)
                }
            }
        }
    }
}

struct StudioAudioHistoryActions: View {
    let item: AIHistoryRecord
    @ObservedObject var ai: AISeparationModel
    var body: some View {
        Button("打开人声") { ai.openHistory(item.id, stem: .vocals) }
        Button("打开伴奏") { ai.openHistory(item.id, stem: .accompaniment) }
        Button("在 Finder 显示") { ai.revealHistory(item.id) }
        Button("重新选择结果文件夹…") { Task { await ai.reauthorizeHistory(item.id) } }.disabled(!ai.canChooseSource)
    }
}
