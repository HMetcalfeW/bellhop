import AVFoundation
import Foundation

/// Peak levels of a whole file, `rate` per second, for the clip editor's track.
struct Waveform: Equatable {
    static let rate = 50

    let duration: TimeInterval
    let peaks: [Float]  // 0...1

    /// The largest magnitude in each run of `perBucket` samples; a short last run counts.
    static func peaks(samples: [Float], perBucket: Int) -> [Float] {
        guard perBucket > 0, !samples.isEmpty else { return [] }
        var out: [Float] = []
        out.reserveCapacity(samples.count / perBucket + 1)
        var i = 0
        while i < samples.count {
            let end = min(i + perBucket, samples.count)
            var m: Float = 0
            for k in i..<end { m = max(m, abs(samples[k])) }
            out.append(min(1, m))
            i = end
        }
        return out
    }

    /// Decodes the whole file in the background, a chunk at a time so a long song stays small.
    static func load(_ url: URL) async throws -> Waveform {
        try await Task.detached(priority: .userInitiated) { try decode(url) }.value
    }

    private static func decode(_ url: URL) throws -> Waveform {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        let perBucket = max(1, Int((rate / Double(Self.rate)).rounded()))
        let chunk = AVAudioFrameCount(perBucket * 200)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw ClipError.unreadable
        }
        var peaks: [Float] = []
        var mono = [Float](repeating: 0, count: Int(chunk))
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunk)
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { break }
            for i in 0..<n {
                var m: Float = 0
                for c in 0..<Int(format.channelCount) { m = max(m, abs(data[c][i])) }
                mono[i] = m
            }
            peaks += Self.peaks(samples: Array(mono[0..<n]), perBucket: perBucket)
        }
        return Waveform(duration: Double(file.length) / rate, peaks: peaks)
    }

    /// `count` values for the viewport that starts at `from` and shows `span` seconds: the
    /// largest peak under each column, and 0 where the viewport runs off either end.
    func columns(from: TimeInterval, span: TimeInterval, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        guard span > 0, !peaks.isEmpty else { return out }
        let width = span / Double(count)
        let perSecond = Double(Self.rate)
        for col in 0..<count {
            let lo = Int(((from + Double(col) * width) * perSecond).rounded(.down))
            let hi = max(lo + 1, Int(((from + Double(col + 1) * width) * perSecond).rounded(.up)))
            let a = max(lo, 0), b = min(hi, peaks.count)
            guard a < b else { continue }
            out[col] = peaks[a..<b].max() ?? 0
        }
        return out
    }
}
