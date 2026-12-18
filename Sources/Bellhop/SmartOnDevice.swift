import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// The On-Device provider: Apple's on-device language model behind a small seam, so every rule here
// is tested with a fake and no test calls the real model. It names sessions and nothing else.
// FoundationModels is compiled in only when the SDK has it and is loaded weakly, so the app still
// launches on a macOS that lacks it; only `OnDeviceModels.live()` checks the running system.

/// Whether the model can answer right now. Read before every request, never stored.
enum OnDeviceStatus: Equatable, CaseIterable {
    case available, appleIntelligenceOff, notEligible, notReady, needsMacOS26, notInBuild
}

/// Why a request got no usable reply.
enum OnDeviceError: Equatable, CaseIterable {
    case contextTooLong, guardrail, refusal, language, decoding, rateLimited, concurrent,
         assetsUnavailable, other
}

enum OnDeviceReply: Equatable {
    case text(String)
    case failed(OnDeviceError)
}

/// The one thing the classifier needs from the system model. `respond` never throws: every error
/// comes back as an `OnDeviceError`.
protocol OnDeviceModel: Sendable {
    func status() -> OnDeviceStatus
    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply
}

struct OnDeviceClassifier: SmartClassifier {
    static let timeout: TimeInterval = 10
    static let maxTokens = 120
    static let instructions = """
        You name coding-agent sessions. Given the user's first request and latest request, reply with a title of at most 6 words and under 50 characters, no quotes, no trailing period, no preamble. Name the task, not the tool.
        Example reply: Speed up image export
        Example reply: Fix login redirect loop
        Reply with the title only, on a single line.
        """
    /// The model's context window is small, and one CJK character or emoji can cost more than a
    /// token, so text that is mostly outside ASCII gets half the room.
    static let promptLimit = 2_800
    static let nonASCIIPromptLimit = 1_400

    let model: OnDeviceModel
    var timeout: TimeInterval = OnDeviceClassifier.timeout
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    /// A title request is answered; any other task is a no-result without touching the model, so a
    /// caller that routes a turn line here gets an empty reply and nothing is sent.
    func classify(_ request: SmartRequest) async -> Result<String, SmartFailure> {
        guard request.task == .title, !Task.isCancelled, let prompt = Self.prompt(for: request),
              model.status() == .available else { return .success("") }
        switch await race(prompt: prompt) {
        case .reply(.text(let text)): return .success(Self.firstLine(of: text))
        case .reply(.failed(let error)): return Self.result(for: error)
        case .timedOut: return .failure(.timedOut)
        case .cancelled: return .success("")
        }
    }

    /// The model sometimes writes several titles on separate lines, or a title and then a sentence or
    /// a labelled repeat. The first non-empty line is the title it meant; the rest would only push a
    /// good title over the length limit. A first line that is itself a label or chatter is kept as
    /// written, so the caller's own rules reject it.
    static func firstLine(of text: String) -> String {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    /// What each failure means to the caller. A reply the model would not or could not give is
    /// "no result": asking again with the same text gets the same answer. Rate limits and a missing
    /// download are about the moment, so they are failures the caller retries later.
    static func result(for error: OnDeviceError) -> Result<String, SmartFailure> {
        switch error {
        case .contextTooLong, .guardrail, .refusal, .language, .decoding, .other: return .success("")
        case .rateLimited, .concurrent: return .failure(.rateLimited)
        case .assetsUnavailable: return .failure(.server)
        }
    }

    // MARK: Prompt

    /// The title prompt, or nil when the request has no first prompt to name. `current_title` is not
    /// sent: the instructions ask for a fresh title.
    static func prompt(for request: SmartRequest) -> String? {
        guard case .string(let first)? = request.input["first_prompt"] else { return nil }
        var latest = ""
        if case .string(let text)? = request.input["latest_prompt"] { latest = text }
        return prompt(first: first, latest: latest)
    }

    /// Over budget, the latest request loses its start first (its end is what the user asked for
    /// last), then the first request does.
    static func prompt(first: String, latest: String) -> String? {
        var first = Substring(first)
        var latest = Substring(latest)
        while true {
            let text = join(first, latest)
            let excess = text.count - limit(for: text)
            guard excess > 0 else { return first.isEmpty ? nil : text }
            if !latest.isEmpty {
                latest = latest.dropFirst(excess)
            } else {
                first = first.dropFirst(excess)
            }
        }
    }

    private static func join(_ first: Substring, _ latest: Substring) -> String {
        var text = "First request: \(first)"
        if !latest.isEmpty { text += "\nLatest request: \(latest)" }
        return text
    }

    /// 1,400 when more than a fifth of the characters are outside ASCII, else 2,800.
    static func limit(for text: String) -> Int {
        let outside = text.reduce(0) { $0 + ($1.isASCII ? 0 : 1) }
        return outside * 5 > text.count ? nonASCIIPromptLimit : promptLimit
    }

    // MARK: Timeout

    private enum Race: Sendable {
        case reply(OnDeviceReply), timedOut, cancelled
    }

    /// The model's reply, or a timeout when `timeout` passed first. The loser is cancelled and not
    /// waited for: a model that ignores cancellation must not hold the caller past its deadline.
    private func race(prompt: String) async -> Race {
        let (outcomes, sink) = AsyncStream.makeStream(of: Race.self, bufferingPolicy: .bufferingOldest(1))
        let model = self.model, sleep = self.sleep, timeout = self.timeout
        let work = Task {
            sink.yield(.reply(await model.respond(instructions: Self.instructions, prompt: prompt,
                                                  maxTokens: Self.maxTokens)))
        }
        let timer = Task {
            await sleep(timeout)
            sink.yield(.timedOut)
        }
        var iterator = outcomes.makeAsyncIterator()
        let first = await iterator.next()
        work.cancel()
        timer.cancel()
        // A stream that ends without a value means the caller cancelled: `next` returns nil then.
        return first ?? .cancelled
    }
}

// MARK: - The system model

/// A model that cannot run here, for a macOS or a build without FoundationModels.
struct UnavailableOnDeviceModel: OnDeviceModel {
    let reason: OnDeviceStatus
    func status() -> OnDeviceStatus { reason }
    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply { .failed(.other) }
}

enum OnDeviceModels {
    /// The only place that asks which macOS is running.
    static func live() -> OnDeviceModel {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) { return LiveOnDeviceModel() }
        return UnavailableOnDeviceModel(reason: .needsMacOS26)
        #else
        return UnavailableOnDeviceModel(reason: .notInBuild)
        #endif
    }
}

#if canImport(FoundationModels)
@available(macOS 26, *)
extension OnDeviceModels {
    static func onDeviceStatus(_ availability: SystemLanguageModel.Availability) -> OnDeviceStatus {
        switch availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .notEligible
        case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceOff
        case .unavailable(.modelNotReady): return .notReady
        // A reason this build does not know is the same wait as a model still downloading.
        case .unavailable: return .notReady
        }
    }

    /// `unsupportedGuide` and a case this build does not know have no cause the caller could act on.
    static func onDeviceError(_ error: LanguageModelSession.GenerationError) -> OnDeviceError {
        switch error {
        case .exceededContextWindowSize: return .contextTooLong
        case .guardrailViolation: return .guardrail
        case .refusal: return .refusal
        case .unsupportedLanguageOrLocale: return .language
        case .decodingFailure: return .decoding
        case .rateLimited: return .rateLimited
        case .concurrentRequests: return .concurrent
        case .assetsUnavailable: return .assetsUnavailable
        case .unsupportedGuide: return .other
        @unknown default: return .other
        }
    }
}

/// A fresh session per request: nothing is carried from one session's text to the next.
@available(macOS 26, *)
struct LiveOnDeviceModel: OnDeviceModel {
    func status() -> OnDeviceStatus {
        OnDeviceModels.onDeviceStatus(SystemLanguageModel.default.availability)
    }

    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply {
        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: prompt, options: GenerationOptions(maximumResponseTokens: maxTokens))
            return .text(response.content)
        } catch let error as LanguageModelSession.GenerationError {
            return .failed(OnDeviceModels.onDeviceError(error))
        } catch {
            return .failed(.other)
        }
    }
}
#endif
