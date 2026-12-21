import Foundation
import Testing
@testable import Bellhop

@Suite struct GlanceTests {
    @MainActor @Test func sevenSessionsFitWithTheLeadingQuestionAndKeepTheFailureVisible() throws {
        let now = at(1_800)
        let sessions = Snapshot.glanceStore(now: now).ordered
        let groups = Metrics.groups(sessions)
        let rows = groups.flatMap(\.sessions)
        let leading = try #require(Metrics.leadingQuestion(sessions))
        #expect(rows.count == 7 && Set(rows.map(\.id)).count == 7)
        #expect(rows.first?.id == leading.sessionID)
        #expect(rows.contains { $0.phase == .error })
        #expect(Set(rows.map(\.agent)).count == 3)
        #expect(Metrics.contentHeight(rows, []) < Metrics.maxList)

        let command = try #require(rows.first { $0.id.hasSuffix("000002") })
        let readout = try #require(SessionReadout.make(rows, now: now, home: "/").first { $0.id == command.id })
        let activity = try #require(RowText.sessionActivity(command, readout: readout, detail: .standard))
        #expect(!activity.text.contains("--filter"))
        let commands = SessionReadout.detailLines(for: command).filter(\.isCommand)
        #expect(commands.count == 1 && commands.first?.text.contains("--filter") == true)

        let team = try #require(rows.first { $0.id.hasSuffix("000007") })
        let teamReadout = try #require(SessionReadout.make([team], now: now, home: "/").first)
        #expect(RowText.sessionActivity(team, readout: teamReadout, detail: .standard)?.text == "2 agents working")
    }

    @Test func detailKeepsDistinctShellsThatShareTheirFirstLine() {
        var session = AgentSession(id: "shells", at: at(1))
        session.apply("PreToolUse", ["tool_name": "Bash", "tool_use_id": "background", "tool_input": [
            "command": "cd /work\n./background-check", "run_in_background": true,
        ]], at: at(2))
        let single = SessionReadout.detailLines(for: session)
        #expect(single.map(\.label) == ["Background shell"])

        session.apply("PreToolUse", ["tool_name": "Bash", "tool_use_id": "foreground", "tool_input": [
            "command": "cd /work\n./foreground-check",
        ]], at: at(3))
        let both = SessionReadout.detailLines(for: session)
        #expect(both.map(\.label) == ["Shell", "Background shell"])
        #expect(both.first?.text == "cd /work" && both.last?.text.contains("./background-check") == true)
    }

    @MainActor @Test(arguments: AppearancePreferences.Detail.allCases)
    func matchingVisibleTitlePrefixesKeepDistinctProjectTags(detail: AppearancePreferences.Detail) throws {
        let sessions = Snapshot.demoSameFolderStore().ordered
        let readouts = SessionReadout.make(sessions, now: at(1_800_003_640), home: "/")
        let labels = RowLabels(sessions)
        let tags = RowMeasure.glanceTags(sessions, readouts: readouts, labels: labels, detail: detail)

        #expect(tags == ["f3": "id f3", "f4": "id f4"])
        for id in ["f1", "f2", "f3", "f4"] {
            let readout = try #require(readouts.first { $0.id == id })
            let expected = ["f3", "f4"].contains(id) ? "api · id \(id)" : "api"
            #expect(RowText.sessionProject(readout, tag: tags[id]) == expected)
        }
    }

    @Test func promotingAnOlderQuestionKeepsOneRowAndFreezesPriorityUntilThePointerLeaves() throws {
        let older = pending("older", since: at(2))
        let newer = pending("newer", since: at(5))
        let working = AgentSession(id: "working", at: at(1))
        let groups = Metrics.groups([newer, working, older])
        #expect(groups.flatMap(\.sessions).map(\.id) == ["older", "newer", "working"])
        let frozen = FrozenOrder(groups)
        #expect(Metrics.leadingQuestion([newer, older], frozen: frozen)?.sessionID == "older")

        let released = [newer, working]
        #expect(Metrics.leadingQuestion(released, frozen: frozen) == nil)
        #expect(Metrics.groups(released, frozen: frozen).flatMap(\.sessions).map(\.id) == ["newer", "working"])
        #expect(Metrics.leadingQuestion(released)?.sessionID == "newer")
        #expect(Metrics.leadingQuestion([]) == nil)
    }

    @Test func conciseProseKeepsMeaningWithoutMarkdownPunctuation() throws {
        var session = AgentSession(id: "turn", at: at(1))
        session.apply("UserPromptSubmit", ["prompt": "Check the layout"], at: at(2))
        session.apply("Stop", ["last_assistant_message": "**Finished** checking the `Bellhop` fixtures."], at: at(3))
        let readout = try #require(SessionReadout.make([session], now: at(4), home: "/").first)
        let activity = RowText.sessionActivity(session, readout: readout, detail: .standard)
        #expect(activity?.text == "Finished checking the Bellhop fixtures.")
        #expect(activity?.style == .normal)
        #expect(SessionReadout.plainActivity("Keep swift_* and the unmatched *") == "Keep swift_* and the unmatched *")
    }

    private func pending(_ id: String, since date: Date) -> AgentSession {
        var session = AgentSession(id: id, at: at(1))
        session.apply("PreToolUse", ["tool_name": "AskUserQuestion",
                                     "tool_input": ["questions": [["question": "Which Bellhop fixture should I use?"]]]],
                      at: date)
        return session
    }
}
