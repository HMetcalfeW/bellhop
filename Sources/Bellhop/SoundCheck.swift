enum SoundSilenceReason: Equatable {
    case disabled, noAssignment, zeroVolume, missingMedia, cooldown, higherPriority, playbackFailed

    var message: String {
        switch self {
        case .disabled: "Play sounds is off"
        case .noAssignment: "No sound assigned"
        case .zeroVolume: "Volume is 0%"
        case .missingMedia: "Sound file unavailable"
        case .cooldown: "Repeat alert skipped"
        case .higherPriority: "A higher-priority alert took precedence"
        case .playbackFailed: "Audio playback couldn’t start"
        }
    }
}

struct SilentSound: Equatable {
    let moment: SoundMoment
    let reason: SoundSilenceReason

    var message: String { "Last silent alert · \(moment.label) · \(reason.message)" }
}

struct SoundCheckResult: Equatable {
    enum Outcome: Equatable {
        case submitted(usingFallback: Bool)
        case silent(SoundSilenceReason)
    }

    let volume: Float
    let outcome: Outcome

    var failed: Bool { outcome == .silent(.missingMedia) || outcome == .silent(.playbackFailed) }

    func message(for moment: SoundMoment) -> String {
        let message: String
        switch outcome {
        case .submitted(usingFallback: false): message = "Sent to audio output"
        case .submitted(usingFallback: true): message = "Fallback sent to audio output"
        case .silent(.zeroVolume): message = "Silent at this level"
        case .silent(let reason): message = reason.message
        }
        return "\(moment.label) check · Effective volume \(SoundSettings.percent(Double(volume)))% · \(message)"
    }
}
