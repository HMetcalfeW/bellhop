import Foundation
import Testing
@testable import Bellhop

@Suite struct WaveformPeakTests {
    @Test func rampGivesTheMaximumOfEachBucket() {
        let ramp: [Float] = (0..<100).map { Float($0) / 100 }
        let p = Waveform.peaks(samples: ramp, perBucket: 10)
        #expect(p.count == 10)
        for (i, v) in p.enumerated() { #expect(abs(v - Float(i * 10 + 9) / 100) < 1e-6) }
    }

    @Test func negativeSamplesCountByMagnitude() {
        #expect(Waveform.peaks(samples: [-0.8, 0.2, 0.1, -0.3], perBucket: 2) == [0.8, 0.3])
    }

    @Test func silenceIsZero() {
        #expect(Waveform.peaks(samples: [Float](repeating: 0, count: 50), perBucket: 10) == [0, 0, 0, 0, 0])
    }

    @Test func raggedLengthKeepsTheShortLastBucket() {
        let p = Waveform.peaks(samples: [0.1, 0.2, 0.3, 0.4, 0.9], perBucket: 2)
        #expect(p == [0.2, 0.4, 0.9])
    }

    @Test func overdrivenSamplesClampToOne() {
        #expect(Waveform.peaks(samples: [1.7, -2], perBucket: 1) == [1, 1])
    }

    @Test func degenerateInputs() {
        #expect(Waveform.peaks(samples: [], perBucket: 4).isEmpty)
        #expect(Waveform.peaks(samples: [0.5], perBucket: 0).isEmpty)
        #expect(Waveform.peaks(samples: [0.5], perBucket: -3).isEmpty)
    }
}

@Suite struct WaveformLoadTests {
    @Test(arguments: [1, 2])
    func loadsTheFixture(channels: Int) async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try AudioFixtures.tone(in: dir, seconds: 3, channels: channels, amplitude: 0.5)
        let w = try await Waveform.load(url)
        #expect(abs(w.duration - 3) < 0.001)
        #expect(w.peaks.count == 3 * Waveform.rate)
        for v in w.peaks { #expect(abs(v - 0.5) < 0.02) }
    }

    @Test func longFileSpansSeveralChunks() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try AudioFixtures.tone(in: dir, seconds: 9.5, rate: 22050)
        let w = try await Waveform.load(url)
        #expect(w.peaks.count == 475)
    }

    @Test func unreadableFileThrows() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("bad.wav")
        try Data("nope".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await Waveform.load(url) }
    }
}

@Suite struct WaveformColumnTests {
    private let wave = Waveform(duration: 4, peaks: (0..<200).map { Float($0) / 200 })

    @Test func viewportAtTheStart() {
        let c = wave.columns(from: 0, span: 1, count: 5)
        #expect(c.count == 5)
        #expect(abs(c[0] - 9.0 / 200) < 1e-6)   // peaks 0..<10
        #expect(abs(c[4] - 49.0 / 200) < 1e-6)  // peaks 40..<50
    }

    @Test func viewportAtTheEnd() {
        let c = wave.columns(from: 3, span: 1, count: 2)
        #expect(abs(c[0] - 174.0 / 200) < 1e-6)
        #expect(abs(c[1] - 199.0 / 200) < 1e-6)
    }

    @Test func viewportPastTheEndIsPartlyOrFullySilent() {
        let half = wave.columns(from: 3.5, span: 1, count: 2)
        #expect(half[0] > 0)
        #expect(half[1] == 0)
        #expect(wave.columns(from: 10, span: 1, count: 4) == [0, 0, 0, 0])
    }

    @Test func viewportBeforeTheStart() {
        let c = wave.columns(from: -1, span: 2, count: 2)
        #expect(c[0] == 0)
        #expect(c[1] > 0)
    }

    @Test func degenerateRequests() {
        #expect(wave.columns(from: 0, span: 1, count: 0).isEmpty)
        #expect(wave.columns(from: 0, span: 0, count: 3) == [0, 0, 0])
        #expect(Waveform(duration: 0, peaks: []).columns(from: 0, span: 1, count: 2) == [0, 0])
    }

    @Test func narrowSpanStillReadsAPeak() {
        let c = wave.columns(from: 1, span: 0.001, count: 1)
        #expect(c[0] > 0)
    }
}
