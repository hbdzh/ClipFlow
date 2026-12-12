import AppKit
import SwiftUI
import AVFoundation
import Foundation

struct AIPlaybackCheck: Encodable {
    let playable: Bool
    let reachedPlaying: Bool
    let advancedSeconds: Double
}

struct AISeparationSelfTestReport: Encodable {
    let passed: Bool
    let imported: Bool
    let separationSucceeded: Bool
    let vocalsPlayback: AIPlaybackCheck
    let accompanimentPlayback: AIPlaybackCheck
    let auditionButtonsChecked: Bool?
    let exportSucceeded: Bool
    let cancellationRequestedWhileRunning: Bool
    let cancellationStatus: String
    let cancelledWithoutResult: Bool
    let separationIssue: String?
    let separationFailure: JobFailure?
    let issue: String?
}

@MainActor
private func checkPlayback(_ url: URL) async -> AIPlaybackCheck {
    let asset = AVURLAsset(url: url)
    let playable = (try? await asset.load(.isPlayable)) ?? false
    guard playable else { return AIPlaybackCheck(playable: false, reachedPlaying: false, advancedSeconds: 0) }
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    let start = player.currentTime().seconds
    player.play()
    let deadline = ContinuousClock.now + .seconds(4)
    var reachedPlaying = false
    var advanced = 0.0
    while ContinuousClock.now < deadline {
        reachedPlaying = reachedPlaying || player.timeControlStatus == .playing
        let now = player.currentTime().seconds
        if now.isFinite && start.isFinite { advanced = max(advanced, now - start) }
        if reachedPlaying && advanced > 0.1 { break }
        try? await Task.sleep(for: .milliseconds(100))
    }
    player.pause()
    return AIPlaybackCheck(playable: playable, reachedPlaying: reachedPlaying, advancedSeconds: advanced)
}

@MainActor
func runAISeparationSelfTest() async throws -> AISeparationSelfTestReport {
    _ = NSApplication.shared
    let args = CommandLine.arguments
    func argument(_ name: String) -> URL? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count,
              args[i + 1].hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }
    guard let source = argument("--ai-source"), let longSource = argument("--ai-cancel-source"),
          let destination = argument("--ai-export") else {
        throw CheckFailure(message: "AI self-test requires absolute --ai-source, --ai-cancel-source and --ai-export")
    }
    let model = AISeparationModel()
    let restoreDeadline = ContinuousClock.now + .seconds(30)
    while model.isRestoringComponents && ContinuousClock.now < restoreDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    guard model.configurationReady else { throw CheckFailure(message: "AI self-test components are not configured") }
    await model.importSource(source)
    let imported = model.sourceURL == source
    await model.start()
    let result = model.resultDirectory
    let succeeded = result != nil && model.issue == nil
    let separationIssue = model.issue
    let separationFailure = model.lastCoreFailure
    let emptyPlayback = AIPlaybackCheck(playable: false, reachedPlaying: false, advancedSeconds: 0)
    let vocals = if let result { await checkPlayback(result.appendingPathComponent("vocals.wav")) } else { emptyPlayback }
    let accompaniment = if let result { await checkPlayback(result.appendingPathComponent("accompaniment.wav")) } else { emptyPlayback }
    let exerciseButtons = args.contains("--exercise-buttons")
    if let result, exerciseButtons {
        try await checkAuditionButtons(model, source: source, directory: result)
    }
    if succeeded { await model.export(to: destination) }
    let exported = model.status == "两条音轨已导出。" && model.issue == nil
    await model.importSource(longSource)
    let task = Task { await model.start() }
    let deadline = ContinuousClock.now + .seconds(30)
    while model.activeJobState != "running" && ContinuousClock.now < deadline {
        if model.issue != nil { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let running = model.activeJobState == "running"
    if running { await model.cancel() }
    await task.value
    let cancellationStatus = model.status
    let cancelled = cancellationStatus == "已取消。" && model.resultDirectory == nil
    let issue = model.issue
    try await model.shutdown()
    let played = [vocals, accompaniment].allSatisfy { $0.playable && $0.reachedPlaying && $0.advancedSeconds > 0.1 }
    return AISeparationSelfTestReport(passed: imported && succeeded && played && exported && running && cancelled,
        imported: imported, separationSucceeded: succeeded, vocalsPlayback: vocals,
        accompanimentPlayback: accompaniment, auditionButtonsChecked: exerciseButtons ? result != nil : nil,
        exportSucceeded: exported,
        cancellationRequestedWhileRunning: running, cancellationStatus: cancellationStatus,
        cancelledWithoutResult: cancelled, separationIssue: separationIssue,
        separationFailure: separationFailure, issue: issue)
}


// Drive the actual SwiftUI controls while both background waveform jobs are
// active. Direct AVPlayer tests cannot detect a disabled transport.
@MainActor
private func checkAuditionButtons(_ model: AISeparationModel, source: URL, directory: URL) async throws {
    let audition = model.audition
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 740),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let view = NSHostingView(rootView: StudioAudioContent(model: model, audition: audition))
    window.contentView = view
    window.makeKeyAndOrderFront(nil)
    defer { window.orderOut(nil) }
    func find(_ view: NSView, _ id: String) -> AuditionTestMarker.Marker? {
        if let marker = view as? AuditionTestMarker.Marker, marker.identifier?.rawValue == id, !marker.isHiddenOrHasHiddenAncestor, !marker.visibleRect.isEmpty { return marker }
        for child in view.subviews {
            if let button = find(child, id) { return button }
        }
        return nil
    }
    func press(_ id: String) throws {
        guard let button = find(view, id), button.enabled else {
            throw CheckFailure(message: "Inaccessible or disabled control: \(id)")
        }
        let rect = button.convert(button.bounds, to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: rect.midX, y: rect.midY),
                      modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                      windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw CheckFailure(message: "No mouse event")
            }
            window.sendEvent(event)
        }
    }
    try await Task.sleep(for: .milliseconds(300))
    async let original: Void = audition.loadSourceWaveform(url: source)
    async let stems: Void = audition.loadWaveforms(directory: directory)
    try await Task.sleep(for: .milliseconds(50))
    for id in ["ai-play-source", "ai-play-mix", "ai-play-vocals", "ai-play-accompaniment"] {
        await audition.seek(to: 0)
        try press(id)
        let deadline = ContinuousClock.now + .seconds(8)
        while audition.seconds < 0.1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let active = switch id {
        case "ai-play-source": audition.isSourcePlaying
        case "ai-play-mix": audition.isMixPlaying
        case "ai-play-vocals": audition.playing == .vocals
        default: audition.playing == .accompaniment
        }
        guard active, audition.seconds >= 0.1, !audition.loading else {
            throw CheckFailure(message: "Playback failed: \(id), \(audition.issue ?? "no update")")
        }
        try press(id)
        try await Task.sleep(for: .milliseconds(150))
        guard audition.playing == nil, !audition.isMixPlaying, !audition.isSourcePlaying else {
            throw CheckFailure(message: "Pause failed: \(id)")
        }
    }
    _ = await (original, stems)
    guard !audition.loading, audition.waveforms.count == 2, !audition.sourceWaveform.isEmpty,
          find(view, "ai-export-mix")?.enabled == true else {
        throw CheckFailure(message: "Waveform completion disabled transport or mix export")
    }
}

struct AuditionTestMarker: NSViewRepresentable {
    final class Marker: NSView {
        var enabled = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let name: String
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        view.identifier = NSUserInterfaceItemIdentifier(name)
        view.enabled = context.environment.isEnabled
    }
}
