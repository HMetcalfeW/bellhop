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

        func openSounds() -> SettingsModel {
            let model = SettingsModel(store: store, tones: library, player: player,
                                      search: MusicPreviewSearch(fetch: { _ in throw PreviewError.offline }), libraries: [],
                                      appearance: IslandAppearance(.classic), effect: { _ in })
            model.perform(.open)
            model.perform(.openPage(.sounds))
            return model
        }
    }

    private let slot = SoundSlot(bucket: "codex", moment: .finished)

    @Test(arguments: [0.0, 0.35])
    func anExplicitCheckAndNotificationRequestTheSameEffectiveLevel(volume: Double) throws {
        let rig = Rig()
        rig.store.update { $0.volume = volume }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        let lastSilent = rig.store.lastSilentSound
        let check = try #require(rig.player.checkSound(slot))
        let level = Float(volume) * 0.6
        #expect(rig.output.plays.map(\.volume) == [level, level])
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Pop.aiff", "Pop.aiff"])
        #expect(check.volume == level)
        #expect(check.outcome == (volume == 0 ? .silent(.zeroVolume) : .submitted(usingFallback: false)))
        #expect(lastSilent == (volume == 0 ? SilentSound(moment: .finished, reason: .zeroVolume) : nil))
        #expect(rig.store.lastSilentSound == lastSilent)
    }

    @Test func theMasterSwitchBlocksNotificationButPermitsAnExplicitCheck() throws {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.isEmpty)
        #expect(rig.store.lastSilentSound == SilentSound(moment: .finished, reason: .disabled))
        let check = try #require(rig.player.checkSound(slot))
        #expect(check.outcome == .submitted(usingFallback: false))
        #expect(check.message(for: .finished) == "Finished check · Effective volume 21% · Sent to audio output")
        #expect(rig.store.lastSilentSound?.reason == .disabled)
        #expect(!rig.store.settings.enabled)
    }

    @Test func noAssignmentAndMissingMediaAreDistinct() throws {
        let rig = Rig(tones: [])
        rig.store.update { $0.set(SoundChoice.none, bucket: slot.bucket, moment: slot.moment) }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.store.lastSilentSound?.reason == .noAssignment)
        #expect(rig.player.checkSound(slot)?.outcome == .silent(.noAssignment))

        let clip = ClipMeta(id: "gone", name: "Private clip title", file: "gone.m4a", duration: 1,
                            created: Date(), origin: ClipOrigin(kind: .file))
        rig.store.update {
            $0.clips = [clip]
            $0.set(.clip(clip.id), bucket: slot.bucket, moment: slot.moment)
        }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.isEmpty)
        #expect(rig.store.lastSilentSound?.message == "Last silent alert · Finished · Sound file unavailable")
        let check = try #require(rig.player.checkSound(slot))
        #expect(check.outcome == .silent(.missingMedia))
        #expect(check.message(for: .finished) == "Finished check · Effective volume 21% · Sound file unavailable")
    }

    @Test func missingMediaChecksTheSameFallbackAsTheNotification() {
        let rig = Rig(tones: ["Ping.aiff"])
        rig.store.update { $0.set(.clip("gone"), bucket: slot.bucket, moment: slot.moment) }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.store.lastSilentSound == nil)
        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: true))
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Ping.aiff", "Ping.aiff"])
        #expect(rig.store.settings.choice(bucket: slot.bucket, moment: slot.moment) == .clip("gone"))
    }

    @Test func theGateReportsCooldownAndPriorityAndACheckDoesNotStampIt() {
        let rig = Rig()
        rig.player.play(agent: slot.bucket, moment: .attention)
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.store.lastSilentSound?.reason == .higherPriority)
        #expect(rig.output.plays.count == 1)

        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: false))
        #expect(rig.store.lastSilentSound?.reason == .higherPriority)
        rig.player.play(agent: slot.bucket, moment: .finished)
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.store.lastSilentSound?.reason == .cooldown)
        #expect(rig.output.plays.count == 3)

        #expect(rig.player.checkSound(slot)?.outcome == .submitted(usingFallback: false))
        #expect(rig.store.lastSilentSound?.reason == .cooldown)
        rig.clock.t += slot.moment.cooldown
        rig.player.play(agent: slot.bucket, moment: .finished)
        #expect(rig.output.plays.count == 5)
        #expect(rig.store.lastSilentSound == nil)
    }

    @Test(arguments: [0.0, 0.35])
    func aFailedHandoffIsReportedAndDoesNotBlockAnImmediateRetry(volume: Double) {
        let rig = Rig()
        rig.store.update { $0.volume = volume }
        rig.output.durations = ["Pop.aiff": 0]
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.store.lastSilentSound?.reason == .playbackFailed)
        #expect(rig.player.checkSound(slot)?.outcome == .silent(.playbackFailed))
        #expect(rig.output.plays.map(\.volume) == [Float(volume) * 0.6, Float(volume) * 0.6])
        rig.output.durations = [:]
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.events.last == rig.output.plays.last.map { .play($0, 0.5) })
        #expect(rig.store.lastSilentSound?.reason == (volume == 0 ? .zeroVolume : nil))
    }

    @Test func aReportDropsAgentIdentityAndKeepsOnlyTheLatestSilentAlert() {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        rig.player.play(agent: "private agent name", moment: .attention)
        #expect(rig.store.lastSilentSound?.message == "Last silent alert · Needs you · Play sounds is off")
        rig.player.play(agent: "another private name", moment: .error)
        #expect(rig.store.lastSilentSound == SilentSound(moment: .error, reason: .disabled))
        #expect(rig.store.lastSilentSound?.message == "Last silent alert · Error · Play sounds is off")
    }

    @Test func theSoundsPageChecksItsSelectedAlertAndClearsFeedbackWhenEnabled() {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        let model = rig.openSounds()
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        let lastAlert = "Last silent alert · Finished · Play sounds is off"
        #expect(model.status.text == lastAlert)

        model.perform(.playSlot(slot))
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Pop.aiff"])
        #expect(rig.output.plays.map(\.volume) == [Float(0.35) * 0.6])
        #expect(model.status == SettingsStatus(text: "\(lastAlert)\nFinished check · Effective volume 21% · Sent to audio output",
                                               isError: false))

        model.perform(.toggleEnabled)
        #expect(rig.store.settings.enabled)
        #expect(rig.store.lastSilentSound == nil)
        #expect(model.status.text.isEmpty)
        #expect(rig.output.plays.count == 1)
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.plays.count == 2)
        #expect(model.status.text.isEmpty)
    }

    @Test func raisingVolumeClearsTheZeroVolumeReportOnRelease() {
        let rig = Rig()
        rig.store.update { $0.volume = 0 }
        let model = rig.openSounds()
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        model.perform(.playSlot(slot))
        let status = model.status
        let lastAlert = "Last silent alert · Finished · Volume is 0%"
        #expect(status.text == "\(lastAlert)\nFinished check · Effective volume 0% · Silent at this level")

        model.dragVolume(.began, 0.15)
        model.dragVolume(.changed, 0.35)
        #expect(model.status == status)
        #expect(rig.store.settings.volume == 0)
        model.dragVolume(.ended, 0.35)
        #expect(rig.store.settings.volume == 0.35)
        #expect(rig.store.lastSilentSound == nil)
        #expect(model.status.text.isEmpty)

        rig.clock.t += slot.moment.cooldown
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.plays.last?.volume == Float(0.35) * 0.6)
        #expect(model.status.text.isEmpty)
    }

    @Test func changingTheMasterSwitchOutsideTheSoundsPageDiscardsTheOldReason() {
        let rig = Rig()
        rig.store.update { $0.enabled = false }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.store.lastSilentSound?.reason == .disabled)

        rig.store.update { $0.enabled = false }
        #expect(rig.store.lastSilentSound?.reason == .disabled)
        rig.store.update { $0.enabled = true }
        #expect(rig.store.lastSilentSound == nil)
        #expect(rig.openSounds().status.text.isEmpty)
        #expect(rig.output.events.isEmpty)
    }

    @Test func thePickerHidesTheAlertReportAndKeepsItsOrdinaryPreview() {
        let rig = Rig()
        let model = rig.openSounds()
        rig.store.update { $0.set(SoundChoice.none, bucket: slot.bucket, moment: slot.moment) }
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.store.lastSilentSound?.reason == .noAssignment)
        #expect(!model.status.text.isEmpty)

        model.perform(.editSlot(slot))
        #expect(model.route == .picker(slot))
        #expect(model.status.text.isEmpty)
        let choice = SoundChoice.builtin("system/Pop")
        model.perform(.previewPicker(.choice(choice)))
        #expect(rig.output.plays.map(\.url.lastPathComponent) == ["Pop.aiff"])
        #expect(model.status.text.isEmpty)
        #expect(rig.store.lastSilentSound?.reason == .noAssignment)

        model.perform(.choose(choice))
        model.perform(.back)
        #expect(rig.store.lastSilentSound == nil)
        #expect(model.status.text.isEmpty)
    }

    @Test(arguments: [true, false])
    func theSoundsPageShowsAnErrorForUnavailableOrUnplayableMedia(fileExists: Bool) {
        let rig = Rig(tones: fileExists ? ["Pop.aiff"] : [])
        rig.output.durations = ["Pop.aiff": 0]
        let model = rig.openSounds()
        model.perform(.playSlot(slot))
        let reason = fileExists ? "Audio playback couldn’t start" : "Sound file unavailable"
        #expect(model.status == SettingsStatus(text: "Finished check · Effective volume 21% · \(reason)", isError: true))
        #expect(rig.store.lastSilentSound == nil)
    }

    @Test(arguments: [true, false])
    func appearanceChangesPreservePlaybackAndTheExistingReport(suppressed: Bool) {
        let rig = Rig()
        let model = rig.openSounds()
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        if suppressed { rig.player.play(agent: slot.bucket, moment: slot.moment) }
        let before = rig.output.events
        let reason = rig.store.lastSilentSound?.reason
        #expect(reason == (suppressed ? .cooldown : nil))

        model.perform(.back)
        model.perform(.openPage(.appearance))
        model.perform(.appearance(.palette(.ember)))
        model.dragAppearanceLight(.began, 0)
        model.dragAppearanceLight(.ended, 0)
        #expect(model.appearance.preferences.palette == .ember)
        #expect(rig.output.events == before)
        #expect(rig.store.lastSilentSound?.reason == reason)

        rig.clock.t += slot.moment.cooldown
        rig.player.play(agent: slot.bucket, moment: slot.moment)
        #expect(rig.output.plays.map(\.volume) == [Float(0.35) * 0.6, Float(0.35) * 0.6])
        #expect(rig.store.lastSilentSound == nil)
    }
}
