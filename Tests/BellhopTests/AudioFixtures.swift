import AVFoundation
import Foundation
import Testing

/// Generated audio for the clip tests. Everything lives in a throwaway temp directory.
enum AudioFixtures {
    static func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bellhop-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A constant-amplitude 440 Hz sine as a 16-bit WAV.
    @discardableResult
    static func tone(in dir: URL, name: String = "tone.wav", seconds: Double, channels: Int = 1,
                     rate: Double = 44100, amplitude: Float = 0.5) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ]
        let frames = AVAudioFrameCount(seconds * rate)
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let fmt = file.processingFormat
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames))
        buf.frameLength = frames
        for c in 0..<channels {
            let d = try #require(buf.floatChannelData)[c]
            for i in 0..<Int(frames) {
                d[i] = amplitude * sinf(2 * .pi * 440 * Float(i) / Float(rate))
            }
        }
        try file.write(from: buf)
        return url
    }

    /// Mono RMS of `[from, from + span)` seconds of channel 0.
    static func rms(of url: URL, from: Double, span: Double) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let start = max(0, AVAudioFramePosition(from * rate))
        let n = AVAudioFrameCount(span * rate)
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n))
        file.framePosition = start
        try file.read(into: buf, frameCount: n)
        let d = try #require(buf.floatChannelData)[0]
        var sum: Float = 0
        for i in 0..<Int(buf.frameLength) { sum += d[i] * d[i] }
        return (sum / Float(max(1, buf.frameLength))).squareRoot()
    }

    static func duration(of url: URL) throws -> (seconds: Double, channels: Int) {
        let file = try AVAudioFile(forReading: url)
        let f = file.processingFormat
        return (Double(file.length) / f.sampleRate, Int(f.channelCount))
    }
}

