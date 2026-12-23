import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

// The first-run guide's model: copy, rows, footers, the launch policy, detection and the links.
// Everything here is pure; detection runs in a temp home through closures.

private let full = HookState.counted(13, of: 13)
private let none = HookState.counted(0, of: 13)

private func inputs(claude: HookState = none, codex: HookState = .notInstalled, agy: HookState = .notInstalled,
                    running: [AgentID: HookCommand] = [:], failure: ConnectFailure? = nil,
                    found: Set<AgentID> = [.claude, .codex, .agy], done: Bool = false,
                    codexPath: String = SetupInputs.defaultCodexPath, received: Set<AgentID> = [],
                    login: SetupLogin? = nil) -> SetupInputs {
    var claude = claude
    claude.connectFailure = failure
    return SetupInputs(hooks: [.claude: claude, .codex: codex, .agy: agy], running: running,
                found: found, setupDone: done, codexPath: codexPath, received: received, login: login)
}

private func guide(_ i: SetupInputs) -> SetupGuide { SetupGuide(i) }

// MARK: - Lead

@Suite struct SetupLeadTests {
    private func lead(_ i: SetupInputs) -> String { guide(i).leadText }

    @Test(arguments: [
        // Claude Code and Codex connected, Codex needs a restart
        (full, HookState.needsReload, "Start a new session, or restart Codex."),
        (full, .installed, "Start a new session to see it here."),
        (full, .trustUnknown, "Start a new claude session to see it here."),
        (full, .notInstalled, "Start a new claude session to see it here."),
        (none, .needsReload, "Restart Codex to see its sessions here."),
        (none, .installed, "Start a new Codex session to see it here."),
    ])
    func connectedLeads(claude: HookState, codex: HookState, expected: String) {
        #expect(lead(inputs(claude: claude, codex: codex)) == expected)
    }

    @Test(arguments: [
        (HookState.installed, "Start a new session to see it here."),
        (.needsReload, "Start a new session, or restart Codex."),
    ])
    func theSpokenLeadAnnouncesAnAdditionalConnection(codex: HookState, instruction: String) {
        let two = guide(inputs(claude: full, codex: codex))
        let three = guide(inputs(claude: full, codex: codex, agy: .installed))
        let refreshed = guide(inputs(claude: full, codex: codex, agy: .installed, received: [.agy]))

        #expect(two.leadText == instruction && three.leadText == instruction)
        #expect(two.accessibleLeadText == "2 agents connected. \(instruction)")
        #expect(three.accessibleLeadText == "3 agents connected. \(instruction)")
        #expect(refreshed.rows != three.rows && refreshed.accessibleLeadText == three.accessibleLeadText)
    }

    @Test func theSpokenLeadKeepsItsWordingWithoutConnections() {
        let idle = guide(inputs())
        #expect(idle.accessibleLeadText == idle.leadText)
    }

    @Test(arguments: [
        (HookState.Condition.partial, true),
        (.untrusted, true),
        (.trustUnknown, true),
        (.failed(.read), true),
        (.failed(.update), true),
        (.nameTaken, true),
        (.installed, false),
        (.needsReload, false),
        (.notInstalled, false),
        (.unknown, false),
    ])
    func onlyARowWithSomethingToFixIsAProblem(condition: HookState.Condition, problem: Bool) throws {
        let row = try #require(guide(inputs(codex: HookState(condition: condition))).rows.first { $0.agent == .codex })
        #expect(row.isProblem == problem)
        #expect(!row.isConnecting)
    }

    @Test func voiceOverNamesTheRowACommandEndedOnAndForgetsItWhenTheRowChanges() {
        var connecting = inputs()
        connecting.running = [.agy: .installing]
        var voice = SetupVoiceOver(guide(connecting))
        let failed = guide(inputs(agy: .nameTaken))
        voice.show(failed)
        #expect(voice.moves == 1)
        #expect(voice.text == "Antigravity CLI: Another hook is already named bellhop. \(failed.accessibleLeadText)")
        voice.show(failed)
        #expect(voice.moves == 1, "the same guide again")
        let cleared = guide(inputs(agy: .notInstalled))
        voice.show(cleared)
        #expect(voice.moves == 1 && voice.text == cleared.accessibleLeadText)
    }

    @Test func voiceOverDoesNotNameARowNoCommandWasRunningOn() {
        var voice = SetupVoiceOver(guide(inputs()))
        let failed = guide(inputs(agy: .nameTaken))
        voice.show(failed)
        #expect(voice.moves == 0 && voice.text == failed.accessibleLeadText)
    }

    @Test func voiceOverStaysPutWhileStatusReadsSettleTheLead() {
        let checking = guide(inputs(codex: .unknown))
        var voice = SetupVoiceOver(checking)
        let settled = guide(inputs())
        #expect(settled.accessibleLeadText != checking.accessibleLeadText)
        voice.show(settled)
        #expect(voice.moves == 0 && voice.text == settled.accessibleLeadText)
    }

    @Test func voiceOverStaysPutWhenAReadFailsAndRecovers() {
        let settled = guide(inputs(done: true))
        let unverified = guide(inputs(agy: .readFailed, done: true))
        #expect(unverified.accessibleLeadText == "Couldn’t verify agent connections.")
        var voice = SetupVoiceOver(settled)
        voice.show(unverified)
        #expect(voice.moves == 0 && voice.text == unverified.accessibleLeadText)
        voice.show(settled)
        #expect(voice.moves == 0 && voice.text == settled.accessibleLeadText)
    }

    @Test func voiceOverStaysPutWhenADisconnectRewordsTheLead() {
        let connected = guide(inputs(claude: full))
        let removing = guide(inputs(claude: full, running: [.claude: .removing]))
        #expect(removing.accessibleLeadText != connected.accessibleLeadText)
        var voice = SetupVoiceOver(connected)
        voice.show(removing)
        #expect(voice.moves == 0 && voice.text == removing.accessibleLeadText)
    }

    @Test(arguments: [
        (full, 1),
        (.updateFailed, 1),
        // Neither connected nor something to fix: the button is simply back.
        (none, 0),
    ])
    func voiceOverMovesWhenAConnectionEndsInSuccessOrAProblem(ended: HookState, moves: Int) {
        var voice = SetupVoiceOver(guide(inputs(running: [.claude: .installing])))
        voice.show(guide(inputs(claude: ended)))
        #expect(voice.moves == moves)
    }

    @Test(arguments: [
        (full, HookState.notInstalled, HookState.notInstalled, "Start a new claude session to see it here."),
        (none, .notInstalled, .installed, "Start a new agy session to see it here."),
        (none, .installed, .notInstalled, "Start a new Codex session to see it here."),
        (none, .needsReload, .notInstalled, "Restart Codex to see its sessions here."),
    ])
    func theSpokenLeadAnnouncesTheFirstConnection(claude: HookState, codex: HookState,
                                                 agy: HookState, instruction: String) {
        let one = guide(inputs(claude: claude, codex: codex, agy: agy))
        #expect(one.leadText == instruction)
        #expect(one.accessibleLeadText == "Connected. \(instruction)")
    }

    @Test func theConnectedLeadsDrawClaudeInTheMonoFace() {
        let pieces = guide(inputs(claude: full)).lead
        #expect(pieces.filter(\.mono).map(\.text) == ["claude"])
        #expect(guide(inputs(codex: .installed)).lead.allSatisfy { !$0.mono })
    }

    @Test func theAntigravityLeadNamesTheCommandAndKeepsCodexRestartVisible() {
        let agyOnly = guide(inputs(agy: .installed))
        #expect(agyOnly.leadText == "Start a new agy session to see it here.")
        #expect(agyOnly.lead.filter(\.mono).map(\.text) == ["agy"])
        #expect(lead(inputs(claude: full, codex: .needsReload, agy: .installed)) == "Start a new session, or restart Codex.")
    }

    @Test func aStatusNotReadYetSaysItIsChecking() {
        #expect(lead(inputs(claude: .unknown, codex: .unknown)) == "Checking agent connections…")
        #expect(lead(inputs(claude: none, codex: .unknown)) == "Checking agent connections…")
        #expect(lead(inputs(claude: .unknown, codex: .notInstalled)) == "Checking agent connections…")
        #expect(lead(inputs(agy: .unknown)) == "Checking agent connections…")
    }

    @Test func aConnectedAgentBeatsAnUnreadOne() {
        #expect(lead(inputs(claude: full, codex: .unknown)) == "Start a new claude session to see it here.")
    }

    @Test func theCardThatReturnsSaysNothingIsConnected() {
        #expect(lead(inputs(done: true)) == "No agent is connected. Connect one to see its sessions here.")
    }

    @Test func connectingOneAgentPreservesAnUnreadStatusForAnother() {
        let otherIsConnecting = inputs(agy: .readFailed, running: [.codex: .installing], done: true)
        #expect(lead(otherIsConnecting) == "Couldn’t verify agent connections.")
        #expect(guide(otherIsConnecting).link.action == .openTroubleshooting)

        let unreadAgentIsConnecting = inputs(agy: .readFailed, running: [.agy: .installing], done: true)
        #expect(lead(unreadAgentIsConnecting) == "No agent is connected. Connect one to see its sessions here.")
        #expect(guide(unreadAgentIsConnecting).link.action == .openDetails)
    }

    @Test(arguments: [
        ([AgentID.claude, .codex], "Connect the agents you use on this Mac."),
        ([AgentID.claude], "Found Claude Code on this Mac."),
        ([AgentID.codex], "Found Codex on this Mac."),
        ([AgentID.agy], "Found Antigravity CLI on this Mac."),
        ([AgentID.claude, .codex, .agy], "Connect the agents you use on this Mac."),
        ([], "Install an agent, then connect it here."),
    ])
    func detectionLeads(found: [AgentID], expected: String) {
        #expect(lead(inputs(found: Set(found))) == expected)
    }

    @Test func aPartialClaudeInstallIsRepairNotConnected() {
        #expect(lead(inputs(claude: .counted(9, of: 13))) == "Connect the agents you use on this Mac.")
    }

    @Test(arguments: [HookState.untrusted, .trustUnknown, .readFailed])
    func codexThatIsUntrustedUnconfirmedOrBrokenNeverProducesAConnectedLead(state: HookState) {
        #expect(lead(inputs(codex: state)) == "Connect the agents you use on this Mac.")
        #expect(lead(inputs(claude: .updateFailed, codex: state)) == "Connect the agents you use on this Mac.")
    }

    @Test func aFailedClaudeIsNotConnectedEither() {
        #expect(lead(inputs(claude: .updateFailed)) == "Connect the agents you use on this Mac.")
        #expect(lead(inputs(claude: .readFailed)) == "Connect the agents you use on this Mac.")
    }
}

// MARK: - Header and state

@Suite struct SetupHeaderAndStateTests {
    @Test func theHeaderWelcomesUntilSetupIsDone() {
        #expect(guide(inputs(done: false)).header == "Welcome to Bellhop")
        #expect(guide(inputs(done: true)).header == nil)
    }

    @Test func theFiveStatesOfTheBrief() {
        #expect(guide(inputs()).state == .notConnected)
        #expect(guide(inputs(running: [.claude: .installing])).state == .connecting)
        #expect(guide(inputs(claude: full)).state == .connectedWaiting)
        #expect(guide(inputs(codex: .needsReload)).state == .connectedWaiting)
        #expect(guide(inputs(claude: .updateFailed)).state == .failed)
        #expect(guide(inputs(claude: full, codex: .untrusted)).state == .failed)
        #expect(guide(inputs(codex: .trustUnknown)).state == .failed, "Connected is proven: unconfirmed trust is a failure")
        #expect(guide(inputs(codex: .readFailed)).state == .failed)
    }

    @Test func aRunningCommandMakesTheCardConnectingWhateverElseIsTrue() {
        #expect(guide(inputs(claude: .updateFailed, running: [.claude: .installing])).state == .connecting)
        #expect(guide(inputs(claude: full, running: [.codex: .installing])).state == .connecting)
    }

    @Test func theGuideHasThreeCompactRowsAndFourWithOpenAtLogin() {
        let g = guide(inputs())
        #expect(g.rows.map(\.agent) == [.claude, .codex, .agy])
        #expect(g.login == nil)
        #expect(g.height == 196)
        #expect(guide(inputs(claude: full, login: SetupLogin(on: true))).height == 244)
        #expect(guide(inputs(login: SetupLogin(on: true))).height == 196, "nothing connected: no login row")
        #expect(g.height == SetupLayout.lead + 3 * SetupLayout.row + SetupLayout.footer)
        #expect((SetupLayout.lead, SetupLayout.row, SetupLayout.footer) == (28, 48, 24))
    }
}

// MARK: - Rows

@Suite struct SetupRowTests {
    private func row(_ agent: AgentID, _ i: SetupInputs) -> SetupRow {
        guide(i).rows.first { $0.agent == agent }!
    }

    // Claude Code

    @Test func claudeNotConnectedAndFoundOffersTheWhiteConnect() {
        let r = row(.claude, inputs())
        #expect(r.status == "Adds Bellhop’s hooks to ~/.claude/settings.json")
        #expect(r.control == .button(.connect, .primary, live: true))
        #expect(r.dot == nil && r.level == .tertiary)
        #expect(r.action == .connect(.claude))
    }

    @Test func anUndetectedAgentStillHasAConnectButton() {
        for agent in SetupGuide.roster().map(\.id) {
            let r = row(agent, inputs(found: []))
            #expect(r.status == "Not found on this Mac")
            #expect(r.control == .button(.connect, .group, live: true), "detection is a hint, never a gate")
            #expect(r.action == .connect(agent))
        }
    }

    @Test func claudeWithAllEventsIsConnectedWithNoHue() {
        let r = row(.claude, inputs(claude: full))
        #expect(r.status == "Waiting for the first event…")
        #expect(r.control == .connected)
        #expect(r.dot == nil && r.level == .tertiary)
        #expect(r.action == nil)
    }

    @Test func aConnectedRowSaysReceivingOnceAnEventCame() {
        #expect(row(.claude, inputs(claude: full, received: [.claude])).status == "Receiving events")
        #expect(row(.claude, inputs(claude: full, received: [.codex])).status == "Waiting for the first event…")
        #expect(row(.codex, inputs(codex: .installed, received: [.codex])).status == "Receiving events")
        #expect(row(.codex, inputs(codex: .needsReload, received: [.codex])).status == "Restart Codex to load the hooks")
    }

    @Test func claudeWithSomeEventsOffersRepairWithAnAmberDot() {
        let r = row(.claude, inputs(claude: .counted(9, of: 13)))
        #expect(r.status == "Some hooks are missing")
        #expect(r.control == .button(.repair, .group, live: true))
        #expect(r.dot == .amber && r.level == .secondary)
    }

    @Test(arguments: [(HookState.Failure.update, "Couldn’t update ~/.claude/settings.json"),
                      (HookState.Failure.read, "Couldn’t read ~/.claude/settings.json")])
    func claudeThatFailedOffersTryAgainWithARedDot(kind: HookState.Failure, status: String) {
        let r = row(.claude, inputs(claude: HookState(condition: .failed(kind))))
        #expect(r.status == status)
        #expect(r.control == .button(.tryAgain, .primary, live: true))
        #expect(r.dot == .red && r.level == .secondary)
    }

    @Test func claudeNotReadYetIsChecking() {
        let r = row(.claude, inputs(claude: .unknown))
        #expect(r.status == "Checking…")
        #expect(r.control == .none)
        #expect(r.action == nil)
    }

    // Codex

    @Test func codexNotInstalledSaysWhatConnectDoes() {
        let r = row(.codex, inputs())
        #expect(r.status == "Adds Bellhop’s hooks to ~/.codex/hooks.json and has Codex trust them")
        #expect(r.control == .button(.connect, .primary, live: true))
    }

    @Test(arguments: [
        (HookState.installed, "Waiting for the first event…", StatusDot?.none),
        (.needsReload, "Restart Codex to load the hooks", .amber),
    ])
    func codexThatIsInstalledAndTrustedIsConnected(state: HookState, status: String, dot: StatusDot?) {
        let r = row(.codex, inputs(codex: state))
        #expect(r.status == status)
        #expect(r.control == .connected)
        #expect(r.dot == dot)
        #expect(r.level == (dot == nil ? .tertiary : .secondary))
    }

    @Test(arguments: [
        (HookState.untrusted, "Codex hasn’t trusted the hooks yet", StatusDot.amber),
        (.trustUnknown, "Couldn’t confirm Codex trusts the hooks", .amber),
        (.readFailed, "Couldn’t read or write ~/.codex/hooks.json", .red),
    ])
    func codexThatIsUntrustedUnconfirmedOrBrokenOffersTryAgain(state: HookState, status: String, dot: StatusDot) {
        let r = row(.codex, inputs(codex: state))
        #expect(r.status == status)
        #expect(r.control == .button(.tryAgain, .primary, live: true))
        #expect(r.dot == dot)
    }

    @Test func codexNotReadYetIsChecking() {
        #expect(row(.codex, inputs(codex: .unknown)).status == "Checking…")
    }

    @Test func theCodexPathShownFollowsCodexHome() {
        let path = "~/work/codex-home/hooks.json"
        #expect(row(.codex, inputs(codexPath: path)).status.contains(path))
        #expect(row(.codex, inputs(codex: .readFailed, codexPath: path)).status.contains(path))
    }

    // Commands in flight

    @Test(arguments: SetupGuide.roster().map(\.id))
    func aRunningInstallDimsTheButtonAndLeavesNoLiveControl(agent: AgentID) {
        let r = row(agent, inputs(running: [agent: .installing]))
        #expect(r.status == "Connecting…")
        #expect(r.control == .button(.connect, .primary, live: false))
        #expect(r.action == nil, "a running command is not a target, so a second Connect starts nothing")
        // The other agent's row is untouched.
        let other = SetupGuide.roster().map(\.id).first { $0 != agent }!
        #expect(row(other, inputs(running: [agent: .installing])).action == .connect(other))
    }

    @Test func aRunningRemoveHasNoControlAtAll() {
        let r = row(.claude, inputs(claude: full, running: [.claude: .removing]))
        #expect(r.status == "Disconnecting…")
        #expect(r.control == .none)
        #expect(r.action == nil)
    }

    @Test func aRunningCommandWinsOverAFailedStatus() {
        let r = row(.claude, inputs(claude: .updateFailed, running: [.claude: .installing]))
        #expect(r.status == "Connecting…")
        #expect(r.dot == nil)
    }

    // Words for the controls

    @Test func theButtonsSpeakTheirAgentToVoiceOver() {
        #expect(row(.claude, inputs()).controlLabel == "Connect Claude Code")
        #expect(row(.codex, inputs(codex: .untrusted)).controlLabel == "Try again, Codex")
        #expect(row(.claude, inputs(claude: .counted(9, of: 13))).controlLabel == "Repair Claude Code")
        #expect(row(.claude, inputs(claude: full)).controlLabel == nil)
        #expect(row(.agy, inputs()).controlLabel == "Connect Antigravity CLI")
        #expect(row(.agy, inputs(agy: .readFailed)).controlLabel == "Try again, Antigravity CLI")
        #expect(row(.agy, inputs(agy: .partial)).controlLabel == "Repair Antigravity CLI")
    }

    @Test func aLiveButtonIsEnabledAndInTheAccessibilityTree() {
        #expect(row(.claude, inputs()).buttonAccess
                == SetupButtonAccess(label: "Connect Claude Code", live: true, connecting: false))
        let access = row(.codex, inputs(codex: .untrusted)).buttonAccess
        #expect(access?.label == "Try again, Codex" && access?.enabled == true && access?.hidden == false)
        #expect(row(.claude, inputs(claude: full)).buttonAccess == nil)
    }

    @Test(arguments: [(AgentID.claude, "Claude Code"), (.codex, "Codex"), (.agy, "Antigravity CLI")])
    func aConnectingButtonStaysInTheTreeDisabledAndSaysSo(agent: AgentID, name: String) {
        let connecting = row(agent, inputs(running: [agent: .installing]))
        #expect(connecting.controlLabel == "Connecting \(name)")
        #expect(connecting.buttonAccess?.label == "Connecting \(name)")
        #expect(connecting.buttonAccess?.enabled == false)
        #expect(connecting.buttonAccess?.hidden == false)
        #expect(connecting.action == nil)
    }

    @Test func aButtonThatIsNotLiveForAnotherReasonIsHidden() {
        let access = SetupButtonAccess(label: "Connect Codex", live: false, connecting: false)
        #expect(!access.enabled && access.hidden)
    }

    @Test func theLiveTargetsAreTheLiveButtonsTopToBottom() {
        let all: [IslandTarget] = [.setup(.connect(.claude)), .setup(.connect(.codex)), .setup(.connect(.agy))]
        #expect(guide(inputs()).liveTargets == all)
        #expect(guide(inputs(claude: full)).liveTargets == Array(all.dropFirst()))
        #expect(guide(inputs(running: [.claude: .installing])).liveTargets == Array(all.dropFirst()))
        #expect(guide(inputs(claude: full, codex: .installed, agy: .installed)).liveTargets.isEmpty)
        #expect(guide(inputs(claude: full, codex: .installed, agy: .installed,
                             login: SetupLogin(on: true))).liveTargets == [.setup(.toggleLogin)])
        #expect(guide(inputs(login: SetupLogin(on: true))).liveTargets == all)
    }

    @Test func theGuideUsesTheAvailableDriversInRegistryOrder() {
        let unknown = AgentID(rawValue: "unknown")
        var i = inputs(claude: full, codex: .notInstalled, agy: .notInstalled, login: SetupLogin(on: false))
        i.agents = SetupGuide.roster(in: [.agy, .codex, .claude]) { $0 != .claude }
        i.hooks[unknown] = .installed
        i.found = [.claude, unknown]
        i.running = [.claude: .removing, unknown: .installing]
        let g = guide(i)
        #expect(g.rows.map(\.agent) == [.agy, .codex])
        #expect(g.rows.map(\.name) == ["Antigravity CLI", "Codex"])
        #expect(g.rows.allSatisfy { $0.control == .button(.connect, .group, live: true) })
        #expect(g.liveTargets == [.setup(.connect(.agy)), .setup(.connect(.codex))])
        #expect(g.state == .notConnected && g.login == nil)
        #expect(g.leadText == "Install an agent, then connect it here.")
    }

}

// MARK: - Open at Login

@Suite struct SetupLoginTests {
    private func login(_ l: SetupLogin, claude: HookState = full) -> SetupLoginRow? {
        guide(inputs(claude: claude, login: l)).login
    }

    @Test func theRowShowsOnceAnAgentIsConnected() {
        #expect(login(SetupLogin(on: true), claude: none) == nil)
        #expect(login(SetupLogin(on: true), claude: .counted(9, of: 13)) == nil, "a partial install is not connected")
        #expect(login(SetupLogin(on: true)) != nil)
        #expect(guide(inputs(codex: .installed, login: SetupLogin(on: true))).login != nil)
        #expect(guide(inputs(codex: .trustUnknown, login: SetupLogin(on: true))).login == nil)
    }

    @Test func onAndOffSayWhatHappensAfterARestart() {
        #expect(login(SetupLogin(on: true)) == SetupLoginRow(on: true, status: "Bellhop opens when you log in", dot: nil))
        #expect(login(SetupLogin(on: false)) == SetupLoginRow(on: false, status: "Bellhop won’t open after a restart", dot: nil))
    }

    @Test func aFailureShowsInTheRowWithARedDot() {
        let row = login(SetupLogin(on: false, error: "Couldn’t add Bellhop to Login Items"))
        #expect(row?.status == "Couldn’t add Bellhop to Login Items")
        #expect(row?.dot == .red && row?.on == false)
    }

    @Test func aGuideWithNoLoginInputLeavesTheRowOut() {
        #expect(guide(inputs(claude: full)).login == nil)
    }
}

// MARK: - Footer

@Suite struct SetupFooterTests {
    private let failed = HookState.updateFailed

    @Test func theBackupLineIsTheDefault() {
        let g = guide(inputs())
        #expect(g.footer == "Bellhop saves a backup first and changes nothing else.")
        #expect(g.link == SetupLink(label: "Details", action: .openDetails))
        #expect(!g.footerIsProblem)
    }

    @Test func aConnectedAgentChangesTheFooterToTheRestartNote() {
        for i in [inputs(claude: full), inputs(codex: .installed), inputs(codex: .needsReload)] {
            let g = guide(i)
            #expect(g.footer == "Sessions that were already open won’t show until you restart them.")
            #expect(g.link.action == .openDetails)
            #expect(!g.footerIsProblem)
        }
    }

    @Test(arguments: [
        (ConnectFailure.invalidFile, "The file isn’t valid JSON, so Bellhop left it untouched. Fix it, then try again."),
        (ConnectFailure.notWritable, "Bellhop couldn’t write the file. Check its permissions, then try again."),
        (ConnectFailure.other, "Try again. If it keeps failing, see"),
    ])
    func aClaudeFailureSaysWhatToTry(failure: ConnectFailure, text: String) {
        let g = guide(inputs(claude: failed, failure: failure))
        #expect(g.footer == text)
        #expect(g.link == SetupLink(label: "Troubleshooting", action: .openTroubleshooting))
        #expect(g.footerIsProblem)
    }

    @Test func aFailureWithNoWordsFromTheInstallerFallsBackToTheGeneralLine() {
        #expect(guide(inputs(claude: failed, failure: nil)).footer == "Try again. If it keeps failing, see")
    }

    @Test func codexErrorAndUntrustedHaveTheirOwnLines() {
        let error = guide(inputs(codex: .readFailed))
        #expect(error.footer == "Check that hooks.json is readable, writable and valid JSON.")
        #expect(error.link.action == .openTroubleshooting && error.footerIsProblem)
        let untrusted = guide(inputs(codex: .untrusted))
        #expect(untrusted.footer == "Try again. If it stays untrusted, see")
        #expect(untrusted.link.action == .openTroubleshooting && untrusted.footerIsProblem)
    }

    @Test func codexTrustThatCouldNotBeConfirmedSaysSoAndLinksTroubleshooting() {
        let g = guide(inputs(claude: full, codex: .trustUnknown))
        #expect(g.footer == "Bellhop couldn’t reach Codex to confirm trust. Try again, or see")
        #expect(g.link.action == .openTroubleshooting && g.footerIsProblem)
        #expect(!guide(inputs(codex: .trustUnknown, running: [.codex: .installing])).footerIsProblem)
    }

    @Test func aClaudeFailureWinsTheFooterOverAConnectedCodex() {
        let g = guide(inputs(claude: failed, codex: .installed, failure: .invalidFile))
        #expect(g.footer.hasPrefix("The file isn’t valid JSON"))
        #expect(g.footerIsProblem)
    }

    @Test func aFailureBeatsAConnectedAgentsNote() {
        #expect(guide(inputs(claude: full, codex: .untrusted)).footerIsProblem)
    }

    @Test func aRetryInFlightDoesNotShowTheOldFailure() {
        let g = guide(inputs(claude: failed, running: [.claude: .installing], failure: .invalidFile))
        #expect(!g.footerIsProblem)
        #expect(g.footer == "Bellhop saves a backup first and changes nothing else.")
        let codex = guide(inputs(codex: .untrusted, running: [.codex: .installing]))
        #expect(!codex.footerIsProblem)
    }
}

// MARK: - Failures

@Suite struct ConnectFailureTests {
    @Test func theInstallersWordsDecideTheKind() {
        #expect(ConnectFailure(output: "Could not parse /Users/x/.claude/settings.json; not touching it.") == .invalidFile)
        #expect(ConnectFailure(output: "Could not write /Users/x/.claude/settings.json: Permission denied") == .notWritable)
        #expect(ConnectFailure(output: "Could not parse x\nCould not write y") == .invalidFile)
        #expect(ConnectFailure(output: "Could not back up /Users/x/.claude/settings.json; not touching it.") == .notWritable)
    }

    @Test(arguments: ["", "  \n", "Bellhop hooks: 0/13 events installed", "dyld: Library not loaded", "Killed: 9"])
    func emptyOutputAndACrashAreOther(output: String) {
        #expect(ConnectFailure(output: output) == .other)
    }
}

// MARK: - Copy rules

@Suite struct SetupCopyTests {
    /// Every state the card can be in: both agents by every state, found and not, done and not.
    private static var everyGuide: [SetupGuide] {
        let claudes: [HookState] = [.unknown, none, full, .counted(9, of: 13),
                                           .updateFailed, HookState(condition: .failed(.read), lastCount: 13)]
        let codexes: [HookState] = [.unknown, .notInstalled, .installed, .needsReload, .trustUnknown, .untrusted, .readFailed]
        var guides: [SetupGuide] = []
        for claude in claudes {
            for codex in codexes {
                for found in [Set<AgentID>(), [.claude], [.codex], [.claude, .codex]] {
                    for done in [false, true] {
                        for failure in [ConnectFailure?.none, .invalidFile, .notWritable, .other] {
                            guides.append(guide(inputs(claude: claude, codex: codex, failure: failure, found: found, done: done)))
                            guides.append(guide(inputs(claude: claude, codex: codex, failure: failure, found: found, done: done,
                                                       received: [.claude, .codex],
                                                       login: SetupLogin(on: false, error: "Couldn’t add Bellhop to Login Items"))))
                        }
                    }
                }
            }
        }
        let agyStates: [HookState] = [.unknown, .notInstalled, .installed, .partial, .readFailed, .updateFailed,
                                      HookState(condition: .nameTaken)]
        let foundWithAgy: [Set<AgentID>] = [[.agy], [.claude, .codex, .agy]]
        for agy in agyStates {
            for codex in codexes {
                for found in foundWithAgy {
                    guides.append(guide(inputs(codex: codex, agy: agy, found: found)))
                }
            }
        }
        for command in [HookCommand.installing, .removing] {
            for agent in SetupGuide.roster().map(\.id) { guides.append(guide(inputs(running: [agent: command]))) }
        }
        return guides
    }

    @Test func noLeadOrFooterSaysHooksExceptTheNamedOnes() {
        // The brief's wording rule: "Connect", not "hooks". The file name `hooks.json` is not the word.
        for g in Self.everyGuide {
            #expect(!g.leadText.lowercased().contains("hook"), "lead: \(g.leadText)")
            let footer = g.footer.lowercased()
            if footer.contains("hook") {
                #expect(["check that hooks.json is readable, writable and valid json.",
                         "bellhop left the other hook untouched. see"].contains(footer), "footer: \(g.footer)")
            }
        }
    }

    @Test func theRowStatusesThatSayHooksAreTheListedOnes() {
        let allowed: Set<String> = [
            "Adds Bellhop’s hooks to ~/.claude/settings.json",
            "Adds Bellhop’s hooks to ~/.codex/hooks.json and has Codex trust them",
            "Some hooks are missing",
            "Restart Codex to load the hooks",
            "Codex hasn’t trusted the hooks yet",
            "Couldn’t confirm Codex trusts the hooks",
            "Couldn’t read or write ~/.codex/hooks.json",
            "Adds the “bellhop” hook to ~/.gemini/config/hooks.json",
            "The “bellhop” hook needs repair",
            "Couldn’t read or write ~/.gemini/config/hooks.json",
            "Another hook is already named bellhop",
        ]
        let said = Set(Self.everyGuide.flatMap(\.rows).map(\.status).filter { $0.lowercased().contains("hook") })
        #expect(said == allowed)
    }

    @Test func everyLeadMeasuresAtMost520PointsAt13() {
        let plain = NSFont.systemFont(ofSize: 13)
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for g in Self.everyGuide {
            let width = g.lead.reduce(CGFloat(0)) {
                $0 + NSAttributedString(string: $1.text, attributes: [.font: $1.mono ? mono : plain]).size().width
            }
            #expect(width <= 520, "\(g.leadText) is \(width) pt")
        }
    }

    @Test func everyFooterWithItsLinkMeasuresAtMost520PointsAt11() {
        let font = NSFont.systemFont(ofSize: 11)
        // 6 pt between the text and the link, then 2 pt of padding, the 8 pt arrow and its 3 pt gap.
        for g in Self.everyGuide {
            let text = NSAttributedString(string: g.footer, attributes: [.font: font]).size().width
            let link = NSAttributedString(string: g.link.label, attributes: [.font: font]).size().width
            #expect(text + 6 + 2 + link + 3 + 8 <= 520, "\(g.footer) \(g.link.label)")
        }
    }

    @Test(arguments: [AgentID.codex, .agy])
    func theDefaultHooksFileFailureFitsBesideTryAgain(agent: AgentID) throws {
        let g = guide(inputs(codex: .readFailed, agy: .readFailed))
        let r = try #require(g.rows.first { $0.agent == agent })
        let status = NSAttributedString(string: r.status, attributes: [.font: NSFont.systemFont(ofSize: 11)])
        let retry = NSAttributedString(string: SetupButtonKind.tryAgain.label,
                                      attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        // Tile and its gap, the status dot and its gap, the spacer, and the button's horizontal padding.
        let occupied = SettingsGrid.tileEdge + 6 + 6 + status.size().width + 12 + retry.size().width + 24
        #expect(occupied <= Metrics.expandedWidth - SettingsGrid.marginEdge, "\(r.status) beside Try Again")
    }

    @Test func noGuideCarriesAHueOnAControlOrTheChrome() {
        // Hue only on the amber and red dots: nothing else in the model can ask for colour.
        for g in Self.everyGuide {
            for row in g.rows {
                if let dot = row.dot { #expect(dot == .amber || dot == .red) }
                #expect((row.dot != nil) == (row.level == .secondary), "a status with a dot is secondary, the others tertiary")
            }
        }
    }
}

// MARK: - Policy

@Suite struct SetupPolicyTests {
    @Test(arguments: [
        // stored, hookPresent, hasSessions, expected
        (Bool?.none, false, false, false),
        (Bool?.none, true, false, true),
        (Bool?.none, false, true, true),
        (Bool?.none, true, true, true),
        (Bool?.some(false), true, true, false),
        (Bool?.some(true), false, false, true),
        (Bool?.some(false), false, false, false),
    ])
    func doneAtFirstLaunch(stored: Bool?, hook: Bool, sessions: Bool, expected: Bool) {
        #expect(SetupPolicy.doneAtFirstLaunch(stored: stored, hookPresent: hook, hasSessions: sessions) == expected)
    }

    @Test(arguments: [
        (false, false, true), (false, true, true), (true, false, true), (true, true, false),
    ])
    func showsGuide(done: Bool, hook: Bool, expected: Bool) {
        #expect(SetupPolicy.showsGuide(done: done, hookPresent: hook) == expected)
    }

    @Test func theGuideNeverShowsForSomeoneWhoIsDoneAndHasAHook() {
        #expect(!SetupPolicy.showsGuide(done: true, hookPresent: true))
    }

    @Test(arguments: [
        (false, false, false, true),
        (false, true, false, false),
        (false, false, true, false),
        (true, false, false, false),
        (true, true, true, false),
    ])
    func opensAtLaunch(done: Bool, hook: Bool, sessions: Bool, expected: Bool) {
        #expect(SetupPolicy.opensAtLaunch(done: done, hookPresent: hook, hasSessions: sessions) == expected)
    }

    @Test(arguments: [(false, true, true), (false, false, false), (true, true, false), (true, false, false)])
    func peeksFirstSession(done: Bool, collapsed: Bool, expected: Bool) {
        #expect(SetupPolicy.peeksFirstSession(done: done, collapsed: collapsed) == expected)
    }
}

// MARK: - Detection

@Suite struct AgentDetectionTests {
    /// A temp home; `files` are created under it. System bin directories are replaced by a list that
    /// names nothing real, so this Mac's own `claude` or `codex` never leaks in.
    private struct Home {
        let url: URL

        init(_ files: [String] = [], executables: [String] = []) throws {
            url = TestEnv.temporaryDirectory
                .appendingPathComponent("bellhop-detect-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for name in files + executables {
                let file = url.appendingPathComponent(name)
                if name.hasSuffix("/") {
                    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                    continue
                }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "x".write(to: file, atomically: true, encoding: .utf8)
            }
            for name in executables {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.appendingPathComponent(name).path)
            }
        }

        func found(environment: [String: String] = [:]) -> Set<AgentID> {
            AgentDetection.found(home: url, environment: environment, systemBinDirs: [url.appendingPathComponent("no-such-bin").path])
        }
    }

    @Test func anEmptyHomeFindsNothing() throws {
        #expect(try Home().found().isEmpty)
    }

    @Test func claudeIsFoundByItsHomeDirectoryAlone() throws {
        let home = try Home([".claude/"])
        #expect(home.found() == [.claude])
    }

    @Test func claudeIsFoundByAnExecutableInTheHomeBinAlone() throws {
        let home = try Home(executables: [".local/bin/claude"])
        #expect(home.found() == [.claude])
    }

    @Test func aClaudeFileThatIsNotExecutableDoesNotCount() throws {
        let home = try Home([".local/bin/claude"])
        #expect(home.found().isEmpty)
    }

    @Test func codexIsFoundByALocatedBinaryAlone() throws {
        let home = try Home(executables: [".local/bin/codex"])
        #expect(home.found() == [.codex])
    }

    @Test func codexIsFoundByItsHomeDirectoryAlone() throws {
        let home = try Home([".codex/"])
        #expect(home.found() == [.codex])
    }

    @Test func codexHomeFromTheEnvironmentCounts() throws {
        let home = try Home(["elsewhere/"])
        let custom = home.url.appendingPathComponent("elsewhere").path
        #expect(home.found(environment: ["CODEX_HOME": custom]) == [.codex])
        #expect(home.found(environment: ["CODEX_HOME": ""]).isEmpty)
    }

    @Test func onlyAnExecutableOrTheCLIDirectoryIdentifiesAntigravity() throws {
        #expect(try Home([".gemini/"]).found().isEmpty)
        #expect(try Home([".gemini/config/hooks.json"]).found().isEmpty)
        #expect(try Home([".local/bin/agy"]).found().isEmpty)
        #expect(try Home(executables: [".local/bin/agy"]).found() == [.agy])
        #expect(try Home([".gemini/antigravity-cli/"]).found() == [.agy])
    }

    @Test func bothAreFoundTogether() throws {
        let home = try Home([".claude/", ".codex/"])
        #expect(home.found() == [.claude, .codex])
    }

    @Test func theClaudeDesktopAppDoesNotMakeClaudeCodeFound() throws {
        let home = try Home()
        // A desktop app, a Cursor extension and a VS Code extension all exist: none is the CLI.
        let present: Set<String> = ["/Applications/Claude.app", "/Applications/Claude.app/Contents/MacOS/Claude",
                                    home.url.appendingPathComponent(".vscode/extensions/anthropic.claude-code-1.0.0").path]
        let found = AgentDetection.found(home: home.url, environment: [:], systemBinDirs: [],
                                         fileExists: { present.contains($0) }, isExecutable: { present.contains($0) })
        #expect(found.isEmpty)
    }

    @Test func claudeNeedsTheNameClaudeInABinDirectory() throws {
        let home = try Home(executables: [".local/bin/claude-helper", ".local/bin/other"])
        #expect(home.found().isEmpty)
    }
}

// MARK: - Links and paths

@Suite struct SetupLinksTests {
    @Test func bothLinksAreHttpsGitHubWithTheirFragment() {
        for (url, fragment) in [(SetupLinks.details, "what-connect-changes"), (SetupLinks.troubleshooting, "nothing-showing")] {
            #expect(url.scheme == "https")
            #expect(url.host == "github.com")
            #expect(url.fragment == fragment)
            #expect(url.absoluteString.hasPrefix(AboutInfo.repositoryURL.absoluteString))
        }
    }

    @Test func theTwoLinksDiffer() {
        #expect(SetupLinks.details != SetupLinks.troubleshooting)
    }

    @Test func theFooterLinksOpenThoseConstants() {
        #expect(guide(inputs()).link.action == .openDetails)
        #expect(guide(inputs(codex: .readFailed)).link.action == .openTroubleshooting)
    }

    @Test func theHomeDirectoryIsWrittenAsATilde() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let defaultURL = CodexHooks.defaultHooksURL(environment: [:], home: home)
        #expect(SetupInputs.displayPath(defaultURL, home: home) == "~/.codex/hooks.json")
        let custom = CodexHooks.defaultHooksURL(environment: ["CODEX_HOME": "/Users/someone/work/codex"], home: home)
        #expect(SetupInputs.displayPath(custom, home: home) == "~/work/codex/hooks.json")
    }

    @Test func aPathOutsideTheHomeStaysAsItIs() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        let outside = CodexHooks.defaultHooksURL(environment: ["CODEX_HOME": "/opt/codex"], home: home)
        #expect(SetupInputs.displayPath(outside, home: home) == "/opt/codex/hooks.json")
        let sibling = CodexHooks.defaultHooksURL(environment: ["CODEX_HOME": "/Users/someone2/codex"], home: home)
        #expect(SetupInputs.displayPath(sibling, home: home) == "/Users/someone2/codex/hooks.json")
    }
}

// MARK: - Demo inputs

@Suite struct SetupDemoTests {
    @Test func everyDemoHasItsOwnFileAndShowsTheStateItsNameSays() {
        #expect(Set(SetupDemo.allCases.map(\.fileName)).count == SetupDemo.allCases.count)
        #expect(SetupDemo.allCases.allSatisfy { $0.fileName.hasPrefix("5-setup-") })
        let expected: [SetupDemo: SetupState] = [
            .notConnected: .notConnected, .notConnectedHover: .notConnected, .notConnectedNoHistory: .notConnected,
            .oneFound: .notConnected, .noneFound: .notConnected, .connecting: .connecting,
            .connected: .connectedWaiting, .connectedBoth: .connectedWaiting, .connectedCodexOnly: .connectedWaiting,
            .connectedLoginOff: .connectedWaiting, .connectedLoginError: .connectedWaiting, .codexTrustUnconfirmed: .failed,
            .failed: .failed, .failedUnwritable: .failed, .failedCodex: .failed, .repairAndCodexError: .failed,
            .returning: .notConnected, .returningReadFailure: .failed,
            .longCodexPath: .notConnected, .connectedAgyOnly: .connectedWaiting,
            .agyRepair: .notConnected, .agyNameConflict: .failed,
        ]
        for demo in SetupDemo.allCases where demo != .checking {
            #expect(SetupGuide(demo.inputs).state == expected[demo], "\(demo)")
        }
    }

    @Test func theReturningCardHasNoWelcome() {
        #expect(SetupGuide(SetupDemo.returning.inputs).header == nil)
        #expect(SetupGuide(SetupDemo.notConnected.inputs).header == "Welcome to Bellhop")
    }

    @Test func theConnectedDemosKeepTheirOnlyHueToOneAmberDot() {
        let both = SetupGuide(SetupDemo.connectedBoth.inputs)
        #expect(both.rows.compactMap(\.dot) == [.amber])
        #expect(SetupGuide(SetupDemo.connected.inputs).rows.compactMap(\.dot).isEmpty)
        #expect(SetupGuide(SetupDemo.connecting.inputs).rows.compactMap(\.dot).isEmpty)
        #expect(SetupGuide(SetupDemo.failed.inputs).rows.compactMap(\.dot) == [.red])
        #expect(SetupGuide(SetupDemo.connectedLoginError.inputs).login?.dot == .red)
        #expect(SetupGuide(SetupDemo.connectedLoginOff.inputs).login?.on == false)
        #expect(SetupGuide(SetupDemo.notConnected.inputs).login == nil)
    }

    @Test func theNoHistoryDemosAreTheOnesWithoutHistory() {
        #expect(!SetupDemo.noneFound.hasHistory && !SetupDemo.notConnectedNoHistory.hasHistory)
        #expect(SetupDemo.notConnected.hasHistory)
    }

    @Test func onlyTheHoverShotHasAHover() {
        #expect(SetupDemo.notConnectedHover.hover == .setup(.connect(.claude)))
        #expect(SetupDemo.allCases.filter { $0.hover != nil } == [.notConnectedHover])
    }
}

// MARK: - Presence and shared state values

@Suite struct HookPresenceTests {
    @Test func textHintsOnlyCoverClaudeAndCodex() {
        let hints = HookPresence(claude: true, codex: true)
        #expect(hints.contains(.claude) && hints.contains(.codex))
        #expect(!HookPresence().contains(.claude) && !HookPresence().contains(.codex))
        #expect(!hints.contains(.agy) && !hints.contains(AgentID(rawValue: "unknown")))
    }

    @Test func theFreeCheckReadsAMentionInAFile() throws {
        let dir = TestEnv.temporaryDirectory.appendingPathComponent("bellhop-mention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("settings.json")
        #expect(!Hooks.mentionsHook(at: file), "no file")
        try "{\"hooks\":{}}".write(to: file, atomically: true, encoding: .utf8)
        #expect(!Hooks.mentionsHook(at: file))
        try "{\"hooks\":\"'/x/bellhop-hook' event\"}".write(to: file, atomically: true, encoding: .utf8)
        #expect(Hooks.mentionsHook(at: file))
    }
}
