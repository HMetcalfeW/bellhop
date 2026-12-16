import BellhopSupport
import Foundation
import Testing

@Suite struct DecisionWireTests {
    @Test(arguments: [DecisionWire.claude, DecisionWire.codex])
    func eachAgentsTimesStayOrdered(timing: DecisionWire.Timing) {
        // The app gives up first, then the waiting hook's own alarm, then the agent's hook timeout.
        #expect(timing.expiry < timing.selfAlarm)
        #expect(timing.selfAlarm < timing.hookTimeout)
    }

    @Test func theTimesAreTheOnesTheHooksAreInstalledWith() {
        #expect(DecisionWire.claude.expiry == 300)
        #expect(DecisionWire.claude.selfAlarm == 310)
        #expect(DecisionWire.claude.hookTimeout == 320)
        #expect(DecisionWire.codex.expiry == 120)
        #expect(DecisionWire.codex.selfAlarm == 130)
        #expect(DecisionWire.codex.hookTimeout == 140)
    }

    @Test func theHookStaysClearOfTheAppsLineCap() {
        #expect(DecisionWire.hookLineLimit < DecisionWire.requestLineCap)
        #expect(DecisionWire.requestLineCap == 128 * 1024)
        #expect(DecisionWire.hookLineLimit == 120 * 1024)
    }

    @Test func claudeAndCodexGetTheirOwnTiming() {
        #expect(DecisionWire.timing(agent: "claude") == DecisionWire.claude)
        #expect(DecisionWire.timing(agent: "codex") == DecisionWire.codex)
    }

    @Test(arguments: ["", "Claude", "gemini", "claude "])
    func anyOtherNameGetsTheShorterCodexTiming(agent: String) {
        #expect(DecisionWire.timing(agent: agent) == DecisionWire.codex)
    }

    @Test func theReplyLinesAreExactlyTheBytesTheHookAccepts() {
        #expect(DecisionWire.allowLine == "{\"d\":\"allow\"}\n")
        #expect(DecisionWire.denyLine == "{\"d\":\"deny\"}\n")
        #expect(DecisionWire.allowLine == DecisionWire.allowReply + "\n")
        #expect(DecisionWire.denyLine == DecisionWire.denyReply + "\n")
        #expect(DecisionWire.allowReply != DecisionWire.denyReply)
    }

    @Test func theSocketNameIsTheOneTheHookConnectsTo() {
        #expect(DecisionWire.socketName == "decide.sock")
    }
}
