import AppKit
import BellhopSupport
import Testing
@testable import Bellhop

@MainActor
@Suite struct ForwardFeatureTests {
    @Test func switchingEditorsClearsTextFocusAndPreservesTheFinderQuery() throws {
        let rig = ForwardRig()
        let c = rig.controller
        c.perform(.find)
        #expect(c.ui.finderOpen)
        c.ui.finderQuery = "an earlier search"
        c.perform(.newTask(.open))
        #expect(c.ui.newTaskOpen)
        #expect(!c.ui.finderOpen)
        #expect(c.ui.finderQuery == "an earlier search")

        c.newTaskModel.focus(true)
        c.perform(.settings(.open))
        #expect(c.ui.settingsOpen)
        #expect(!c.ui.newTaskOpen)
        #expect(!c.newTaskModel.textFocused)
        #expect(c.ui.finderQuery == "an earlier search")

        let settings = try #require(c.settingsModel)
        settings.setTextFocused(true)
        c.perform(.newTask(.open))
        #expect(c.ui.newTaskOpen)
        #expect(!c.ui.settingsOpen)
        #expect(!settings.textFocused)
        c.perform(.newTask(.back))
        #expect(c.ui.destination == .finder)
        #expect(c.ui.finderQuery == "an earlier search")
        #expect(c.ui.navigationFocus?.focus == .target(.newTask(.open)))
        c.perform(.settings(.open))
        #expect(c.ui.settingsOpen)
    }

    @Test func nativeInputDependsOnTheActiveRouteAndEditingState() throws {
        let c = ForwardRig().controller
        let down = 125
        let enter = 36
        let escape = KeyPolicy.escape
        c.perform(.find)
        #expect(c.keyGoesToField(keyCode: 18, action: .jumpIndex(0)))
        #expect(c.keyGoesToField(keyCode: down, action: KeyAction.none))
        #expect(!c.keyGoesToField(keyCode: down, action: .move(1)))
        #expect(!c.keyGoesToField(keyCode: enter, action: .activate))
        #expect(c.keyGoesToField(keyCode: down, action: .move(1), composing: true))
        #expect(c.keyGoesToField(keyCode: enter, action: .activate, composing: true))
        #expect(c.keyGoesToField(keyCode: escape, action: .close, composing: true))

        c.perform(.newTask(.open))
        #expect(!c.keyGoesToField(keyCode: down, action: .move(1)))
        #expect(!c.keyGoesToField(keyCode: enter, action: .activate))
        c.newTaskModel.focus(true)
        #expect(c.keyGoesToField(keyCode: down, action: .move(1)))
        #expect(c.keyGoesToField(keyCode: enter, action: .activate))
        #expect(!c.keyGoesToField(keyCode: escape, action: .close))
        c.panelResignedKey()
        #expect(!c.keyGoesToField(keyCode: enter, action: .activate))

        c.perform(.settings(.open))
        let settings = try #require(c.settingsModel)
        settings.setTextFocused(true)
        #expect(c.keyGoesToField(keyCode: down, action: .move(1)))
        #expect(c.keyGoesToField(keyCode: enter, action: .activate))
        c.perform(.settings(.back))
        #expect(!c.keyGoesToField(keyCode: enter, action: .activate))
    }

    @Test(arguments: 1...9)
    func digitsStayInactiveInEditorsAndFinderThenJumpInGlanceOrder(_ digit: Int) async throws {
        let rig = ForwardRig()
        let c = rig.controller
        func pressDigit() async {
            c.handle(.jumpIndex(digit - 1))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        let ids = (1...10).map { "local-\($0)" }
        for (index, id) in ids.enumerated() {
            c.store.ingest(envelope("SessionStart", session: id, ts: Double(index),
                                    extra: ["session_title": "Task \(index + 1)"]))
        }
        let initialRows = c.keyRows()
        #expect(Array(initialRows.prefix(10)) == ids.map(IslandTarget.jump))
        c.perform(.find)
        c.ui.finderQuery = "Task \(digit)"
        try #require(c.keyRows().contains(.jump(ids[digit - 1])))
        await pressDigit()
        #expect(rig.jumps.isEmpty)
        #expect(c.ui.destination == .finder)

        c.ui.finderQuery = "Task 10"
        let filteredRows: [IslandTarget] = [.jump(ids[9])]
        #expect(c.keyRows() == filteredRows)
        await pressDigit()
        c.perform(.newTask(.open))
        c.newTaskModel.focus(true)
        await pressDigit()
        c.perform(.settings(.open))
        await pressDigit()
        c.perform(.settings(.back))
        #expect(c.ui.destination == .finder)
        #expect(c.ui.finderQuery == "Task 10")
        #expect(c.keyRows() == filteredRows)
        #expect(c.ui.navigationFocus?.focus == .target(.settings(.open)))
        await pressDigit()
        #expect(rig.jumps.isEmpty)
        #expect(c.ui.destination == .finder)

        c.perform(.navigationBack(.finder))
        #expect(c.ui.destination == .glance)
        #expect(c.ui.finderQuery.isEmpty)
        #expect(c.ui.navigationFocus?.focus == .target(.find))
        #expect(c.keyRows() == initialRows)

        await pressDigit()
        #expect(rig.jumps == [ids[digit - 1]])
    }

    @Test func releasingAFocusHoldRearmsPointerLeaveCloseAfterSwitchingRoutes() throws {
        let rig = ForwardRig()
        let c = rig.controller
        c.perform(.find)
        #expect(c.ui.finderOpen)
        #expect(rig.closes.isEmpty)
        c.panelResignedKey()
        #expect(!c.ui.finderOpen)
        let first = try #require(rig.closes.last)

        c.perform(.newTask(.open))
        c.newTaskModel.focus(true)
        first.perform()
        #expect(c.ui.mode == .expanded)
        #expect(c.ui.newTaskOpen)
        let scheduled = rig.closes.count
        c.newTaskModel.focus(false)
        #expect(rig.closes.count > scheduled)
        try #require(rig.closes.last).perform()
        #expect(c.ui.mode == .collapsed)
        #expect(!c.ui.newTaskOpen)
        #expect(!c.ui.finderOpen)
        #expect(!c.ui.settingsOpen)
    }

    @Test func missingAndStaleUsageKeepTheFinderAndListWithinTheirOwnBounds() throws {
        let rig = ForwardRig()
        let c = rig.controller
        let now = at(10_000)
        let height = { Metrics.bodySize(.expanded, c.ui, c.store.ordered, [], now: now).height }
        let sessionListHeight = height()
        #expect(rig.usage.summary(for: .claude, now: now).status == .missing)
        c.perform(.find)
        let finderHeight = c.ui.notch.height + Metrics.finderHeight + Metrics.footer
        #expect(height() == finderHeight)
        let window = try #require(LimitWindow(minutes: 300, used: 80, reset: nil))
        rig.usage.record(UsageReading(windows: [window], seenAt: now.addingTimeInterval(-1800)), for: .claude)
        #expect(rig.usage.summary(for: .claude, now: now).status == .stale)
        #expect(height() == finderHeight)
        c.handle(.close)
        #expect(height() == sessionListHeight)
        c.perform(.newTask(.open))
        #expect(height() == c.ui.notch.height + NewTaskView.height)
    }

    @Test func usageLabelsOmitZeroUnitsAndKeepPartialDurations() throws {
        let now = at(10_000)
        let five = try #require(LimitWindow(minutes: 300, used: 30, reset: now.timeIntervalSince1970 + 7200))
        let partial = try #require(LimitWindow(minutes: 320, used: 30, reset: now.timeIntervalSince1970 + 96_000))
        #expect(UsageLabel.window(five, now: now).full == "5h 70% left · resets in 2h")
        #expect(UsageLabel.window(partial, now: now).full == "5h 20m 70% left · resets in 1d 2h")
    }
}

@MainActor
private final class ForwardRig {
    let controller: IslandController
    let usage: TaskUsage
    private(set) var jumps: [String] = []
    private(set) var closes: [DispatchWorkItem] = []

    init() {
        _ = TestEnv.support
        let dir = soundTempDir("forward")
        usage = TaskUsage(codexRoot: dir, support: dir, hook: dir.appendingPathComponent("unused-hook"))
        let store = SessionStore(metadataWork: { _ in }, metadataDelivery: { _ in })
        let c = IslandController(store: store, history: HistoryStore(preview: []), codexHooks: fakeCodexHooks(),
                                 taskUsage: usage)
        controller = c
        c.runHooks = { _, _ in }
        c.approvalHooks = fakeApprovalHooks()
        c.localApproval = fakeLocalApproval()
        c.general = fakeGeneralControls()
        let sound = SoundSettingsStore(file: dir.appendingPathComponent("sounds.json"), legacySound: { nil })
        let library = SoundLibrary(roots: [])
        c.soundStore = sound
        c.soundLibrary = library
        c.sounds = SoundPlayer(store: sound, library: library, output: RecordingOutput())
        c.ui.taskUsage = usage
        c.ui.newTaskModel = c.newTaskModel
        c.ui.mode = .expanded
        c.wireSettings()
        c.runJump = { [weak self] session, _ in self?.jumps.append(session.id) }
        c.scheduleClose = { [weak self] _, work in self?.closes.append(work) }
    }
}
