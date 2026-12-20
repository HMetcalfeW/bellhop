import Foundation
import Testing
@testable import Bellhop

@Suite struct SoundCheckTests {
    private struct Rig {
        let store: SoundSettingsStore
        let library: SoundLibrary
        let output = RecordingOutput()
        let clock: Clock
        let player: SoundPlayer

        init(tones: [String] = ["Pop.aiff", "Ping.aiff"]) {
            let dir = soundTempDir("sound-check")
            let store = SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil })
            self.store = store
            let clock = Clock()
            self.clock = clock
            library = SoundLibrary(roots: [ToneRoot(key: "system", title: "Classic", url: soundToneRoot(tones))])
            player = SoundPlayer(store: store, library: library, output: output, now: { clock.t })
        }
    }

    private let slot = SoundSlot(bucket: "codex", moment: .finished)

    @Test(arguments: [0.0, 0.35])
    func anExplicitCheckAndNotificationRequestTheSameEffectiveLevel(volume: Double) throws {
        let rig = Rig()
        rig.store.update { $0.volume = volume }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        let lastSilent = rig.player.lastSilentSound
        let check = try #require(rig.player.checkSound(slot))
        let level = Float(volume) * 0.6
        #expect(rig.output.plays.map(\.volume) == [level, level])
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Pop.aiff", "Pop.aiff"])
        #expect(check.volume == level)
        #expect(check.outcome == (volume == 0 ? .silent(.zeroVolume) : .submitted(usingFallback: false)))
        #expect(lastSilent == (volume == 0 ? SilentSound(moment: .finished, reason: .zeroVolume) : nil))
        #expect(rig.player.lastSilentSound == lastSilent)
    }

    @Test func theMasterSwitchBlocksNotificationButPermitsAnExplicitCheck() throws {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.isEmpty)
        #expect(rig.player.lastSilentSound == SilentSound(moment: .finished, reason: .disabled))
        let check = try #require(rig.player.checkSound(slot))
        #expect(check.outcome == .submitted(usingFallback: false))
        #expect(check.message(for: .finished) == "Finished check · 21% · Sent to audio output")
        #expect(rig.player.lastSilentSound?.reason == .disabled)
        #expect(!rig.store.settings.enabled)
    }

    @Test func noAssignmentAndMissingMediaAreDistinct() throws {
        let rig = Rig(tones: [])
        rig.store.update { $0.set(SoundChoice.none, bucket: slot.bucket, moment: slot.moment) }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.player.lastSilentSound?.reason == .noAssignment)
        #expect(rig.player.checkSound(slot)?.outcome == .silent(.noAssignment))

        let clip = ClipMeta(id: "gone", name: "Private clip title", file: "gone.m4a", duration: 1,
                            created: Date(), origin: ClipOrigin(kind: .file))
        rig.store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: slot.bucket, moment: slot.moment)
        }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.isEmpty)
        #expect(rig.player.lastSilentSound?.message == "Last silent alert · Finished · Sound file unavailable")
        let check = try #require(rig.player.checkSound(slot))
        #expect(check.outcome == .silent(.missingMedia))
        #expect(check.message(for: .finished) == "Finished check · 21% · Sound file unavailable")
    }

    @Test func missingMediaChecksTheSameFallbackAsTheNotification() {
        let rig = Rig(tones: ["Ping.aiff"])
        rig.store.update { $0.set(.clip("gone"), bucket: slot.bucket, moment: slot.moment) }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.player.lastSilentSound == nil)
        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: true))
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Ping.aiff", "Ping.aiff"])
        #expect(rig.store.settings.choice(bucket: slot.bucket, moment: slot.moment) == .clip("gone"))
    }

    @Test func theGateReportsCooldownAndPriorityAndACheckDoesNotStampIt() {
        let rig = Rig()
        rig.player.play(agent: slot.bucket, moment: .attention)
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.player.lastSilentSound?.reason == .higherPriority)
        #expect(rig.output.plays.count == 1)

        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: false))
        #expect(rig.player.lastSilentSound?.reason == .higherPriority)
        rig.player.play(agent: slot.bucket, moment: .finished)
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.player.lastSilentSound?.reason == .cooldown)
        #expect(rig.output.plays.count == 3)

        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: false))
        #expect(rig.player.lastSilentSound?.reason == .cooldown)
        rig.clock.t += slot.moment.cooldown
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.output.plays.count == 5)
    }

    @Test(arguments: [0.0, 0.35])
    func aFailedHandoffIsReportedAndDoesNotBlockAnImmediateRetry(volume: Double) {
        let rig = Rig()
        rig.store.update { $0.volume = volume }
        rig.output.durations = ["Pop.aiff": 0]
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.player.lastSilentSound?.reason == .playbackFailed)
        #expect(rig.player.checkSound(slot)?.outcome == .silent(.playbackFailed))
        #expect(rig.output.plays.map(\.volume) == [Float(volume) * 0.6, Float(volume) * 0.6])
        rig.output.durations = [:]
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.last == rig.output.plays.last.map { .play($0, 0.5) })
    }

    @Test func aReportDropsAgentIdentityAndKeepsOnlyTheLatestSilentAlert() {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        rig.player.play(agent: "private agent name", moment: .attention)
        #expect(rig.player.lastSilentSound?.message == "Last silent alert · Needs you · Play sounds is off")
        rig.player.play(agent: "another private name", moment: .error)
        #expect(rig.player.lastSilentSound == SilentSound(moment: .error, reason: .disabled))
        #expect(rig.player.lastSilentSound?.message == "Last silent alert · Error · Play sounds is off")
    }
}
