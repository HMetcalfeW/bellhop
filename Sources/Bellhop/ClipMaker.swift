import AVFoundation
import Foundation

/// A trimmed window of a source file plus the fade applied to both of its ends.
struct ClipSpec: Equatable {
    static let minLength = 0.3, maxLength = 3.0, maxFade = 0.5
    static let defaultLength = 1.5, defaultFade = 0.08

    var start: TimeInterval
    var length: TimeInterval
    var fade: TimeInterval

    /// Pulls every field into range for a source of `duration` seconds. One fade value
    /// serves both ends, so it is capped at half the length.
    func clamped(to duration: TimeInterval) -> ClipSpec {
        let room = max(0, duration)
        let len = min(max(length, Self.minLength), min(Self.maxLength, room))
        let st = min(max(start, 0), max(0, room - len))
        let fd = min(max(fade, 0), min(Self.maxFade, len / 2))
        return ClipSpec(start: st, length: len, fade: fd)
    }

    /// Linear fade in and out; `t` is seconds from the clip's start.
    func gain(at t: TimeInterval) -> Float {
        guard fade > 0 else { return 1 }
        let g = min(1, t / fade, (length - t) / fade)
        return Float(max(0, g))
    }
}

enum ClipError: Error, Equatable {
    case protected, unreadable, noAudio, tooShort, writeFailed

    var message: String {
        switch self {
        case .protected:
            return "This song is DRM-protected (an Apple Music download), so Bellhop can't clip the file. "
                + "Pick it in Apple Music or Search to clip its preview instead."
        case .unreadable: return "Bellhop can't read this file as audio."
        case .noAudio: return "This file has no audio track."
        case .tooShort: return "This file is shorter than 0.3 s."
        case .writeFailed: return "Bellhop couldn't write the clip."
        }
    }
}

enum ClipMaker {
    /// The first matching problem for what the asset reports, or nil when it can be clipped.
    /// Protection is checked first: protected files also report as unreadable.
    static func classify(readable: Bool, protected: Bool, audioTracks: Int,
                         duration: TimeInterval) -> ClipError? {
        if protected { return .protected }
        if !readable { return .unreadable }
        if audioTracks < 1 { return .noAudio }
        if !(duration >= ClipSpec.minLength) { return .tooShort }
        return nil
    }

    /// Whether `url` can be clipped, and how long it is.
    static func inspect(_ url: URL) async -> Result<TimeInterval, ClipError> {
        let asset = AVURLAsset(url: url)
        let readable: Bool, protected: Bool, tracks: Int, seconds: TimeInterval
        do {
            readable = try await asset.load(.isReadable)
            protected = try await asset.load(.hasProtectedContent)
            tracks = try await asset.loadTracks(withMediaType: .audio).count
            seconds = try await asset.load(.duration).seconds
        } catch {
            return .failure(.unreadable)
        }
        if let problem = classify(readable: readable, protected: protected,
                                  audioTracks: tracks, duration: seconds) {
            return .failure(problem)
        }
        // The asset layer is more forgiving than the file reader used for export.
        guard let file = try? AVAudioFile(forReading: url) else { return .failure(.unreadable) }
        return .success(Double(file.length) / file.processingFormat.sampleRate)
    }

    /// Reads the window, applies the envelope to the PCM, writes AAC to `dest` and returns
    /// the clip's length. A failure leaves no file at `dest` and no partial file beside it.
    static func export(source: URL, spec: ClipSpec, to dest: URL) throws -> TimeInterval {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: source) } catch { throw ClipError.unreadable }
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate > 0, file.length > 0 else { throw ClipError.tooShort }
        let clip = spec.clamped(to: Double(file.length) / rate)
        guard clip.length > 0 else { throw ClipError.tooShort }

        let startFrame = AVAudioFramePosition(clip.start * rate)
        let wanted = AVAudioFrameCount(clip.length * rate)
        let count = min(wanted, AVAudioFrameCount(max(0, file.length - startFrame)))
        guard count > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)
        else { throw ClipError.tooShort }
        do {
            file.framePosition = startFrame
            try file.read(into: input, frameCount: count)
        } catch { throw ClipError.unreadable }

        let channels = AVAudioChannelCount(min(2, format.channelCount))
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                            channels: channels, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: input.frameLength),
              let src = input.floatChannelData, let dst = output.floatChannelData
        else { throw ClipError.writeFailed }
        output.frameLength = input.frameLength
        let frames = Int(input.frameLength)
        for c in 0..<Int(channels) {
            for i in 0..<frames { dst[c][i] = src[c][i] * clip.gain(at: Double(i) / rate) }
        }

        try write(output, rate: rate, channels: channels, to: dest)
        return Double(frames) / rate
    }

    private static func write(_ buffer: AVAudioPCMBuffer, rate: Double, channels: AVAudioChannelCount,
                              to dest: URL) throws {
        let fm = FileManager.default
        let temp = dest.deletingLastPathComponent()
            .appendingPathComponent(".clip-\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: temp) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: Int(channels), AVEncoderBitRateKey: 128_000 * Int(channels) / 2,
        ]
        do {
            // Closing the file flushes the encoder, so it lives in its own scope.
            do {
                let out = try AVAudioFile(forWriting: temp, settings: settings,
                                          commonFormat: .pcmFormatFloat32, interleaved: false)
                try out.write(from: buffer)
            }
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: dest)
            }
        } catch { throw ClipError.writeFailed }
    }
}
