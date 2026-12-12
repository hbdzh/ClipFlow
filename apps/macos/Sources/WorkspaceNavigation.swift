import AppKit
import AVKit
import Combine
import SwiftUI

struct WorkspaceCommandState: Equatable {
    let audio, inspector, hasInspector, canEdit, canMark, canImport, canSubmit, canBatch, canExportAudio: Bool
}

extension FocusedValues {
    @Entry var workspaceCommands: WorkspaceCommandState?
}

/// Native presentation state; media policy and accepted jobs remain in Core.
@MainActor final class WorkspaceNavigation: ObservableObject {
    static let shared = WorkspaceNavigation()
    @Published var selection = 0
    @Published var inspector = true
    @Published var tasksPresented = false
    @Published var toolsPresented = false
    func show(_ workspace: Int) {
        guard Self.acceptsCommand else { return }
        selection = workspace
    }
    static var acceptsCommand: Bool {
        guard !ApplicationShutdown.shared.started, !NativeFilePanels.hasPending, let window = NSApp.keyWindow,
              window.title == AppBrand.name, window.attachedSheet == nil,
              NSApp.modalWindow == nil else { return false }
        return true
    }
    /// Let native controls consume Space/arrows, including SwiftUI controls
    /// whose first responder is a hosting view rather than an NSControl.
    static func acceptsPlayback(in window: NSWindow) -> Bool {
        guard NSApp.keyWindow === window, window.attachedSheet == nil,
              NSApp.modalWindow == nil, !(window.firstResponder is NSTextView),
              !(window.firstResponder is NSControl) else { return false }
        // SwiftUI can report its hosting group while a native checkbox is
        // focused. Only the explicit player view owns global playback keys;
        // all other controls use their normal Space/arrow activation.
        var view = window.firstResponder as? NSView
        while let current = view {
            if current is AVPlayerView { return true }
            view = current.superview
        }
        return false
    }
    func importCurrent() {
        guard Self.acceptsCommand else { return }
        if selection == 0 { WorkspaceModel.shared.chooseInput() }
        else { Task { await AISeparationModel.shared.chooseSource() } }
    }
    func submitCurrent() {
        guard Self.acceptsCommand else { return }
        if selection == 0 { WorkspaceModel.shared.chooseOutput() }
        else { Task { await AISeparationModel.shared.requestStart() } }
    }
}

// A local monitor leaves text editing and accessibility keyboard navigation with AppKit.
struct PlaybackKeyboard: NSViewRepresentable {
    let model: WorkspaceModel
    let preview: PreviewController
    func makeCoordinator() -> Coordinator { Coordinator(model, preview) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(); context.coordinator.install(view: view); return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.remove() }
    @MainActor final class Coordinator {
        private let model: WorkspaceModel
        private let preview: PreviewController
        private var monitor: Any?
        private weak var view: NSView?
        init(_ model: WorkspaceModel, _ preview: PreviewController) { self.model = model; self.preview = preview }
        func install(view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.view?.window, NSApp.keyWindow === window,
                          WorkspaceNavigation.acceptsPlayback(in: window), self.preview.ready,
                          !self.model.stopping, !self.model.unconfirmedCleanup else { return false }
                    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                    if event.keyCode == 49, modifiers.isEmpty {
                        self.preview.togglePlayback(); return true
                    }
                    if modifiers == .option, [123, 124].contains(event.keyCode), self.model.canStepPreviewFrame {
                        let direction = event.keyCode == 123 ? -1 : 1
                        Task { await self.model.stepPreviewFrame(direction: direction) }
                        return true
                    }
                    return false
                }
                return handled ? nil : event
            }
        }
        func remove() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
