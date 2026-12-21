import Foundation
import Testing
@testable import Bellhop
@testable import BellhopSupport

// A descriptor added after these pages were written must show up on every settings page without the
// page being edited: live where it declares the feature and this build can drive it, dimmed with the
// right reason otherwise, and with nothing switched on for it either way. Two synthetic agents stand
// in for it. Neither is ever added to `AgentDescriptor.all`; each page is built over a roster that
// lists one after the shipped three. Nothing here reads a real home, the Keychain or the standard
// defaults, and every hook, install and launch is a recording fake.

private typealias Feature = AgentDescriptor.Feature

private let future = AgentID(rawValue: "future")

private func synthetic(timing: DecisionWire.Timing?, _ support: (Feature) -> AgentDescriptor.Support) -> AgentDescriptor {
    AgentDescriptor(id: future, name: "Future Agent", shortName: "Future", processModel: .ownProcess,
                    approvalTiming: timing,
                    support: Dictionary(uniqueKeysWithValues: Feature.allCases.map { ($0, support($0)) }))
}

/// Declares every feature, so each page either lists it live or says this build cannot drive it.
private let futureAll = synthetic(timing: DecisionWire.claude) { _ in .native }

/// Declares no feature, each with a reason of its own, so a page that shows another feature's reason fails.
private let futureNone = synthetic(timing: nil) { .unsupported(Variant.reason($0)) }

private enum Variant: CaseIterable {
    case all, none

    var descriptor: AgentDescriptor { self == .all ? futureAll : futureNone }
    var roster: [AgentDescriptor] { AgentDescriptor.all + [descriptor] }

    static func reason(_ feature: Feature) -> String { "no \(feature.rawValue)" }

    /// The line a page draws beside the agent for `feature`, or nil when the row is live. `built` says
    /// whether this build has something that drives the feature for it.
    func unavailable(_ feature: Feature, built: Bool = false) -> String? {
        switch self {
        case .all: built ? nil : AgentMenu.notBuilt
        case .none: AgentMenu.display(Self.reason(feature))
        }
    }
}

private func dimmed(_ reason: String) -> HookRowModel {
    HookRowModel(status: reason, dot: nil, level: .tertiary, switchOn: false, switchEnabled: false,
                 offersRepair: false, unavailable: true)
}

private let futureWords = HookWords(file: "hooks.json", installed: "Installed")

// MARK: - Fakes

private final class EffectLog {
    var list: [SettingsEffect] = []
    var hookRuns: [SettingsEffect] { list.filter { if case .runHook = $0 { true } else { false } } }
    var approvalChanges: [SettingsEffect] { list.filter { if case .setLocalApproval = $0 { true } else { false } } }
}

private final class FakeHookDriver: HookDriving {
    var state = HookState()
    var onChange: (() -> Void)?
    var onFinish: (() -> Void)?
    private(set) var runs: [HookCommand] = []

    func refresh(force: Bool) {}
    func run(_ command: HookCommand, onConfigured: @escaping () -> Void) { runs.append(command) }

    func settle(_ new: HookState) {
        state = new
        onChange?()
    }
}

private final class RecordingPlayer: SoundPreviewing {
    private(set) var previews: [SoundChoice] = []
    func preview(_ c: SoundChoice, as moment: SoundMoment) { previews.append(c) }
    func preview(file: URL, spec: ClipSpec, as moment: SoundMoment) -> Bool { true }
    func stopPreview() {}
}

private final class MemorySecret: SecretStore {
    var data: Data?
    private(set) var saves = 0
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        saves += 1
        self.data = data
    }
    func delete() throws { data = nil }
}

private struct AlwaysAway: PresenceSource {
    func isAway(threshold: TimeInterval) -> Bool { true }
}

private struct StillClock: RelayClock {
    var now: Date { Date(timeIntervalSince1970: 0) }
    var uptime: TimeInterval { 0 }
}

private final class RecordingTransport: AlertTransport {
    private(set) var publishes = 0
    func publish(topic: String, json: [String: Any]) async throws { publishes += 1 }
    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private enum Unreachable: Error { case offline }

// MARK: - The rig

/// Every settings page's model built over one roster, with the hosted controller behind the effects
/// that run a hook or change an approval and every outside thing replaced by a recording fake.
@MainActor private final class MenuRig {
    let variant: Variant
    let roster: [AgentDescriptor]
    let controller = AgyAppTests.Rig()
    let effects = EffectLog()
    let approval = FakeApprovalHooks()
    let defaults = PrivateDefaults()
    let secret = MemorySecret()
    let transport = RecordingTransport()
    let harness = FakeHarnessRunner()
    let player = RecordingPlayer()
    let notifications: PhoneNotifications
    let phone: PhoneSettingsModel
    let agents: AgentsSettingsModel
    let model: SettingsModel

    /// `roster` stands in for the variant's own when a test needs the shipped agents alone.
    init(_ variant: Variant, roster: [AgentDescriptor]? = nil) throws {
        let roster = roster ?? variant.roster
        self.variant = variant
        self.roster = roster
        let controller = controller
        controller.c.approvalHooks = approval
        controller.c.localApproval = LocalApprovalControls(defaults: defaults.defaults)

        secret.data = try StrictJSON.encode(RelayConfig(secret: Data(repeating: 5, count: 32)))
        let transport = transport
        notifications = PhoneNotifications(secrets: secret, presence: AlwaysAway(), clock: StillClock(),
                                           makeTransport: { _, _ in transport })
        phone = PhoneSettingsModel(roster: roster)
        agents = AgentsSettingsModel(roster: roster,
                                     store: HarnessSettingsStore(binary: "/fake/bellhop-hook", runner: harness.runner),
                                     home: "/Users/you")
        let dir = soundTempDir("agent-registry-menu")
        let log = effects
        model = SettingsModel(
            store: SoundSettingsStore(file: dir.appendingPathComponent("sound-settings.json"), legacySound: { nil }),
            tones: SoundLibrary(roots: []), player: player,
            search: MusicPreviewSearch(fetch: { _ in throw Unreachable.offline }), libraries: [],
            previewsDir: dir.appendingPathComponent("previews"), phone: phone, agents: agents, roster: roster,
            effect: { effect in
                log.list.append(effect)
                switch effect {
                // The effects that reach the agent's files go to the hosted controller, so a fake there can count them.
                case .runHook, .setLocalApproval: controller.c.runSettingsEffect(effect)
                default: break
                }
            })
        model.phoneNotifications = notifications
        model.perform(.open)
    }

    deinit { defaults.remove() }

    var systemState: SystemSettingsState { model.systemState }

    func visit(_ kind: RootRowKind) {
        returnToRoot()
        model.perform(.openPage(kind))
    }

    func returnToRoot() {
        while let route = model.route, route != .root { model.perform(.back) }
    }

    func apply(_ state: SystemSettingsState) {
        model.updateSystem { var next = state; next.roster = $0.roster; $0 = next }
    }

    /// The controller's hook states, as its own settings model would be told them.
    func mirrorHooks() {
        let states = controller.c.sharedHooks.states
        model.updateSystem { $0.hooks = states }
    }

    func hookRow() -> HookRowModel { SystemRows.hookRow(agent: future, systemState) }
    func approvalRow() -> HookRowModel { SystemRows.approvalRow(agent: future, systemState) }
    var usageRow: UsageRow? { SystemRows.usageRows(systemState).first { $0.agent == future } }

    var phoneRow: AgentListing? { phone.alertRows.first { $0.id == future } }
    var preferences: PhoneNotifications.Preferences? { phone.preferences }
}

// MARK: - Policy and defaults, read straight from the code that decides

private func gateAllows(_ agent: String) -> Bool {
    let config = ApprovalPolicyConfig(hasPhoneKey: true, paused: false, approvalAgents: [agent, "future"],
                                      edits: true, reads: true, net: false)
    let request = ApprovalRequest(agent: agent, sessionId: "01a24721-2116-74f2-9ae4-2f61b5d05648",
                                  cwd: "/Users/tester/work/proj", permissionMode: "default", toolName: "Edit",
                                  toolInput: ["file_path": "/Users/tester/work/proj/a.txt", "old_string": "a", "new_string": "b"],
                                  oversize: false, title: "Fix the build")
    let verdict = ApprovalPolicy.evaluate(request: request, config: config, away: true, home: "/Users/tester",
                                          resolve: { $0 }, isDirectory: { _ in true })
    if case .eligible = verdict { return true }
    return false
}

// MARK: - The synthetic agents themselves

@Suite struct AgentRegistryMenuAgentTests {
    @Test func theSyntheticAgentsDeclareEveryFeatureAndAreNotShipped() {
        #expect(!AgentDescriptor.all.contains { $0.id == future })
        #expect(future.descriptor == nil)
        for variant in Variant.allCases {
            #expect(Set(variant.descriptor.support.keys) == Set(Feature.allCases))
        }
        #expect(Feature.allCases.allSatisfy { futureAll.support[$0] == .native })
        #expect(futureAll.approvalTiming != nil && futureNone.approvalTiming == nil)
    }

    @Test func eachFeatureOfTheDecliningAgentHasAReasonOfItsOwn() {
        let reasons = Feature.allCases.map { Variant.none.unavailable($0) }
        #expect(Set(reasons).count == Feature.allCases.count, "a page that shows another feature's reason must fail")
        #expect(Variant.none.unavailable(.hookInstall) == "No hookInstall")
        #expect(Variant.none.unavailable(.launch) == "No launch")
        #expect(Variant.all.unavailable(.launch) == AgentMenu.notBuilt)
        #expect(Variant.all.unavailable(.localApproval, built: true) == nil)
    }
}

// MARK: - Hooks

@MainActor @Suite struct AgentRegistryMenuHooksTests {
    @Test func anAgentWithHookWordsAndADriverIsALiveRowThatStartsOneRun() throws {
        let rig = try MenuRig(.all)
        let fake = FakeHookDriver()
        rig.controller.c.setHookDriver(fake, for: future)
        rig.model.updateSystem { $0.hookWords[future] = futureWords }
        rig.visit(.hooks)
        rig.mirrorHooks()
        #expect(rig.hookRow().status == "Checking…" && !rig.hookRow().unavailable)
        #expect(!rig.hookRow().switchEnabled)

        fake.settle(HookState(condition: .notInstalled))
        rig.mirrorHooks()
        let row = rig.hookRow()
        #expect(row.status == "Not installed" && !row.unavailable && row.switchEnabled && !row.switchOn)
        #expect(rig.model.keyRows.contains(.toggleHook(future)))

        rig.model.perform(.toggleHook(future))
        #expect(rig.effects.hookRuns == [.runHook(future, .installing)])
        #expect(fake.runs == [.installing], "one run on its driver")
        rig.model.perform(.toggleHook(future))
        #expect(fake.runs == [.installing], "a second click while it runs starts nothing")
        #expect(rig.controller.runs.value.isEmpty, "the hook binary was never asked")
    }

    @Test func anAgentWithNoHookWordsIsDimmedAsNotBuiltAndRunsNothing() throws {
        let rig = try MenuRig(.all)
        rig.visit(.hooks)
        #expect(rig.hookRow() == dimmed(AgentMenu.notBuilt))
        #expect(!rig.model.keyRows.contains(.toggleHook(future)))
        for action in [SettingsAction.toggleHook(future), .confirmHookOff(future), .repairHook(future)] {
            rig.model.perform(action)
        }
        rig.controller.c.runHook(future, .installing)
        #expect(rig.effects.hookRuns.isEmpty)
        #expect(rig.controller.runs.value.isEmpty)
        #expect(rig.controller.hooks.running.isEmpty && rig.model.system.running.isEmpty)
    }

    @Test func anAgentWithoutHookInstallIsDimmedWithItsOwnReasonEvenWithWordsAndADriver() throws {
        let rig = try MenuRig(.none)
        let fake = FakeHookDriver()
        rig.controller.c.setHookDriver(fake, for: future)
        rig.model.updateSystem { $0.hookWords[future] = futureWords }
        rig.visit(.hooks)
        fake.settle(HookState(condition: .notInstalled))
        rig.mirrorHooks()
        #expect(rig.hookRow() == dimmed("No hookInstall"))
        #expect(rig.hookRow().status != Variant.none.unavailable(.phoneAlerts))
        #expect(!rig.model.keyRows.contains(.toggleHook(future)))
        for action in [SettingsAction.toggleHook(future), .confirmHookOff(future), .repairHook(future)] {
            rig.model.perform(action)
        }
        #expect(rig.effects.hookRuns.isEmpty && fake.runs.isEmpty)
        #expect(rig.controller.runs.value.isEmpty)
    }

    @Test func aDimmedAgentAddsNothingToTheHooksValueOnTheRoot() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            rig.apply(.allInstalled)
            #expect(SystemRows.hooksSummary(rig.systemState) == SystemRows.hooksSummary(SystemSettingsState.allInstalled),
                    "\(variant)")
        }
    }
}

// MARK: - Allow and Deny

@MainActor @Suite struct AgentRegistryMenuApprovalTests {
    private let confirmations: [SettingsAction] = [.toggleApproval(future), .confirmApprovalOn(future), .repairApproval(future)]

    private func assertNothingWasTurnedOn(_ rig: MenuRig) {
        #expect(rig.effects.approvalChanges.isEmpty)
        #expect(rig.model.confirmingApprovalOn == nil)
        #expect(rig.approval.calls.isEmpty, "no approve-install was started")
        #expect(!LocalApprovalSetting.isOn(future, in: rig.defaults.defaults))
        #expect(!rig.controller.c.localApproval.isOn(future))
        #expect(rig.defaults.defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("localApproval.") })
        #expect(rig.model.system.localApproval.on.isEmpty)
    }

    @Test func aNewAgentThatDeclaresLocalApprovalIsADrawnRowWithItsSwitchOffAndNotATarget() throws {
        let rig = try MenuRig(.all)
        rig.visit(.hooks)
        #expect(SystemRows.approvalListings(rig.systemState).map(\.id) == [.claude, .codex, .agy, future])
        let row = rig.approvalRow()
        #expect(!row.unavailable)
        #expect(["Needs Future Agent hooks", "Off"].contains(row.status), Comment(rawValue: row.status))
        #expect(!row.switchOn && !row.switchEnabled)
        #expect(!rig.model.keyRows.contains(.toggleApproval(future)))
        for action in confirmations { rig.model.perform(action) }
        assertNothingWasTurnedOn(rig)
    }

    @Test func installedHooksAndAStraySavedOnNeverLightTheNewAgentsSwitch() throws {
        let rig = try MenuRig(.all)
        var state = SystemSettingsState.allInstalled
        state.hookWords[future] = futureWords
        state.hooks[future] = HookState(condition: .installed)
        state.localApproval = LocalApprovalState(on: [future])
        rig.apply(state)
        rig.visit(.hooks)
        let row = rig.approvalRow()
        #expect(!row.switchOn && !row.switchEnabled && !row.offersRepair)
        #expect(SystemRows.approvalFooters(rig.systemState).map(\.text) == [SystemRows.approvalFooter],
                "it adds no line about answering in the island")
        for action in confirmations { rig.model.perform(action) }
        #expect(rig.effects.approvalChanges.isEmpty)
        #expect(rig.approval.calls.isEmpty)
        #expect(!LocalApprovalSetting.isOn(future, in: rig.defaults.defaults))
    }

    @Test func anAgentWithoutLocalApprovalIsDimmedWithItsOwnReasonAndTheActionsDoNothing() throws {
        let rig = try MenuRig(.none)
        rig.visit(.hooks)
        #expect(rig.approvalRow() == dimmed("No localApproval"))
        #expect(rig.approvalRow().status != Variant.none.unavailable(.hookInstall))
        #expect(SystemRows.approvalListings(rig.systemState).filter(\.isAvailable).map(\.id) == [.claude, .codex])
        #expect(!rig.model.keyRows.contains(.toggleApproval(future)))
        for action in confirmations { rig.model.perform(action) }
        assertNothingWasTurnedOn(rig)
    }
}

// MARK: - Phone

@MainActor @Suite struct AgentRegistryMenuPhoneTests {
    @Test func anAgentThatDeclaresPhoneAlertsIsALiveRowWhoseAlertsAreOff() throws {
        let rig = try MenuRig(.all)
        rig.visit(.phone)
        let row = try #require(rig.phoneRow)
        #expect(row.isAvailable)
        #expect(rig.phone.label(future) == "Future")
        let preferences = try #require(rig.preferences)
        #expect(rig.phone.summary(for: future, preferences: preferences) == "Off")
        #expect(SoundMoment.allCases.allSatisfy { !preferences.alertEnabled(bucket: "future", moment: $0) })
        #expect(rig.model.keyRows.contains(.phone(.moments(future))))

        let saves = rig.secret.saves
        rig.model.perform(.phone(.moments(future)))
        #expect(rig.model.route == .phoneAlerts(future))
        #expect(rig.model.keyRows == SoundMoment.allCases.map { .phone(.toggleMoment(future, $0)) })
        #expect(rig.model.pageHeight == SettingsLayout.compact)
        #expect(rig.secret.saves == saves, "opening its page writes nothing")
        #expect(SoundMoment.allCases.allSatisfy { !(rig.phone.preferences?.alertEnabled(bucket: "future", moment: $0) ?? true) })
    }

    @Test func anAgentWithoutPhoneAlertsIsDimmedWithItsOwnReasonAndItsActionsDoNothing() throws {
        let rig = try MenuRig(.none)
        rig.visit(.phone)
        let row = try #require(rig.phoneRow)
        #expect(row.unavailable == "No phoneAlerts")
        #expect(row.unavailable != Variant.none.unavailable(.phoneApprovals))
        #expect(!rig.model.keyRows.contains(.phone(.moments(future))))

        let stored = try #require(rig.secret.data)
        let saves = rig.secret.saves
        rig.model.perform(.phone(.moments(future)))
        #expect(rig.model.route == .phone)
        rig.model.perform(.phone(.toggleMoment(future, .finished)))
        rig.phone.updatePreference(.toggleMoment(future, .attention))
        #expect(rig.secret.data == stored && rig.secret.saves == saves)
        #expect(rig.phone.keyActions(for: .phoneAlerts(future)).isEmpty)
    }

    @Test func shippedAgentsKeepTheirPhoneRowsAndSummaries() throws {
        let baseline = try MenuRig(.none, roster: AgentDescriptor.all)
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            let shipped = rig.phone.alertRows.filter { $0.id != future }
            #expect(shipped == baseline.phone.alertRows, "\(variant)")
            let preferences = try #require(rig.preferences)
            let reference = try #require(baseline.preferences)
            for agent in AgentID.shipped {
                #expect(rig.phone.summary(for: agent, preferences: preferences)
                        == baseline.phone.summary(for: agent, preferences: reference), "\(variant) \(agent)")
            }
        }
    }
}

// MARK: - Agents and New Task

@MainActor @Suite struct AgentRegistryMenuAgentsPageTests {
    @Test func theAgentsPageListsTheNewAgentDimmedWithTheRightReasonAndNeverReadsItsSettings() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            rig.visit(.agents)
            let tab = try #require(rig.agents.tabs.first { $0.id == future })
            let expected = try #require(variant.unavailable(.harnessSettings))
            #expect(tab.listing.unavailable == expected, "\(variant)")
            #expect(tab.harness == nil && tab.title == "Future Agent")
            #expect(rig.agents.tabs.map(\.id) == [.claude, .codex, .agy, future])
            #expect(rig.agents.unavailableNotes.contains("Future Agent: \(expected)"))
            #expect(rig.agents.keyRows(for: .home) == AgentsSettingsModel().keyRows(for: .home))
            rig.model.perform(.agents(.tab(.claude)))
            #expect(!rig.harness.calls.flatMap(\.args).contains("future"), "no settings file of its was read")
        }
    }

    @Test func theAgentsReasonIsNotAnotherFeaturesReason() throws {
        let rig = try MenuRig(.none)
        let tab = try #require(rig.agents.tabs.first { $0.id == future })
        #expect(tab.listing.unavailable == "No harnessSettings")
        #expect(tab.listing.unavailable != Variant.none.unavailable(.launch))
    }

    @Test func newTaskNamesTheNewAgentInANoteLineAndNeverMakesItATile() throws {
        for variant in Variant.allCases {
            let model = NewTaskModel(roster: variant.roster)
            let expected = try #require(variant.unavailable(.launch))
            let note = try #require(model.notes.first { $0.id == future })
            #expect(note.reason == expected, "\(variant)")
            #expect(note.text == "Future · \(expected)")
            #expect(note.accessibilityValue == "Unavailable. \(expected)")
            #expect(model.notes.map(\.id) == [.agy, future])
            #expect(model.liveHarnesses == [.claude, .codex])
        }
        #expect(TaskHarness(rawValue: "future") == nil)
    }

    @Test func newTaskStartsNoLaunchForTheNewAgentWhateverIsSelected() throws {
        for variant in Variant.allCases {
            let model = NewTaskModel(roster: variant.roster)
            #expect(!model.launching)
            model.finishChoosing(TestEnv.support)
            model.prompt = "hello"
            var specs: [TaskLaunch] = []
            for harness in model.liveHarnesses {
                model.select(harness)
                var reply: (String?) -> Void = { _ in }
                model.launch(using: { request, _, done in
                    specs.append(request)
                    reply = done
                }, didLaunch: {})
                reply(nil)
                model.prompt = "hello"
            }
            #expect(specs.map(\.harness) == [.claude, .codex], "\(variant)")
        }
    }

    @Test func newTaskGivesTheNewAgentsReasonAndNotAnotherFeaturesReason() {
        let note = NewTaskModel(roster: Variant.none.roster).notes.first { $0.id == future }
        #expect(note?.reason == "No launch")
        #expect(note?.reason != Variant.none.unavailable(.harnessSettings))
    }
}

// MARK: - Usage & Costs and Sounds

@MainActor @Suite struct AgentRegistryMenuUsageAndSoundsTests {
    @Test func usageListsTheNewAgentDimmedWithTheRightReasonAndNoAction() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            var state = SystemSettingsState.allInstalled
            state.claudeUsage = .installed
            state.agyUsage = .installed
            rig.apply(state)
            rig.visit(.general)
            rig.model.perform(.openUsageAndCosts)
            let row = try #require(rig.usageRow)
            let expected = try #require(variant.unavailable(.usage))
            #expect(row == UsageRow(agent: future, title: "Show Future usage", on: false, enabled: false, action: nil,
                                    unavailable: expected), "\(variant)")
            #expect(SystemRows.usageRows(rig.systemState).first { $0.agent == future }?.detail == expected)
            #expect(rig.model.pageHeight <= SettingsLayout.full)
        }
    }

    @Test func usageGivesTheNewAgentsReasonAndNotAnotherFeaturesReason() throws {
        let rig = try MenuRig(.none)
        let row = try #require(rig.usageRow)
        #expect(row.unavailable == "No usage")
        #expect(row.unavailable != Variant.none.unavailable(.phoneAlerts))
    }

    @Test func soundsGivesTheNewAgentASectionBeforeOtherAgentsThatPlaysOthersSavedChoice() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            rig.visit(.sounds)
            #expect(SoundAgent.buckets(rig.roster) == ["claude", "codex", "agy", "future", "other"])
            let slots = rig.model.keyRows.compactMap { action -> SoundSlot? in
                if case .editSlot(let slot) = action { slot } else { nil }
            }
            let sections = slots.map(\.bucket).reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
            #expect(sections == ["claude", "codex", "agy", "future", "other"], "\(variant)")
            #expect(slots.count == 5 * SoundMoment.allCases.count)
            #expect(SoundAgent.buckets(rig.roster).map { SettingsMainPage.sectionTitle($0, roster: rig.roster) }
                    == ["Claude", "Codex", "Antigravity", variant.descriptor.shortName, "Other agents"], "\(variant)")

            for moment in SoundMoment.allCases {
                #expect(rig.model.settings.choice(bucket: "future", moment: moment)
                        == rig.model.settings.choice(bucket: "other", moment: moment), "unsaved: Other's default")
                rig.model.store.update { $0.set(SoundChoice.none, bucket: "other", moment: moment) }
                #expect(rig.model.settings.choice(bucket: "future", moment: moment) == SoundChoice.none)
                #expect(rig.model.settings.choice(bucket: "claude", moment: moment) != SoundChoice.none,
                        "Claude never reads Other's choice")
                rig.model.perform(.playSlot(SoundSlot(bucket: "future", moment: moment)))
            }
            #expect(rig.player.previews == Array(repeating: SoundChoice.none, count: SoundMoment.allCases.count))
            #expect(rig.model.pageHeight == SettingsLayout.full)
        }
    }
}

extension AgentRegistryMenuUsageAndSoundsTests {
    @Test func theSoundsPagesOwnLabelsNameTheNewAgentAndOthersKeepsItsName() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            rig.visit(.sounds)
            let roster = rig.model.system.roster
            let name = variant.descriptor.shortName
            let slot = SoundSlot(bucket: "future", moment: .finished)
            let other = SoundSlot(bucket: SoundAgent.other, moment: .attention)

            #expect(rig.model.row(for: slot).label(in: roster).hasPrefix("\(name), Finished, "), "\(variant)")
            #expect(SettingsRows.crumb(slot, roster: roster) == "\(name) · Finished")
            #expect(SettingsRows.crumb(slot, short: true, roster: roster) == "\(name) · Finished")
            #expect(SettingsRows.context(slot, roster: roster) == "\(name) · Finished")
            #expect(SettingsRows.useLabel(slot, roster: roster) == "Use for \(name) · Finished")
            #expect(SettingsRows.clipAssignment(slot, roster: roster) == "\(name) · Finished")

            #expect(rig.model.row(for: other).label(in: roster).hasPrefix("Other agents, Needs you, "))
            #expect(SettingsRows.crumb(other, roster: roster) == "Other agents · Needs you")
            #expect(SettingsRows.crumb(other, short: true, roster: roster) == "Other · Needs you")
            #expect(SettingsRows.context(other, roster: roster) == "Other agents · Needs you")
            #expect(SettingsRows.clipAssignment(other, roster: roster) == "Other agents · Needs you")

            // Without the page's roster a registry that has not shipped the agent files it under Other.
            #expect(rig.model.row(for: slot).accessibilityLabel.hasPrefix("Other agents, Finished, "))
            #expect(SettingsRows.crumb(slot) == "Other agents · Finished")
        }
    }

    @Test func theClipEditorsUseButtonNamesTheRosterAgentAndOthersKeepsItsName() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            let roster = rig.model.system.roster
            func label(_ bucket: String) throws -> String {
                let model = SettingsModel.demo(route: .clip(SoundSlot(bucket: bucket, moment: .finished)))
                model.updateSystem { $0.roster = roster }
                return model.useLabel(for: try #require(model.draft))
            }
            #expect(try label("future") == "Use for \(variant.descriptor.shortName) · Finished", "\(variant)")
            #expect(try label(SoundAgent.other) == "Use for Other agents · Finished")
            #expect(try label("codex") == "Use for Codex · Finished")
        }
    }

    @Test func theSoundsPagesOwnLabelsReadTheShippedAgentsAsBefore() throws {
        let rig = try MenuRig(.all)
        rig.visit(.sounds)
        let roster = rig.model.system.roster
        for (bucket, name) in [("claude", "Claude"), ("codex", "Codex"), ("agy", "Antigravity")] {
            let slot = SoundSlot(bucket: bucket, moment: .attention)
            #expect(SettingsRows.crumb(slot, short: true, roster: roster) == "\(name) · Needs you")
            #expect(SettingsRows.context(slot, roster: roster) == SettingsRows.context(slot))
            #expect(rig.model.row(for: slot).label(in: roster) == rig.model.row(for: slot).accessibilityLabel)
            #expect(rig.model.row(for: slot).accessibilityLabel.hasPrefix("\(name), Needs you, "))
        }
    }
}

// MARK: - Both agents, every page

@MainActor @Suite struct AgentRegistryMenuInvariantTests {
    private struct Shipped: Equatable {
        var hooks: [HookRowModel]
        var connections: [HookRowModel]
        var approvals: [HookRowModel]
        var hooksValue: HooksSummary
        var usage: [UsageRow]
        var phone: [AgentListing]
        var tabs: [AgentsTab]
        var live: [TaskHarness]
        var notes: [NewTaskNote]
        var buckets: [String]
        var hooksKeys: [SettingsAction]
        var generalKeys: [SettingsAction]
        var footers: [ApprovalFooter]
    }

    private func shipped(_ rig: MenuRig) -> Shipped {
        var state = SystemSettingsState.allInstalled
        state.claudeUsage = .installed
        state.agyUsage = .installed
        state.localApproval = LocalApprovalState(on: [.claude])
        rig.apply(state)
        let current = rig.systemState
        let ids = AgentID.shipped
        let task = NewTaskModel(roster: rig.roster)
        rig.visit(.hooks)
        let hooksKeys = rig.model.keyRows
        rig.visit(.general)
        let generalKeys = rig.model.keyRows
        return Shipped(
            hooks: ids.map { SystemRows.hookRow(agent: $0, current) },
            connections: ids.map { SystemRows.connectionRow(agent: $0, current, received: true) },
            approvals: ids.map { SystemRows.approvalRow(agent: $0, current) },
            hooksValue: SystemRows.hooksSummary(current),
            usage: SystemRows.usageRows(current).filter { ids.contains($0.agent) },
            phone: rig.phone.alertRows.filter { ids.contains($0.id) },
            tabs: rig.agents.tabs.filter { ids.contains($0.id) },
            live: task.liveHarnesses,
            notes: task.notes.filter { ids.contains($0.id) },
            buckets: SoundAgent.buckets(rig.roster).filter { $0 != "future" },
            hooksKeys: hooksKeys, generalKeys: generalKeys,
            footers: SystemRows.approvalFooters(current))
    }

    @Test func everyShippedAgentsRowOnEveryPageEqualsItsRowWithTheShippedRoster() throws {
        let baseline = shipped(try MenuRig(.none, roster: AgentDescriptor.all))
        for variant in Variant.allCases {
            #expect(shipped(try MenuRig(variant)) == baseline, "\(variant)")
        }
    }

    @Test func everyPageStaysWithinThePanelWithTheNewAgentListed() throws {
        for variant in Variant.allCases {
            let rig = try MenuRig(variant)
            for kind in RootRowKind.allCases {
                rig.visit(kind)
                if kind == .appearance {
                    let ui = IslandUI()
                    ui.settingsOpen = true
                    ui.settingsModel = rig.model
                    #expect(rig.model.route == .appearance && rig.model.pageHeight == SettingsLayout.appearance)
                    let preferred = Metrics.bodySize(.expanded, ui, [], [])
                    #expect(preferred.height + Metrics.shadowBelow <= Metrics.panelSize(notch: ui.notch).height)
                    ui.availableSettingsHeight = SettingsLayout.compact
                    let short = Metrics.bodySize(.expanded, ui, [], [])
                    #expect(short.height == ui.notch.height + SettingsLayout.compact)
                    continue
                }
                #expect(rig.model.pageHeight <= SettingsLayout.full, "\(variant) \(kind): \(rig.model.pageHeight)")
            }
            if variant == .all {
                rig.visit(.phone)
                rig.model.perform(.phone(.moments(future)))
                #expect(rig.model.pageHeight <= SettingsLayout.full)
            }
            #expect(SettingsLayout.height(for: .hooks, roster: variant.roster) <= SettingsLayout.full)
        }
    }

    @Test func nothingIsSwitchedOnForTheNewAgentByListingIt() throws {
        for variant in Variant.allCases { try assertNothingIsOn(MenuRig(variant)) }
    }

    private func assertNothingIsOn(_ rig: MenuRig) throws {
        for kind in RootRowKind.allCases { rig.visit(kind) }
        rig.agents.settingsDidOpen()

        let preferences = try #require(rig.preferences)
        #expect(SoundMoment.allCases.allSatisfy { !preferences.alertEnabled(bucket: "future", moment: $0) },
                "\(rig.variant)")
        #expect(!preferences.approvalEnabled(bucket: "future"))
        #expect(throws: PhoneNotifications.Failure.approvalUnavailable) {
            try rig.notifications.setApprovalEnabled(true, bucket: "future")
        }
        #expect(rig.phone.preferences?.approvalEnabled(bucket: "future") == false)
        #expect(!gateAllows("future"), "the policy gate refuses it even with its name in the approval set")
        #expect(gateAllows("claude") && gateAllows("codex"), "while the shipped approvable agents still pass")

        var session = AgentSession(id: "session-1", at: Date(timeIntervalSince1970: 0))
        session.agent = "future"
        for (phase, old) in [(Phase.attention, Phase.working), (.yourTurn, .working), (.error, .working)] {
            session.phase = phase
            #expect(rig.notifications.transition(session, from: old) == nil)
        }
        #expect(rig.transport.publishes == 0)

        #expect(!LocalApprovalSetting.isOn(future, in: rig.defaults.defaults))
        #expect(rig.model.system.localApproval.on.isEmpty && rig.approval.calls.isEmpty)
        #expect(rig.effects.hookRuns.isEmpty && rig.effects.approvalChanges.isEmpty)
        #expect(rig.controller.runs.value.isEmpty && rig.controller.hooks.running.isEmpty)
        #expect(!rig.harness.calls.flatMap(\.args).contains("future"))
        #expect(!NewTaskModel(roster: rig.roster).launching)
        #expect(NewTaskModel(roster: rig.roster).liveHarnesses.map(\.rawValue) == ["claude", "codex"])
    }
}
