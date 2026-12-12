import AppKit
import Foundation
import SwiftUI

@MainActor
final class WorkspaceDelegate: NSObject, NSApplicationDelegate {
    private var closingWindow: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        NativeHeartbeat.shared.startIfEnabled {
            let media = WorkspaceModel.shared.active
            let aiModel = AISeparationModel.shared
            let ai = aiModel.isRunning || aiModel.isConfiguring || aiModel.isRestoringComponents
            return media && ai ? .mixed : media ? .media : ai ? .ai : .idle
        }
        NativeFilePanels.prepare()
    }
    @objc private func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window.title == AppBrand.name { closingWindow = window }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            do {
                let ai = AISeparationModel.shared
                if !ApplicationShutdown.shared.started && ai.hasUnsavedStems {
                    let alert = NSAlert()
                    alert.messageText = "退出并移除未导出的音轨？"
                    alert.informativeText = "人声和伴奏尚未成组导出。退出会清理临时音轨，已导出的文件会保留。"
                    alert.addButton(withTitle: "返回工作区")
                    alert.addButton(withTitle: "退出").hasDestructiveAction = true
                    if alert.runModal() != .alertSecondButtonReturn {
                        sender.reply(toApplicationShouldTerminate: false)
                        closingWindow?.makeKeyAndOrderFront(nil)
                        sender.activate()
                        return
                    }
                }
                NativeFilePanels.cancelAll()
                try await ApplicationShutdown.shared.shutdown()
                await NativeHeartbeat.shared.stop()
                sender.reply(toApplicationShouldTerminate: true)
            }
            catch {
                sender.reply(toApplicationShouldTerminate: false)
                let window = closingWindow ?? sender.windows.first { $0.canBecomeMain }
                window?.makeKeyAndOrderFront(nil); sender.activate()
                let alert = NSAlert(); alert.messageText = "关闭尚未确认"; alert.informativeText = ApplicationShutdown.shared.issue ?? error.localizedDescription
                alert.addButton(withTitle: "返回工作区")
                if let window { await alert.beginSheetModal(for: window) } else { alert.runModal() }
            }
        }
        return .terminateLater
    }
}
struct MediaStudioSpikeApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceDelegate.self) private var delegate
    var body: some Scene {
        Window(AppBrand.name, id: "workspace") { WorkspaceView(model: .shared, preview: WorkspaceModel.shared.preview) }
            .windowToolbarStyle(.unified)
            .windowResizability(.contentMinSize).defaultSize(width: 1280, height: 800)
            .commands { WorkspaceCommands() }
    }
}

// Observe command availability within the menu hierarchy so it follows
// workspace changes even while the application's scene identity is stable.
private struct WorkspaceCommands: Commands {
    @FocusedValue(\.workspaceCommands) private var state
    private var navigation: WorkspaceNavigation { .shared }
    private var model: WorkspaceModel { .shared }
    private var audio: Bool { state?.audio == true }
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("剪辑与转码") { navigation.show(0) }.keyboardShortcut("1")
            Button("音源分离") { navigation.show(1) }.keyboardShortcut("2")
            Divider()
            Button(state?.inspector == true ? "隐藏检查器" : "显示检查器") {
                if WorkspaceNavigation.acceptsCommand { navigation.inspector.toggle() }
            }.keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(state?.hasInspector != true)
            Button("任务详情…") {
                if WorkspaceNavigation.acceptsCommand { navigation.tasksPresented = true }
            }.keyboardShortcut("j")
            Button("媒体组件…") {
                if WorkspaceNavigation.acceptsCommand { navigation.toolsPresented = true }
            }
        }
        CommandMenu("剪辑") {
            Button("设为入点") {
                if WorkspaceNavigation.acceptsCommand { model.setInPoint() }
            }.keyboardShortcut("[", modifiers: [.command, .option])
                .disabled(state?.canMark != true)
            Button("设为出点") {
                if WorkspaceNavigation.acceptsCommand { model.setOutPoint() }
            }.keyboardShortcut("]", modifiers: [.command, .option])
                .disabled(state?.canMark != true)
            Button("重置区间") {
                if WorkspaceNavigation.acceptsCommand { model.resetRange() }
            }.keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(state?.canEdit != true)
        }
        CommandGroup(after: .newItem) {
            Button(!audio ? "导入媒体…" : "选择音频…") { navigation.importCurrent() }
                .keyboardShortcut("o", modifiers: .command).disabled(state?.canImport != true)
            Button(!audio ? "导出所选区间…" : "开始分离") { navigation.submitCurrent() }
                .keyboardShortcut(.return, modifiers: .command).disabled(state?.canSubmit != true)
            if !audio {
                Button("批量导出已勾选的视频…") {
                    if WorkspaceNavigation.acceptsCommand { model.chooseBatchOutput() }
                }.keyboardShortcut(.return, modifiers: [.command, .shift]).disabled(state?.canBatch != true)
            } else {
                Button("导出两条音轨…") {
                    guard WorkspaceNavigation.acceptsCommand else { return }
                    Task { await AISeparationModel.shared.exportResult() }
                }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(state?.canExportAudio != true)
            }
        }
    }
}
@main struct EntryPoint {
    @MainActor static func main() async {
        #if !MEDIASTUDIO_PRODUCTION
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.keyEncodingStrategy = .convertToSnakeCase
            if CommandLine.arguments.contains("--self-test") {
                let report = try await runSelfTest(); FileHandle.standardOutput.write(try encoder.encode(report)); FileHandle.standardOutput.write(Data("\n".utf8)); exit(0)
            }
            if CommandLine.arguments.contains("--shutdown-self-test") {
                let report = try await runApplicationShutdownSelfTest(); FileHandle.standardOutput.write(try encoder.encode(report)); FileHandle.standardOutput.write(Data("\n".utf8)); exit(report.passed ? 0 : 1)
            }
            if CommandLine.arguments.contains("--media-self-test") {
                let report = try await runMediaSelfTest(); FileHandle.standardOutput.write(try encoder.encode(report)); FileHandle.standardOutput.write(Data("\n".utf8)); exit(report.passed ? 0 : 1)
            }
            if CommandLine.arguments.contains("--ai-self-test") {
                let report = try await runAISeparationSelfTest(); FileHandle.standardOutput.write(try encoder.encode(report)); FileHandle.standardOutput.write(Data("\n".utf8)); exit(report.passed ? 0 : 1)
            }
            if CommandLine.arguments.contains("--workspace-self-test") || CommandLine.arguments.contains("--queue-self-test") {
                let workspaceEncoder = JSONEncoder(); workspaceEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let report = try await runWorkspaceSelfTest(); FileHandle.standardOutput.write(try workspaceEncoder.encode(report)); FileHandle.standardOutput.write(Data("\n".utf8)); exit(report.passed ? 0 : 1)
            }
        } catch { FileHandle.standardError.write(Data("MediaStudio self-test failed: \(error.localizedDescription)\n".utf8)); exit(1) }
        #else
        if CommandLine.arguments.contains(where: { $0.hasSuffix("-self-test") }) {
            FileHandle.standardError.write(Data("Self-tests are not included; rebuild with --self-tests.\n".utf8))
            exit(2)
        }
        #endif
        MediaStudioSpikeApp.main()
    }
}
