import AVFoundation
import Foundation

// MARK: - Output seam

struct PlayRequest: Equatable {
    var url: URL
    var volume: Float
    var start: TimeInterval = 0
    var length: TimeInterval?           // nil: the rest of the file, up to the cap
    var fadeIn: TimeInterval = 0
    var fadeOut: TimeInterval = 0
}

/// Plays one sound at a time. A new `play` replaces whatever is sounding.
protocol SoundOutput: AnyObject {
    /// Starts the request and returns the seconds it will sound; 0 when nothing started.
    func play(_ r: PlayRequest) -> TimeInterval
    func stop()
}

// MARK: - Rate limiting

/// Decides whether a moment may sound. Pure: time is passed in.
struct SoundGate {
    private var stamps: [String: TimeInterval] = [:]
    private var sounding: (priority: Int, until: TimeInterval)?

    /// In order: the same bucket and moment sounded less than the cooldown ago, drop; a
    /// higher-priority moment is still sounding, drop without stamping; otherwise admit.
    /// The caller plays, then calls `started`.
    func suppression(bucket: String, moment: SoundMoment, at t: TimeInterval) -> SoundSilenceReason? {
        if let last = stamps[Self.key(bucket, moment)], t - last < moment.cooldown { return .cooldown }
        if let sounding, sounding.until > t, sounding.priority > moment.priority { return .higherPriority }
        return nil
    }

    /// Stamps the cooldown and records what is now sounding.
    mutating func started(bucket: String, moment: SoundMoment, at t: TimeInterval,
                          lasting: TimeInterval) {
        stamps[Self.key(bucket, moment)] = t
        sounding = (moment.priority, t + lasting)
    }

    /// Clears the sounding moment when the output stops, keeping its cooldown.
    mutating func interrupted() { sounding = nil }

    private static func key(_ bucket: String, _ moment: SoundMoment) -> String {
        "\(bucket)/\(moment.rawValue)"
    }
}

// MARK: - Player

final class SoundPlayer {
    /// Anything longer plays its first three seconds and fades out. Ringtones run to a minute.
    static let maxDuration: TimeInterval = 3.0
    static let tailFade: TimeInterval = 0.25

    /// What actually sounds for a request once the file's length is known.
    struct Plan: Equatable {
        var start: TimeInterval
        var length: TimeInterval
        var fadeIn: TimeInterval
        var fadeOut: TimeInterval
    }

    private let store: SoundSettingsStore
    private let library: SoundLibrary
    private let output: SoundOutput
    private let now: () -> TimeInterval
    private var gate = SoundGate()
    private var previewUntil: TimeInterval = 0

    init(store: SoundSettingsStore, library: SoundLibrary, output: SoundOutput = AVSoundOutput(),
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.store = store
        self.library = library
        self.output = output
        self.now = now
    }

    /// A real moment: honours the master switch, the slot's choice and the gate.
    func play(agent: String, moment: SoundMoment) {
        let settings = store.settings
        guard settings.enabled else { return rememberSilence(moment, because: .disabled) }
        let bucket = SoundAgent.bucket(agent)
        guard settings.choice(bucket: bucket, moment: moment) != .none else {
            return rememberSilence(moment, because: .noAssignment)
        }
        guard let url = resolve(bucket: bucket, moment: moment) else {
            return rememberSilence(moment, because: .missingMedia)
        }
        if let reason = gate.suppression(bucket: bucket, moment: moment, at: now()) {
            return rememberSilence(moment, because: reason)
        }

        let volume = settings.volume(for: moment)
        output.stop()
        gate.interrupted()
        let lasting = output.play(PlayRequest(url: url, volume: volume))
        previewUntil = 0
        guard lasting > 0 else { return rememberSilence(moment, because: .playbackFailed) }
        // Opening and preparing the audio can take longer than the sound itself.
        gate.started(bucket: bucket, moment: moment, at: now(), lasting: lasting)
        store.lastSilentSound = volume == 0 ? SilentSound(moment: moment, reason: .zeroVolume) : nil
    }

    private func rememberSilence(_ moment: SoundMoment, because reason: SoundSilenceReason) {
        store.lastSilentSound = SilentSound(moment: moment, reason: reason)
    }

    /// Check the assigned alert, including its fallback, through the explicit preview path.
    func checkSound(_ slot: SoundSlot) -> SoundCheckResult? {
        let settings = store.settings
        let volume = settings.volume(for: slot.moment)
        let choice = settings.choice(bucket: slot.bucket, moment: slot.moment)
        let assigned = url(for: choice)
        let outcome: SoundCheckResult.Outcome
        if let url = assigned ?? resolve(bucket: slot.bucket, moment: slot.moment) {
            let submitted = startPreview(PlayRequest(url: url, volume: volume))
            if !submitted { outcome = .silent(.playbackFailed) }
            else if volume == 0 { outcome = .silent(.zeroVolume) }
            else { outcome = .submitted(usingFallback: assigned == nil) }
        } else {
            stopPreview()
            outcome = .silent(choice == .none ? .noAssignment : .missingMedia)
        }
        return SoundCheckResult(volume: volume, outcome: outcome)
    }

    /// Settings: hear a choice at the volume it would have for this moment. Ignores the master
    /// switch and the gate. Silence and missing files just stop the previous preview.
    func preview(_ c: SoundChoice, as moment: SoundMoment) {
        guard let url = url(for: c) else {
            stopPreview()
            return
        }
        startPreview(PlayRequest(url: url, volume: store.settings.volume(for: moment)))
    }

    /// Clip editor: hear a window of a file, with its own fades, at the real level.
    @discardableResult
    func preview(file: URL, start: TimeInterval, length: TimeInterval, fade: TimeInterval,
                 as moment: SoundMoment) -> Bool {
        startPreview(PlayRequest(url: file, volume: store.settings.volume(for: moment), start: start, length: length,
                                 fadeIn: fade, fadeOut: fade))
    }

    /// Clip editor: the same, from the editor's spec. The spec is passed through as it stands;
    /// the editor clamps it with `ClipSpec.clamped(to:)` and `plan` clamps again to the file.
    @discardableResult
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool {
        preview(file: file, start: spec.start, length: spec.length, fade: spec.fade, as: moment)
    }

    func stopPreview() {
        guard now() < previewUntil else { return }
        output.stop()
        previewUntil = 0
    }

    /// Pays the framework's first-use cost: builds and prepares one player, never plays it.
    func warmUp() {
        guard let url = resolve(bucket: "claude", moment: .attention) else { return }
        DispatchQueue.global(qos: .utility).async { _ = Self.prepare(url) }
    }

    // MARK: Pieces

    /// Opens the file and prepares it to play without playing it.
    @discardableResult
    static func prepare(_ url: URL) -> Bool {
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        return p.prepareToPlay()
    }

    /// Clamps a request to the file: inside its length, at most `maxDuration`, with the tail
    /// fade added only when the cap cut the sound short. Nil when nothing is left to play.
    static func plan(for r: PlayRequest, fileDuration: TimeInterval) -> Plan? {
        let start = min(max(r.start, 0), fileDuration)
        let available = fileDuration - start
        guard available > 0 else { return nil }
        let wanted = min(r.length ?? available, available)
        guard wanted > 0 else { return nil }
        let length = min(wanted, maxDuration)
        let capped = wanted > maxDuration
        let fadeIn = min(max(r.fadeIn, 0), length / 2)
        let fadeOut = min(max(r.fadeOut, capped ? tailFade : 0), length / 2)
        return Plan(start: start, length: length, fadeIn: fadeIn, fadeOut: fadeOut)
    }

    private static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func resolve(bucket: String, moment: SoundMoment) -> URL? {
        SoundResolver.resolve(bucket: bucket, moment: moment, settings: store.settings,
                              library: library, clipsDir: store.clipsDir, exists: Self.fileExists)
    }

    private func url(for choice: SoundChoice) -> URL? {
        SoundResolver.url(for: choice, settings: store.settings, library: library,
                          clipsDir: store.clipsDir, exists: Self.fileExists)
    }

    @discardableResult
    private func startPreview(_ r: PlayRequest) -> Bool {
        output.stop()
        gate.interrupted()
        let lasting = output.play(r)
        previewUntil = now() + lasting
        return lasting > 0
    }
}

// MARK: - AVFoundation output

/// A new `AVAudioPlayer` per sound, so it follows whatever the default output device is at
/// that moment. Fades and the stop are scheduled on the main queue.
final class AVSoundOutput: SoundOutput {
    private var player: AVAudioPlayer?
    private var scheduled: [DispatchWorkItem] = []

    func play(_ r: PlayRequest) -> TimeInterval {
        stop()
        guard let p = try? AVAudioPlayer(contentsOf: r.url),
              let plan = SoundPlayer.plan(for: r, fileDuration: p.duration)
        else { return 0 }

        p.currentTime = plan.start
        p.volume = plan.fadeIn > 0 ? 0 : r.volume
        p.prepareToPlay()
        guard p.play() else { return 0 }
        if plan.fadeIn > 0 { p.setVolume(r.volume, fadeDuration: plan.fadeIn) }
        if plan.fadeOut > 0 {
            schedule(after: plan.length - plan.fadeOut) { p.setVolume(0, fadeDuration: plan.fadeOut) }
        }
        schedule(after: plan.length) { p.stop() }
        player = p
        return plan.length
    }

    func stop() {
        scheduled.forEach { $0.cancel() }
        scheduled = []
        player?.stop()
        player = nil
    }

    private func schedule(after delay: TimeInterval, _ body: @escaping () -> Void) {
        let item = DispatchWorkItem(block: body)
        scheduled.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: item)
    }
}
