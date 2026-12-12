import AVFoundation
import Foundation

/// Bounded, streaming peak extraction for display. The samples and peak
/// normalization never modify the output audio or determine export semantics.
enum StemWaveforms {
    static func read(urls: [URL]) throws -> [[Float]] {
        var result: [[Float]] = []
        for url in urls {
            try Task.checkCancellation()
            result.append(try peaks(url: url))
        }
        return result
    }

    private static func peaks(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let length = file.length
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              format.channelCount > 0, format.channelCount <= 2,
              format.sampleRate.isFinite, format.sampleRate > 0, format.sampleRate <= 192_000,
              length > 0, Double(length) <= format.sampleRate * 6 * 3600,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw CheckFailure(message: "音轨格式或时长不支持生成波形。")
        }
        let channelCount = Int(format.channelCount)
        let count = 512
        var values = [Float](repeating: 0, count: count)
        var position: Int64 = 0
        let deadline = ContinuousClock.now + .seconds(60)
        while position < length {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw CheckFailure(message: "音轨波形读取超时。") }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), length - position)))
            let frames = Int(buffer.frameLength)
            guard frames > 0, Int64(frames) <= length - position, let channels = buffer.floatChannelData else {
                throw CheckFailure(message: "音轨波形读取未完成。")
            }
            // A bin may span buffers. Compute its exclusive frame boundary
            // once, then take the maximum over each contiguous channel slice.
            var first = 0
            while first < frames {
                let bin = Int((position + Int64(first)) * Int64(count) / length)
                let limit = (Int64(bin + 1) * length + Int64(count - 1)) / Int64(count)
                let end = min(frames, Int(limit - position))
                var peak = values[bin]
                for channel in 0..<channelCount {
                    let samples = channels[channel]
                    for frame in first..<end {
                        let sample = samples[frame]
                        guard sample.isFinite else { throw CheckFailure(message: "音轨包含无效采样，无法显示波形。") }
                        peak = max(peak, abs(sample))
                    }
                }
                values[bin] = min(peak, 1)
                first = end
            }
            position += Int64(frames)
        }
        return values
    }
}
