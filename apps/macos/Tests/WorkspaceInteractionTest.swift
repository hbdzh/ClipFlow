import AppKit
import AVFoundation
import Combine
import Foundation

// Compile with the workspace sources (excluding the app entry point).
@main struct WorkspaceInteractionTest {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let args = CommandLine.arguments
        guard args.count == 3 else { throw CheckFailure(message: "Expected a video and an audio fixture") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = URL(fileURLWithPath: args[1])
        let audio = URL(fileURLWithPath: args[2])
        let second = root.appendingPathComponent("second.mp4")
        try FileManager.default.copyItem(at: video, to: second)
        let invalid = root.appendingPathComponent("invalid.mp4")
        try Data("invalid".utf8).write(to: invalid)
        let model = WorkspaceModel(historyPath: root.appendingPathComponent("summary.json"))
        await model.importURLs([video, audio, second, invalid])
        precondition(model.assets.count == 4 && model.assets[3].state == "failed")
        precondition(model.batchCount == 2 && model.assets[1].info?.isAudioOnly == true)
        model.toggleBatchAsset(model.assets[1].id)
        precondition(model.batchCount == 2)
        model.setBatchIncluded(false)
        precondition(model.batchCount == 0 && !model.canSubmitBatch)
        model.setBatchIncluded(true)
        precondition(model.batchCount == 2 && model.canSubmitBatch)
        model.setBatchIncluded(false, matching: "second.mp4")
        precondition(model.batchCount == 1 && model.assets[0].includedInBatch)
        model.setBatchIncluded(true, matching: "second.mp4")
        precondition(model.batchCount == 2)
        precondition(model.preview.ready)
        try await model.preview.seek(normalizedUs: model.mediaInfo!.durationUs)
        model.preview.togglePlayback()
        model.preview.pause()
        try await Task.sleep(for: .milliseconds(250))
        precondition(!model.preview.playing && model.preview.player.rate == 0)
        for step in 1...100 { model.preview.scrub(to: Int64(step) * 10_000) }
        let deadline = ContinuousClock.now + .seconds(3)
        while model.preview.diagnostics.seekNormalizedUs != 1_000_000, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(model.preview.diagnostics.seekCompleted && model.preview.diagnostics.seekNormalizedUs == 1_000_000)
        var updates = 0
        let subscription = model.$assets.dropFirst().sink { _ in updates += 1 }
        model.startText = "0.100000"
        precondition(updates == 1)
        model.saveSelectedEdits()
        precondition(updates == 1)
        subscription.cancel()
        try await model.preview.seek(normalizedUs: 500_000)
        let item = model.preview.player.currentItem
        await model.removeAsset(id: model.assets[2].id)
        precondition(model.preview.player.currentItem === item && model.preview.positionUs > 0)
        model.startText = "bad"
        precondition(!model.canExport)
        model.resetRange()
        precondition(model.selectedRange?.startUs == 0 && model.selectedRange?.endUs == model.mediaInfo?.durationUs)
        model.strategy = .transcode720p
        precondition(model.strategy.filenameSuffix.contains("720p"))
        model.preview.scrub(to: 1_500_000)
        await model.selectAsset(id: model.assets[1].id)
        precondition(!model.canExport && model.preview.positionUs == 0)
        await model.selectAsset(id: model.assets[0].id)
        precondition(model.strategy == .transcode720p)
        var record = WorkspaceTask(id: UUID(), sourceAssetId: model.assets[0].id, sourceName: "input",
            destinationName: "copy", mode: .streamCopyV1, requestedRange: MediaRange(startUs: 1_100_000, endUs: 2_600_000),
            createdAt: Date(), state: "succeeded", actualRange: MediaRange(startUs: 1_000_000, endUs: 3_000_000))
        precondition(record.rangeDeviation == "入点 -0.100000 秒  ·  出点 +0.400000 秒")
        record.actualRange = MediaRange(startUs: Int64.min, endUs: 3_000_000)
        precondition(record.rangeDeviation == nil)
        let destination = root.appendingPathComponent("cancelled.mp4")
        model.queueSubmissionObserver = { [weak model] stage in
            if stage == "before-submit" { model?.cancelPendingSubmission() }
        }
        await model.export(to: destination)
        precondition(model.tasks.first?.state == "cancelled" && !model.isExporting)
        precondition(!FileManager.default.fileExists(atPath: destination.path))
        model.queueSubmissionObserver = nil
        var unchanged = 0
        let refresh = model.objectWillChange.sink { unchanged += 1 }
        for _ in 0..<4 { await model.refreshQueue() }
        precondition(unchanged == 0)
        refresh.cancel()
        let playback = StemPlaybackController()
        await playback.seek(to: 0.5, unloadedDuration: 2)
        precondition(playback.seconds == 0.5)
        try await playback.stop()
        precondition(playback.seconds == 0)
        try await model.shutdown()
        precondition(model.accessDiagnostics.heldLeases == 0)
        print("Workspace interaction checks passed")
    }
}
