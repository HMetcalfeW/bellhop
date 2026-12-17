import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

/// What a scenario must leave the session looking like once its events have been ingested.
struct ExpectedState: Sendable {
    var phase: Phase
    var attention: AttentionKind?
    var attentionTitle: String?
    var tool: ToolActivity?
    var runningSubagents = 0
    var lastMessage: String?
    /// What `lastPrompt` must hold. Nil leaves it unchecked.
    var prompt: String?
    /// Index of the event whose timestamp `lastSessionStartAt` must hold. Only a real `SessionStart`
    /// sets it, so it tells that event apart from one the store does not know, which also leaves an
    /// idle session. Nil leaves it unchecked.
    var sessionStartEvent: Int?
}

/// One hook scenario for one agent: raw payloads as the agent writes them on stdin, in order.
struct ScenarioFixture: Sendable, CustomTestStringConvertible {
    let agent: AgentID
    let scenario: AgentDescriptor.Feature
    let events: [String]
    let expect: ExpectedState
    /// Indices of the events the agent's dialect drops: nothing is sent for them, so the store never sees them.
    var droppedEvents: Set<Int> = []

    var testDescription: String { "\(agent) \(scenario)" }
}

enum ConformanceMatrix {
    /// Problems; empty when every (known agent, hook scenario) pair is covered as declared: an
    /// available pair has exactly one fixture, an unsupported pair has none.
    static func problems(_ descriptors: [AgentDescriptor], _ fixtures: [ScenarioFixture]) -> [String] {
        var found: [String] = []
        for descriptor in descriptors {
            for scenario in AgentDescriptor.Feature.hookScenarios {
                let count = fixtures.filter { $0.agent == descriptor.id && $0.scenario == scenario }.count
                let available = descriptor.support[scenario]?.isAvailable == true
                if available, count == 0 {
                    found.append("\(descriptor.id) \(scenario): declared supported but has no fixture")
                } else if available, count > 1 {
                    found.append("\(descriptor.id) \(scenario): has \(count) fixtures, expected one")
                } else if !available, count > 0 {
                    found.append("\(descriptor.id) \(scenario): declared unsupported but has a fixture")
                }
            }
        }
        let known = Set(descriptors.map(\.id))
        for fixture in fixtures {
            if !known.contains(fixture.agent) {
                found.append("\(fixture.agent) \(fixture.scenario): fixture for an agent with no descriptor")
            } else if !AgentDescriptor.Feature.hookScenarios.contains(fixture.scenario) {
                found.append("\(fixture.agent) \(fixture.scenario): not a hook scenario")
            }
        }
        return found
    }

    /// Reasons a payload is not safe to commit: a home directory other than the placeholder one, an
    /// address, or anything the redactor takes for a secret.
    static func sanitizationProblems(_ fixture: ScenarioFixture) -> [String] {
        var found: [String] = []
        for (index, event) in fixture.events.enumerated() {
            let label = "\(fixture.testDescription) event \(index)"
            // The raw text, every decoded string, and the payload re-serialised whole: JSON may write
            // `/` as `\/` or a letter as `\u0068`, and an escaped key hides its value's context
            // from the raw text.
            let strings = decodedStrings(event)
            let texts = [event] + strings + [reserialised(event)].compactMap { $0 }
            if texts.contains(where: { $0.range(of: #"(?i:/users/)(?!tester/)"#, options: .regularExpression) != nil }) {
                found.append("\(label): a home directory other than /Users/tester")
            }
            // Any `@` is an address or a handle, except in a line that is `@@` alone or one that
            // opens with a numeric `@@ -a,b +c,d @@` hunk header. Decoded strings carry the real line breaks;
            // the raw text only stands in when the payload is not JSON.
            let atTexts = strings.isEmpty ? [event] : strings
            if atTexts.contains(where: { $0.replacingOccurrences(of: hunkMarker, with: "", options: .regularExpression).contains("@") }) {
                found.append("\(label): contains an address or handle")
            }
            if texts.contains(where: { Redactor.scrub($0).hits > 0 }) { found.append("\(label): the redactor flags it") }
        }
        return found
    }

    /// `@@` alone on a line (Codex `apply_patch`), or a unified-diff header `@@ -a,b +c,d @@` (the
    /// counts optional) at the start of a line, followed by the end of the line or a space.
    private static let hunkMarker = #"(?m)^@@(?:$| -[0-9]+(?:,[0-9]+)? \+[0-9]+(?:,[0-9]+)? @@(?=$| ))"#

    /// The payload decoded and written out again, so every escape is resolved in place; nil when it is not JSON.
    private static func reserialised(_ json: String) -> String? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Every string value and key in a JSON payload, decoded; empty when it is not JSON.
    private static func decodedStrings(_ json: String) -> [String] {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed) else { return [] }
        func walk(_ node: Any) -> [String] {
            switch node {
            case let text as String: [text]
            case let array as [Any]: array.flatMap(walk)
            case let object as [String: Any]: object.flatMap { [$0.key] + walk($0.value) }
            default: []
            }
        }
        return walk(value)
    }

    /// Problems running a payload set through the store; empty when the final state matches.
    static func stateProblems(_ fixture: ScenarioFixture) -> [String] {
        guard let session = ScenarioRunner.run(fixture) else {
            return ["\(fixture.testDescription): no session after ingesting the events"]
        }
        var found: [String] = []
        func check<T: Equatable>(_ what: String, _ got: T, _ want: T) {
            if got != want { found.append("\(fixture.testDescription): \(what) is \(got), expected \(want)") }
        }
        check("agent", session.agent, fixture.agent.rawValue)
        check("phase", session.phase, fixture.expect.phase)
        check("attention kind", session.attention?.kind, fixture.expect.attention)
        check("attention title", session.attention?.title, fixture.expect.attentionTitle)
        check("tool", session.tool, fixture.expect.tool)
        check("running subagents", session.runningSubagentCount, fixture.expect.runningSubagents)
        check("last message", session.lastMessage, fixture.expect.lastMessage)
        if let prompt = fixture.expect.prompt { check("last prompt", session.lastPrompt, prompt) }
        if let index = fixture.expect.sessionStartEvent {
            check("last session start", session.lastSessionStartAt, ScenarioRunner.date(ofEvent: index))
        }
        return found
    }
}

enum ScenarioRunner {
    /// When the store is told event `index` happened.
    static func date(ofEvent index: Int) -> Date { Date(timeIntervalSince1970: t0.timeIntervalSince1970 + Double(index + 1)) }

    /// Feeds the payloads, one second apart, through a fresh store the way the app's event server
    /// does. No pid, so no process checks; no title or details lookup, so nothing reads `~/.claude`
    /// or `~/.codex`. Each payload goes through the agent's hook dialect first, as `bellhop-hook`
    /// does, and one it drops never reaches the store. Nil when the payloads are not JSON objects,
    /// the agent has no dialect, or no session opens.
    static func run(_ fixture: ScenarioFixture) -> AgentSession? {
        _ = TestEnv.support
        guard let dialect = HookDialect.of(fixture.agent) else { return nil }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.branchLookup = { _ in nil }
        var sessionID: String?
        for (index, raw) in fixture.events.enumerated() {
            guard let native = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else { return nil }
            guard let event = dialect.event(from: native) else { continue }
            sessionID = event["session_id"] as? String ?? sessionID
            store.ingest(["v": 1, "agent": fixture.agent.rawValue, "event": event,
                          "ts": date(ofEvent: index).timeIntervalSince1970])
        }
        return sessionID.flatMap { store.sessions[$0] }
    }
}

/// A fixture for one pair with a trivial state, for exercising the matrix on synthetic tables.
private func stub(_ agent: String, _ scenario: AgentDescriptor.Feature, events: [String] = ["{}"]) -> ScenarioFixture {
    ScenarioFixture(agent: AgentID(rawValue: agent), scenario: scenario, events: events, expect: ExpectedState(phase: .idle))
}

/// Every pair the descriptors declare available, one stub fixture each.
private func complete(_ descriptors: [AgentDescriptor]) -> [ScenarioFixture] {
    descriptors.flatMap { descriptor in
        AgentDescriptor.Feature.hookScenarios
            .filter { descriptor.support[$0]?.isAvailable == true }
            .map { stub(descriptor.id.rawValue, $0) }
    }
}

let allScenarioFixtures = claudeScenarioFixtures + codexScenarioFixtures + agyScenarioFixtures

@Suite struct AgentConformanceTests {
    init() { _ = TestEnv.support }

    @Test func everyDeclaredPairHasExactlyOneFixtureAndEveryGapHasNone() {
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, allScenarioFixtures).isEmpty)
    }

    @Test func everyFixtureIsSanitized() {
        for fixture in allScenarioFixtures {
            #expect(ConformanceMatrix.sanitizationProblems(fixture).isEmpty, "\(fixture.testDescription)")
        }
    }

    @Test func everyFixtureEventIsAJSONObjectWhoseCanonicalFormNamesItsHookEventUnlessTheFixtureListsItAsDropped() {
        for fixture in allScenarioFixtures {
            let dialect = HookDialect.of(fixture.agent)
            #expect(dialect != nil, "\(fixture.testDescription)")
            for (index, raw) in fixture.events.enumerated() {
                let native = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
                #expect(native != nil, "\(fixture.testDescription)")
                let event = native.flatMap { dialect?.event(from: $0) }
                if fixture.droppedEvents.contains(index) {
                    #expect(event == nil, "\(fixture.testDescription) event \(index) is listed as dropped")
                    continue
                }
                #expect(event?["hook_event_name"] is String, "\(fixture.testDescription) event \(index)")
                #expect(event?["session_id"] is String, "\(fixture.testDescription) event \(index)")
            }
        }
    }

    @Test func onlyAntigravityFixturesDropEvents() {
        for fixture in allScenarioFixtures where fixture.agent != .agy {
            #expect(fixture.droppedEvents.isEmpty, "\(fixture.testDescription)")
        }
        #expect(agyScenarioFixtures.contains { !$0.droppedEvents.isEmpty })
    }

    @Test func everyKnownAgentHasAHookDialect() {
        for descriptor in AgentDescriptor.all {
            #expect(HookDialect.of(descriptor.id) != nil, "\(descriptor.id)")
        }
    }

    @Test func aFixtureForAnAgentWithNoDialectOpensNoSession() {
        let event = #"{"session_id":"s-1","hook_event_name":"Stop"}"#
        #expect(ScenarioRunner.run(stub("claude", .stop, events: [event])) != nil)
        #expect(ScenarioRunner.run(stub("future", .stop, events: [event])) == nil)
    }

    @Test func aDroppedEventReachesNoSession() {
        let events = [#"{"conversationId":"c-1","hookEventName":"PostInvocation","invocationNum":2}"#]
        #expect(ScenarioRunner.run(stub("agy", .stop, events: events)) == nil)
    }

    @Test func theDeclaredGapsAreExactlyTheKnownOnes() {
        let gaps = AgentDescriptor.all.flatMap { descriptor in
            AgentDescriptor.Feature.hookScenarios
                .filter { descriptor.support[$0]?.isAvailable != true }
                .map { "\(descriptor.id) \($0)" }
        }
        #expect(gaps == ["codex question", "agy edit", "agy permissionRequest", "agy question", "agy subagent"])
    }

    // MARK: The check itself must fail when a pair is neither covered nor declared a gap.

    @Test func aCompleteSyntheticTableHasNoProblems() {
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, complete(AgentDescriptor.all)).isEmpty)
    }

    @Test func aDroppedFixtureIsReportedAsAMissingPair() {
        let dropped = complete(AgentDescriptor.all).filter { !($0.agent == .claude && $0.scenario == .edit) }
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, dropped)
            == ["claude edit: declared supported but has no fixture"])
    }

    @Test func aFixtureForADeclaredGapIsReportedAsStale() {
        let stale = complete(AgentDescriptor.all) + [stub("codex", .question)]
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, stale)
            == ["codex question: declared unsupported but has a fixture"])
    }

    @Test func aDuplicatedFixtureIsReported() {
        let doubled = complete(AgentDescriptor.all) + [stub("claude", .stop)]
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, doubled)
            == ["claude stop: has 2 fixtures, expected one"])
    }

    @Test func aFixtureForAnAgentWithNoDescriptorIsReported() {
        let extra = complete(AgentDescriptor.all) + [stub("future", .stop)]
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, extra)
            == ["future stop: fixture for an agent with no descriptor"])
    }

    @Test func aFixtureForAFeatureThatIsNotAHookScenarioIsReported() {
        let extra = complete(AgentDescriptor.all) + [stub("claude", .phoneAlerts)]
        #expect(ConformanceMatrix.problems(AgentDescriptor.all, extra)
            == ["claude phoneAlerts: not a hook scenario"])
    }

    @Test func aNewAgentMustCoverEveryScenarioItDeclares() {
        var support = AgentDescriptor.claude.support
        support[.subagent] = .unsupported("test")
        let future = AgentDescriptor(id: AgentID(rawValue: "future"), name: "Future", shortName: "Future",
                                     processModel: .ownProcess, approvalTiming: DecisionWire.claude, support: support)
        let descriptors = AgentDescriptor.all + [future]
        let problems = ConformanceMatrix.problems(descriptors, complete(AgentDescriptor.all))
        #expect(problems.count == AgentDescriptor.Feature.hookScenarios.count - 1)
        #expect(problems.allSatisfy { $0.hasPrefix("future ") && $0.hasSuffix("declared supported but has no fixture") })
        #expect(!problems.contains { $0.hasPrefix("future subagent") })
    }

    // MARK: The sanitization and state checks must fail on bad input.

    @Test(arguments: [
        #"{"cwd":"/Users/someone/proj"}"#,
        #"{"cwd":"\/Users\/someone\/proj"}"#,
        #"{"cwd":"\u002fUsers\u002fsomeone\u002fproj"}"#,
        #"{"cwd":"/Users/tester/proj","email":"someone@example.com"}"#,
        #"{"cwd":"/Users/tester/proj","by":"name@host"}"#,
        #"{"cwd":"/Users/tester/proj","by":"name\u0040host"}"#,
        #"{"patch":"@@ -1 +1 @@\n-a\n+b@host"}"#,
        #"{"note":"a@@b"}"#,
        #"{"note":"see @@ -1 +1 @@ here"}"#,
        #"{"patch":"@@ -1 +1 @@ by name@host\n-a\n+b"}"#,
        #"{"patch":"@@x @@ y\n-a"}"#,
        #"{"patch":"@@@\n-a"}"#,
        #"{"patch":"@@ by name@host\n-a"}"#,
        #"{"note":"@@ hello"}"#,
        #"{"note":"@@ arbitrary @@"}"#,
        #"{"patch":"@@ -1 +1 @@x\n-a"}"#,
        #"{"patch":"@@ -a +b @@\n-a"}"#,
        #"{"patch":"@@ \n-a"}"#,
        // ICU's `\d` takes any decimal digit; a hunk header counts in ASCII digits only.
        #"{"patch":"@@ -\u0661 +\u0661 @@\n-a"}"#,
        #"{"patch":"@@ -1,\u0662 +1 @@ by\n-a"}"#,
        #"{"cwd":"/users/someone/proj"}"#,
        #"{"cwd":"/USERS/someone/proj"}"#,
        #"{"cwd":"/users/\u0073omeone/proj"}"#,
        #"{"pass\u0077ord":"hunter2hunter2"}"#,
        #"{"token":"ghp_abcdefghijklmnopqrstuvwxyz0123456789"}"#,
    ])
    func aUnsafePayloadIsReported(_ event: String) {
        #expect(!ConformanceMatrix.sanitizationProblems(stub("claude", .stop, events: [event])).isEmpty)
    }

    @Test func aSafePayloadIsNotReported() {
        let event = #"{"cwd":"/Users/tester/work/proj","session_id":"8f3a1c52-7b64-4e0d-9a21-5d6e0c7b1f90"}"#
        #expect(ConformanceMatrix.sanitizationProblems(stub("claude", .stop, events: [event])).isEmpty)
    }

    @Test func aHunkMarkerIsNotAnAddress() {
        let event = #"{"cwd":"/Users/tester/proj","patch":"@@ -1 +1 @@\n-a\n+b"}"#
        #expect(ConformanceMatrix.sanitizationProblems(stub("claude", .stop, events: [event])).isEmpty)
    }

    @Test func aBareHunkMarkerAndAHunkWithContextAreNotAddresses() {
        for patch in [#"@@\n-a\n+b"#, #"*** Begin Patch\n@@\n-a"#, #"@@ -1,2 +3,4 @@ func f() {\n-a"#] {
            let event = #"{"cwd":"/Users/tester/proj","patch":"\#(patch)"}"#
            #expect(ConformanceMatrix.sanitizationProblems(stub("claude", .stop, events: [event])).isEmpty, "\(patch)")
        }
    }

    @Test func aMisspeltSessionStartDoesNotSatisfyTheSessionStartExpectation() {
        let real = #"{"session_id":"s1","hook_event_name":"SessionStart","source":"startup"}"#
        let misspelt = #"{"session_id":"s1","hook_event_name":"SessionStrat","source":"startup"}"#
        let expect = ExpectedState(phase: .idle, sessionStartEvent: 0)
        let good = ScenarioFixture(agent: .claude, scenario: .sessionStart, events: [real], expect: expect)
        let bad = ScenarioFixture(agent: .claude, scenario: .sessionStart, events: [misspelt], expect: expect)
        #expect(ConformanceMatrix.stateProblems(good).isEmpty)
        let problems = ConformanceMatrix.stateProblems(bad)
        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("claude sessionStart: last session start is") == true)
    }

    @Test func aStateThatDoesNotMatchTheExpectationIsReported() {
        let events = [#"{"session_id":"s1","hook_event_name":"SessionStart","source":"startup"}"#]
        let wrong = ScenarioFixture(agent: .claude, scenario: .sessionStart, events: events,
                                    expect: ExpectedState(phase: .working))
        #expect(ConformanceMatrix.stateProblems(wrong) == ["claude sessionStart: phase is idle, expected working"])
    }

    @Test func payloadsThatAreNotJSONOpenNoSession() {
        #expect(ScenarioRunner.run(stub("claude", .stop, events: ["not json"])) == nil)
        #expect(ConformanceMatrix.stateProblems(stub("claude", .stop, events: ["not json"]))
            == ["claude stop: no session after ingesting the events"])
    }
}
