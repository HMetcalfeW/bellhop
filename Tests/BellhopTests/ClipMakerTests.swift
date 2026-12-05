import AVFoundation
import Foundation
import Testing
@testable import Bellhop

@Suite struct ClipSpecTests {
    @Test(arguments: [
        // (spec, source duration, expected)
        (ClipSpec(start: 1, length: 0.1, fade: 0.05), 10.0, ClipSpec(start: 1, length: 0.3, fade: 0.05)),
        (ClipSpec(start: 1, length: 9, fade: 0.05), 10.0, ClipSpec(start: 1, length: 3, fade: 0.05)),
        (ClipSpec(start: 0, length: 3, fade: 0.05), 2.0, ClipSpec(start: 0, length: 2, fade: 0.05)),
        (ClipSpec(start: 9, length: 2, fade: 0.05), 10.0, ClipSpec(start: 8, length: 2, fade: 0.05)),
        (ClipSpec(start: -4, length: 2, fade: 0.05), 10.0, ClipSpec(start: 0, length: 2, fade: 0.05)),
        (ClipSpec(start: 0, length: 0.4, fade: 0.5), 10.0, ClipSpec(start: 0, length: 0.4, fade: 0.2)),
        (ClipSpec(start: 0, length: 3, fade: 2), 10.0, ClipSpec(start: 0, length: 3, fade: 0.5)),
        (ClipSpec(start: 0, length: 1, fade: -1), 10.0, ClipSpec(start: 0, length: 1, fade: 0)),
        (ClipSpec(start: 0.1, length: 1.5, fade: 0.08), 0.2, ClipSpec(start: 0, length: 0.2, fade: 0.08)),
    ])
    func clamping(spec: ClipSpec, duration: Double, expected: ClipSpec) {
        let got = spec.clamped(to: duration)
        #expect(abs(got.start - expected.start) < 1e-9)
        #expect(abs(got.length - expected.length) < 1e-9)
        #expect(abs(got.fade - expected.fade) < 1e-9)
    }

    @Test func clampedIsIdempotent() {
        let once = ClipSpec(start: 50, length: 99, fade: 9).clamped(to: 12)
        #expect(once.clamped(to: 12) == once)
    }

    @Test func defaultsAreInRange() {
        let s = ClipSpec(start: 0, length: ClipSpec.defaultLength, fade: ClipSpec.defaultFade)
        #expect(s.clamped(to: 30) == s)
    }

    @Test func envelope() {
        let s = ClipSpec(start: 0, length: 1, fade: 0.2)
        #expect(s.gain(at: 0) == 0)
        #expect(s.gain(at: 1) == 0)
        #expect(abs(s.gain(at: 0.1) - 0.5) < 1e-6)
        #expect(abs(s.gain(at: 0.9) - 0.5) < 1e-6)
        #expect(s.gain(at: 0.5) == 1)
        #expect(s.gain(at: 0.2) == 1)
    }

    @Test func envelopeOutsideTheClipIsSilent() {
        let s = ClipSpec(start: 0, length: 1, fade: 0.2)
        #expect(s.gain(at: -0.5) == 0)
        #expect(s.gain(at: 1.5) == 0)
    }

    @Test func zeroFadeIsFlat() {
        let s = ClipSpec(start: 0, length: 1, fade: 0)
        for t in [0, 0.001, 0.5, 0.999, 1] { #expect(s.gain(at: t) == 1) }
    }
}

@Suite struct ClassifyTests {
    @Test func readableAudioPasses() {
        #expect(ClipMaker.classify(readable: true, protected: false, audioTracks: 1, duration: 5) == nil)
        #expect(ClipMaker.classify(readable: true, protected: false, audioTracks: 2, duration: 0.3) == nil)
    }

    @Test func everyCombination() {
        for readable in [true, false] {
            for protected in [true, false] {
                for tracks in [0, 1] {
                    for duration in [0.1, 0.3, 5.0] {
                        let got = ClipMaker.classify(readable: readable, protected: protected,
                                                     audioTracks: tracks, duration: duration)
                        let expected: ClipError? =
                            protected ? .protected : !readable ? .unreadable : tracks == 0 ? .noAudio
                            : duration < 0.3 ? .tooShort : nil
                        #expect(got == expected)
                    }
                }
            }
        }
    }

    @Test func unusableDurationIsTooShort() {
        #expect(ClipMaker.classify(readable: true, protected: false, audioTracks: 1,
                                   duration: .nan) == .tooShort)
    }

    @Test func everyErrorHasAMessage() {
        let all: [ClipError] = [.protected, .unreadable, .noAudio, .tooShort, .writeFailed]
        #expect(Set(all.map(\.message)).count == all.count)
        #expect(ClipError.protected.message.contains("DRM-protected"))
        #expect(ClipError.unreadable.message == "Bellhop can't read this file as audio.")
        #expect(ClipError.noAudio.message == "This file has no audio track.")
        #expect(ClipError.tooShort.message == "This file is shorter than 0.3 s.")
    }
}

@Suite struct InspectTests {
    @Test func acceptsATone() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try AudioFixtures.tone(in: dir, seconds: 2)
        guard case .success(let d) = await ClipMaker.inspect(url) else {
            Issue.record("expected success")
            return
        }
        #expect(abs(d - 2) < 0.01)
    }

    @Test func textFileNamedM4a() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("song.m4a")
        try Data("this is not audio, just words".utf8).write(to: url)
        #expect(await ClipMaker.inspect(url) == .failure(.unreadable))
    }

    @Test func emptyFile() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("empty.m4a")
        try Data().write(to: url)
        #expect(await ClipMaker.inspect(url) == .failure(.unreadable))
    }

    @Test func missingFile() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await ClipMaker.inspect(dir.appendingPathComponent("nope.mp3")) == .failure(.unreadable))
    }

    @Test func tooShortTone() async throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try AudioFixtures.tone(in: dir, seconds: 0.1)
        #expect(await ClipMaker.inspect(url) == .failure(.tooShort))
    }
}

@Suite struct ExportTests {
    private func spec(_ start: Double, _ length: Double, _ fade: Double) -> ClipSpec {
        ClipSpec(start: start, length: length, fade: fade)
    }

    @Test(arguments: [1, 2])
    func exportsAFadedClip(channels: Int) throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 5, channels: channels)
        let dest = dir.appendingPathComponent("clip.m4a")
        let got = try ClipMaker.export(source: src, spec: spec(0.5, 1.5, 0.1), to: dest)

        let info = try AudioFixtures.duration(of: dest)
        #expect(abs(got - 1.5) < 0.01)
        #expect(abs(info.seconds - 1.5) < 0.01)
        #expect(info.channels == channels)
        try expectEnvelope(dest, length: 1.5, source: src)
        let player = try AVAudioPlayer(contentsOf: dest)
        #expect(abs(player.duration - 1.5) < 0.05)
    }

    @Test func windowThatStartsLate() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 5)
        let dest = dir.appendingPathComponent("late.m4a")
        let got = try ClipMaker.export(source: src, spec: spec(1.0, 1.0, 0.2), to: dest)
        #expect(abs(got - 1.0) < 0.01)
        try expectEnvelope(dest, length: 1.0, source: src)
    }

    @Test func moreThanTwoChannelsKeepsTwo() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 2, channels: 4)
        let dest = dir.appendingPathComponent("four.m4a")
        _ = try ClipMaker.export(source: src, spec: spec(0, 1, 0.1), to: dest)
        #expect(try AudioFixtures.duration(of: dest).channels == 2)
    }

    @Test func outOfRangeSpecIsClamped() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 2)
        let dest = dir.appendingPathComponent("c.m4a")
        let got = try ClipMaker.export(source: src, spec: spec(1.5, 3, 0.1), to: dest)
        #expect(abs(got - 2) < 0.01)
    }

    @Test func replacesAnExistingFile() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 5)
        let dest = dir.appendingPathComponent("clip.m4a")
        _ = try ClipMaker.export(source: src, spec: spec(0, 2, 0.1), to: dest)
        _ = try ClipMaker.export(source: src, spec: spec(0, 1, 0.1), to: dest)
        #expect(abs(try AudioFixtures.duration(of: dest).seconds - 1) < 0.01)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == ["clip.m4a", "tone.wav"])
    }

    @Test func unwritableDirectoryLeavesNothing() throws {
        let dir = try AudioFixtures.directory()
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let src = try AudioFixtures.tone(in: dir, seconds: 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        let dest = locked.appendingPathComponent("clip.m4a")
        #expect(throws: ClipError.writeFailed) {
            try ClipMaker.export(source: src, spec: spec(0, 1, 0.1), to: dest)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: locked.path).isEmpty)
    }

    @Test func missingDirectoryIsWriteFailed() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try AudioFixtures.tone(in: dir, seconds: 2)
        let dest = dir.appendingPathComponent("gone/clip.m4a")
        #expect(throws: ClipError.writeFailed) {
            try ClipMaker.export(source: src, spec: spec(0, 1, 0.1), to: dest)
        }
    }

    @Test func unreadableSource() throws {
        let dir = try AudioFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("bad.m4a")
        try Data("nope".utf8).write(to: bad)
        let dest = dir.appendingPathComponent("clip.m4a")
        #expect(throws: ClipError.unreadable) {
            try ClipMaker.export(source: bad, spec: spec(0, 1, 0.1), to: dest)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    /// Edges under 0.15 of the middle, the middle within 5 % of the source's level.
    private func expectEnvelope(_ clip: URL, length: Double, source: URL) throws {
        let middle = try AudioFixtures.rms(of: clip, from: length / 2 - 0.1, span: 0.2)
        let head = try AudioFixtures.rms(of: clip, from: 0, span: 0.02)
        let tail = try AudioFixtures.rms(of: clip, from: length - 0.02, span: 0.02)
        let reference = try AudioFixtures.rms(of: source, from: 1, span: 0.2)
        #expect(head < 0.15 * middle)
        #expect(tail < 0.15 * middle)
        #expect(abs(middle - reference) / reference < 0.05)
    }
}
