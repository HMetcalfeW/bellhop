import AVFoundation
import Foundation
import Testing
@testable import Bellhop

/// Records what the player asks for. Never makes a sound.
final class RecordingOutput: SoundOutput {
    enum Event: Equatable { case play(PlayRequest, TimeInterval), stop }
    var events: [Event] = []
    /// File lengths, by file name; anything else is half a second.
    var durations: [String: TimeInterval] = [:]
    private let prepare: () -> Void

    init(prepare: @escaping () -> Void = {}) {
        self.prepare = prepare
    }

    var plays: [PlayRequest] {
        events.compactMap { if case .play(let r, _) = $0 { r } else { nil } }
    }

    func play(_ r: PlayRequest) -> TimeInterval {
        prepare()
        let length = SoundPlayer.plan(for: r, fileDuration: durations[r.url.lastPathComponent] ?? 0.5)?.length ?? 0
        events.append(.play(r, length))
        return length
    }

    func stop() { events.append(.stop) }
}

final class Clock {
    var t: TimeInterval = 1000
}

@Suite struct SoundGateTests {
    private func admits(_ g: inout SoundGate, bucket: String, moment: SoundMoment, at t: TimeInterval) -> Bool {
        g.suppression(bucket: bucket, moment: moment, at: t) == nil
    }

    private func started(_ g: inout SoundGate, _ m: SoundMoment, bucket: String = "claude", at t: TimeInterval,
                         lasting: TimeInterval = 0.5) {
        #expect(admits(&g, bucket: bucket, moment: m, at: t))
        g.started(bucket: bucket, moment: m, at: t, lasting: lasting)
    }

    @Test func cooldownBoundary() {
        var g = SoundGate()
        started(&g, .finished, at: 100)
        #expect(!admits(&g, bucket: "claude", moment: .finished, at: 109.9))
        #expect(admits(&g, bucket: "claude", moment: .finished, at: 110.1))
        #expect(admits(&g, bucket: "claude", moment: .finished, at: 110))
    }

    @Test func anotherBucketIsNotBlocked() {
        var g = SoundGate()
        started(&g, .attention, bucket: "claude", at: 100)
        #expect(admits(&g, bucket: "codex", moment: .attention, at: 103))
    }

    @Test func anotherMomentIsNotBlocked() {
        var g = SoundGate()
        started(&g, .finished, at: 100)
        #expect(admits(&g, bucket: "claude", moment: .error, at: 101))
        #expect(admits(&g, bucket: "claude", moment: .attention, at: 101))
    }

    @Test func finishedIsDroppedWhileNeedsYouSoundsAndPlaysOnceItEnded() {
        var g = SoundGate()
        started(&g, .attention, bucket: "codex", at: 100, lasting: 2)
        #expect(!admits(&g, bucket: "claude", moment: .finished, at: 101))
        #expect(!admits(&g, bucket: "claude", moment: .finished, at: 101.9))
        #expect(admits(&g, bucket: "claude", moment: .finished, at: 102.1))
    }

    @Test func needsYouReplacesFinishedAndEqualPriorityReplacesToo() {
        var g = SoundGate()
        started(&g, .finished, at: 100, lasting: 2)
        #expect(admits(&g, bucket: "claude", moment: .attention, at: 100.5))
        g.started(bucket: "claude", moment: .attention, at: 100.5, lasting: 1)
        #expect(admits(&g, bucket: "codex", moment: .attention, at: 101))
        #expect(!admits(&g, bucket: "codex", moment: .error, at: 101))      // error is below needs-you
    }

    @Test func aDropByPriorityDoesNotStampTheCooldown() {
        var g = SoundGate()
        started(&g, .attention, bucket: "codex", at: 100, lasting: 2)
        #expect(!admits(&g, bucket: "claude", moment: .finished, at: 101))   // dropped, not stamped
        #expect(admits(&g, bucket: "claude", moment: .finished, at: 102.5))  // well inside 10 s of the drop
    }

    @Test func interruptedClearsWhatWasSounding() {
        var g = SoundGate()
        started(&g, .attention, at: 100, lasting: 2)
        g.interrupted()
        #expect(admits(&g, bucket: "codex", moment: .finished, at: 101))
    }
}

@Suite struct SoundPlanTests {
    private func req(start: TimeInterval = 0, length: TimeInterval? = nil, fadeIn: TimeInterval = 0,
                     fadeOut: TimeInterval = 0) -> PlayRequest {
        PlayRequest(url: URL(fileURLWithPath: "/x.aiff"), volume: 1, start: start, length: length,
                    fadeIn: fadeIn, fadeOut: fadeOut)
    }

    @Test func aLongFileIsCappedWithTheTailFade() {
        let p = SoundPlayer.plan(for: req(), fileDuration: 13)
        #expect(p == SoundPlayer.Plan(start: 0, length: 3, fadeIn: 0, fadeOut: 0.25))
    }

    @Test func aShortFilePlaysWholeWithNoFade() {
        let p = SoundPlayer.plan(for: req(), fileDuration: 0.8)
        #expect(p == SoundPlayer.Plan(start: 0, length: 0.8, fadeIn: 0, fadeOut: 0))
    }

    @Test func exactlyTheCapIsNotFaded() {
        #expect(SoundPlayer.plan(for: req(), fileDuration: 3)?.fadeOut == 0)
    }

    @Test func startAndLengthAreHonouredAndClampedToTheFile() {
        #expect(SoundPlayer.plan(for: req(start: 4, length: 1.5, fadeIn: 0.08, fadeOut: 0.08), fileDuration: 13)
                == SoundPlayer.Plan(start: 4, length: 1.5, fadeIn: 0.08, fadeOut: 0.08))
        #expect(SoundPlayer.plan(for: req(start: 12, length: 3), fileDuration: 13)?.length == 1)
        #expect(SoundPlayer.plan(for: req(length: 9), fileDuration: 13)?.length == 3)
    }

    @Test func fadesNeverExceedHalfTheLength() {
        let p = SoundPlayer.plan(for: req(length: 0.4, fadeIn: 0.5, fadeOut: 0.5), fileDuration: 5)
        #expect(p?.fadeIn == 0.2)
        #expect(p?.fadeOut == 0.2)
    }

    @Test(arguments: [(13.0, 13.0), (5.0, 20.0), (-1.0, 10.0), (0.0, 0.0)])
    func nothingLeftToPlayIsNil(start: Double, fileDuration: Double) {
        let r = req(start: start)
        if start < 0 {
            #expect(SoundPlayer.plan(for: r, fileDuration: fileDuration)?.start == 0)
        } else {
            #expect(SoundPlayer.plan(for: r, fileDuration: fileDuration)?.length == (fileDuration > start ? min(fileDuration - start, 3) : nil))
        }
    }

    @Test func aRealThirteenSecondFileIsReadAndCapped() throws {
        let url = soundTempDir().appendingPathComponent("long.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let frames = AVAudioFrameCount(13 * 8000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }                                                              // closes (flushes) the file
        let duration = try AVAudioPlayer(contentsOf: url).duration     // opens, never plays
        #expect(abs(duration - 13) < 0.05)
        #expect(SoundPlayer.plan(for: PlayRequest(url: url, volume: 1), fileDuration: duration)?.length == 3)
        #expect(SoundPlayer.prepare(url))
    }

    @Test func prepareRejectsAFileThatIsNotAudio() throws {
        let url = soundTempDir().appendingPathComponent("not-audio.aiff")
        try Data("hello".utf8).write(to: url)
        #expect(!SoundPlayer.prepare(url))
        #expect(!SoundPlayer.prepare(url.deletingLastPathComponent().appendingPathComponent("absent.aiff")))
    }
}

@Suite struct SoundPlayerTests {
    struct Rig {
        let player: SoundPlayer
        let output: RecordingOutput
        let store: SoundSettingsStore
        let clock: Clock
        let dir: URL
    }

    private func rig(tones: [String] = ["Glass", "Tink", "Basso", "Ping", "Pop", "Sosumi", "Submarine", "Bottle", "Funk", "Hero"],
                     legacy: Bool? = nil, preparationTime: TimeInterval = 0) -> Rig {
        let dir = soundToneRoot(tones.map { "\($0).aiff" })
        let lib = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: dir)])
        let store = SoundSettingsStore(file: soundTempDir().appendingPathComponent("sound-settings.json"),
                                       legacySound: { legacy })
        let clock = Clock()
        let output = RecordingOutput { clock.t += preparationTime }
        let player = SoundPlayer(store: store, library: lib, output: output, now: { clock.t })
        return Rig(player: player, output: output, store: store, clock: clock, dir: dir)
    }

    @Test func offPlaysNothing() {
        let r = rig(legacy: false)
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.output.events.isEmpty)
    }

    @Test func aNoneSlotPlaysNothing() {
        let r = rig()
        r.store.update { $0.set(SoundChoice.none, bucket: "claude", moment: .attention) }
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.output.events.isEmpty)
    }

    @Test func aSilentSlotDoesNotStampTheCooldown() {
        let r = rig()
        r.store.update { $0.set(SoundChoice.none, bucket: "claude", moment: .finished) }
        r.player.play(agent: "claude", moment: .finished)
        r.store.update { $0.set(nil, bucket: "claude", moment: .finished) }
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.count == 1)
    }

    @Test func volumeIsMasterTimesGain() {
        let r = rig()
        r.store.update { $0.volume = 0.5 }
        r.player.play(agent: "claude", moment: .finished)
        r.clock.t += 20
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.output.plays.map(\.volume) == [0.3, 0.5])
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Tink.aiff", "Glass.aiff"])
    }

    @Test func defaultsSoundDifferentPerAgent() {
        let r = rig()
        r.player.play(agent: "claude", moment: .attention)
        r.clock.t += 20
        r.player.play(agent: "codex", moment: .attention)
        r.clock.t += 20
        r.player.play(agent: "gemini", moment: .attention)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Glass.aiff", "Ping.aiff", "Submarine.aiff"])
    }

    @Test(arguments: [(SoundMoment.attention, "Submarine"), (.finished, "Bottle"), (.error, "Funk")])
    func anAntigravityEventSoundsAsItDidInTheSharedBucket(moment: SoundMoment, shared: String) {
        let r = rig()
        r.player.play(agent: "agy", moment: moment)
        r.clock.t += 20
        r.player.play(agent: "gemini", moment: moment)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["\(shared).aiff", "\(shared).aiff"])
        #expect(r.output.plays[0].volume == r.output.plays[1].volume)
    }

    @Test(arguments: SoundMoment.allCases)
    func anAntigravityEventFollowsOthersSavedChoiceExactlyAsUnknownAgentsDo(moment: SoundMoment) {
        let r = rig()
        r.store.update { $0.set(.builtin("system/Hero"), bucket: "other", moment: moment) }
        r.player.play(agent: "agy", moment: moment)
        r.clock.t += 20
        r.player.play(agent: "gemini", moment: moment)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Hero.aiff", "Hero.aiff"])
        r.store.update { $0.set(.builtin("system/Glass"), bucket: "agy", moment: moment) }
        r.clock.t += 20
        r.player.play(agent: "agy", moment: moment)
        #expect(r.output.plays.last?.url.lastPathComponent == "Glass.aiff", "its own choice wins")
    }

    @Test func otherAgentsChoiceNeverReachesClaudeOrCodex() {
        let r = rig()
        for moment in SoundMoment.allCases { r.store.update { $0.set(.builtin("system/Hero"), bucket: "other", moment: moment) } }
        r.player.play(agent: "claude", moment: .attention)
        r.clock.t += 20
        r.player.play(agent: "codex", moment: .attention)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Glass.aiff", "Ping.aiff"])
    }

    @Test func antigravityAndUnknownAgentsHaveSeparateCooldowns() {
        let r = rig()
        r.player.play(agent: "agy", moment: .finished)
        r.clock.t += 5
        r.player.play(agent: "gemini", moment: .finished)      // another bucket: heard
        r.player.play(agent: "agy", moment: .finished)         // inside its own 10 s: dropped
        #expect(r.output.plays.count == 2)
    }

    @Test func aThirteenSecondFileSoundsForThreeSecondsWithTheTailFade() throws {
        let r = rig()
        r.output.durations["Glass.aiff"] = 13
        r.player.play(agent: "claude", moment: .attention)
        guard case .play(let req, let lasting) = try #require(r.output.events.last) else { return }
        #expect(lasting == 3)
        #expect(req.length == nil)
        #expect(SoundPlayer.plan(for: req, fileDuration: 13) == SoundPlayer.Plan(start: 0, length: 3, fadeIn: 0, fadeOut: SoundPlayer.tailFade))
    }

    @Test func cooldownIsPerBucketAndMoment() {
        let r = rig()
        r.player.play(agent: "claude", moment: .finished)
        r.clock.t += 5
        r.player.play(agent: "claude", moment: .finished)      // inside 10 s: dropped
        r.player.play(agent: "codex", moment: .finished)       // another bucket: heard
        r.player.play(agent: "claude", moment: .error)         // another moment: heard
        #expect(r.output.plays.count == 3)
        r.clock.t += 10
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.count == 4)
    }

    @Test func fiveSessionsFinishingTogetherChimeOnce() {
        let r = rig()
        for _ in 0..<5 { r.player.play(agent: "claude", moment: .finished) }
        #expect(r.output.plays.count == 1)
    }

    @Test func cooldownStartsAfterSlowPreparation() throws {
        let r = rig(preparationTime: 11)
        r.player.play(agent: "claude", moment: .finished)

        r.player.play(agent: "claude", moment: .finished)
        try #require(r.output.plays.count == 1)
        #expect(r.store.lastSilentSound?.reason == .cooldown)

        r.clock.t += 9.75
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.count == 1)

        r.clock.t += 0.25
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.count == 2)
    }

    @Test func finishedDoesNotCutOffNeedsYouButNeedsYouReplacesFinished() {
        let r = rig()
        r.output.durations["Ping.aiff"] = 2
        r.player.play(agent: "codex", moment: .attention)
        r.clock.t += 1
        r.player.play(agent: "claude", moment: .finished)       // needs-you still sounding: dropped
        #expect(r.output.plays.count == 1)

        r.clock.t += 20
        r.player.play(agent: "claude", moment: .finished)
        r.clock.t += 0.1
        r.player.play(agent: "claude", moment: .attention)      // replaces
        #expect(r.output.plays.map { $0.url.lastPathComponent }.suffix(2) == ["Tink.aiff", "Glass.aiff"])
        if case .stop = r.output.events[r.output.events.count - 2] {} else { Issue.record("expected a stop before the replacing play") }
    }

    @Test func finishedWaitsForNeedsYouToEndAfterSlowPreparation() throws {
        let r = rig(preparationTime: 1)
        r.player.play(agent: "codex", moment: .attention)
        let sounding = r.output.events

        r.player.play(agent: "claude", moment: .finished)
        try #require(r.output.events == sounding)
        #expect(r.store.lastSilentSound?.reason == .higherPriority)

        r.clock.t += 0.25
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.events == sounding)

        r.clock.t += 0.25
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Ping.aiff", "Tink.aiff"])
    }

    @Test func aPreviewIgnoresEnabledAndTheGate() {
        let r = rig(legacy: false)
        r.player.preview(.builtin("system/Hero"), as: .finished)
        r.player.preview(.builtin("system/Hero"), as: .finished)
        #expect(r.output.plays.count == 2)
        #expect(r.output.plays.allSatisfy { $0.volume == Float(0.35) * 0.6 && $0.url.lastPathComponent == "Hero.aiff" })
    }

    @Test func aPreviewDoesNotStampTheRealCooldown() {
        let r = rig()
        r.player.preview(.builtin("system/Hero"), as: .attention)
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.output.plays.map { $0.url.lastPathComponent } == ["Hero.aiff", "Glass.aiff"])
    }

    @Test func previewOfNoneOrAMissingToneStopsInsteadOfPlaying() {
        let r = rig()
        r.player.preview(.builtin("system/Hero"), as: .attention)
        r.player.preview(SoundChoice.none, as: .attention)
        r.player.preview(.builtin("system/Nope"), as: .attention)
        r.player.preview(.clip("absent"), as: .attention)
        #expect(r.output.plays.count == 1)
    }

    @Test func aRealMomentStopsAPreview() {
        let r = rig()
        r.player.preview(.builtin("system/Hero"), as: .attention)
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.events.count == 4)
        #expect(r.output.events[2] == .stop)
        if case .play(let req, _) = r.output.events[3] { #expect(req.url.lastPathComponent == "Tink.aiff") } else { Issue.record("no play") }
    }

    @Test func stopPreviewStopsOnlyWhileAPreviewSounds() {
        let r = rig()
        r.player.stopPreview()
        #expect(r.output.events.isEmpty)
        r.player.preview(.builtin("system/Hero"), as: .attention)
        r.player.stopPreview()
        #expect(r.output.events.last == .stop)

        r.player.play(agent: "claude", moment: .attention)       // a real moment is not a preview
        let count = r.output.events.count
        r.player.stopPreview()
        #expect(r.output.events.count == count)
    }

    @Test func aClipPreviewCarriesItsWindowAndFades() {
        let r = rig(legacy: false)
        let url = r.dir.appendingPathComponent("song.m4a")
        r.player.preview(file: url, start: 42, length: 1.8, fade: 0.08, as: .attention)
        #expect(r.output.plays == [PlayRequest(url: url, volume: 0.35, start: 42, length: 1.8, fadeIn: 0.08, fadeOut: 0.08)])
    }

    @Test func aSpecPreviewForwardsStartLengthAndFadeAsClamped() {
        let r = rig()
        let url = r.dir.appendingPathComponent("song.m4a")
        let spec = ClipSpec(start: 9.5, length: 5, fade: 0.9).clamped(to: 10)   // -> 7.0, 3.0, 0.5
        r.player.preview(file: url, spec: spec, as: .finished)
        #expect(r.output.plays == [PlayRequest(url: url, volume: Float(0.35) * 0.6, start: 7, length: 3,
                                               fadeIn: 0.5, fadeOut: 0.5)])
        let tiny = ClipSpec(start: 0, length: 0.1, fade: 0).clamped(to: 10)      // below the minimum
        r.player.preview(file: url, spec: tiny, as: .attention)
        #expect(r.output.plays.last?.length == ClipSpec.minLength)
        #expect(r.output.plays.last?.fadeIn == 0)
    }

    @Test func aPreviewCutsOffTheSoundingMomentSoALaterFinishedIsNotBlocked() {
        let r = rig()
        r.output.durations["Glass.aiff"] = 2
        r.player.play(agent: "claude", moment: .attention)
        r.player.preview(.builtin("system/Hero"), as: .attention)
        r.clock.t += 0.5
        r.player.play(agent: "codex", moment: .finished)
        #expect(r.output.plays.count == 3)
    }

    @Test func aFailedPlayDoesNotStampTheCooldown() {
        let r = rig(preparationTime: 1)
        r.output.durations["Tink.aiff"] = 0                     // the output reports nothing started
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.store.lastSilentSound?.reason == .playbackFailed)
        r.output.durations["Tink.aiff"] = 1
        r.player.play(agent: "claude", moment: .finished)
        #expect(r.output.plays.count == 2)
        #expect(r.output.plays.last.map { SoundPlayer.plan(for: $0, fileDuration: 1)?.length } == 1)
    }

    @Test func aFailedReplacementClearsSoundingPriorityAndKeepsTheOriginalCooldown() throws {
        let r = rig()
        r.output.durations["Ping.aiff"] = 2
        r.player.play(agent: "codex", moment: .attention)

        r.output.durations["Glass.aiff"] = 0
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.store.lastSilentSound?.reason == .playbackFailed)

        r.player.play(agent: "claude", moment: .finished)
        try #require(r.output.plays.map { $0.url.lastPathComponent } == ["Ping.aiff", "Glass.aiff", "Tink.aiff"])

        r.player.play(agent: "codex", moment: .attention)
        #expect(r.output.plays.count == 3)
        #expect(r.store.lastSilentSound?.reason == .cooldown)

        r.output.durations["Glass.aiff"] = 0.5
        r.player.play(agent: "claude", moment: .attention)
        #expect(r.output.plays.count == 4)
        #expect(r.store.lastSilentSound == nil)
    }

    @Test func warmUpNeverPlays() {
        let r = rig()
        r.player.warmUp()
        SoundPlayer(store: r.store, library: SoundLibrary(roots: []), output: r.output).warmUp()
        #expect(r.output.events.isEmpty)
    }
}
