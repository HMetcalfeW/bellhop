import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// The Smart Titles pages: what the model asks of the service for each action, what the keyboard
// reaches, the two typed fields, and the pages as drawn. The service is a recorder; nothing is sent.

private final class Calls {
    var list: [String] = []
    var choose: ((URL?) -> Void)?
}

private let notch = CGSize(width: 200, height: 37)

/// A list from the API: the three built-in models and whatever else the key offers.
private func listed(_ extra: ClaudeModel...) -> [ClaudeModel] {
    SmartModels.builtIn.map { ClaudeModel(id: $0.id, name: $0.name, created: Date(timeIntervalSince1970: 2)) } + extra
}

private func state(_ provider: SmartProvider = .claudeAPI, key: Bool = true, command: Bool = false,
                   test: SmartTestState = .idle, models: [ClaudeModel]? = nil) -> SmartSettingsState {
    var s = SmartSettingsState()
    s.provider = provider
    if key { s.keyStatus = .stored(hint: "4Fq9") }
    if command { s.commandStatus = .chosen(fileName: "title-writer") }
    s.test = test
    if let models { s.modelList = .loaded(models) }
    return s
}

@MainActor private func model(_ state: SmartSettingsState, route: SettingsRoute = .smart, _ calls: Calls = Calls()) -> SettingsModel {
    let smart = SmartSettingsModel(state: state)
    smart.controls = SmartControls(
        select: { calls.list.append("select \($0.rawValue)") },
        pasteKey: { calls.list.append("pasteKey") },
        removeKey: { calls.list.append("removeKey") },
        chooseCommand: { calls.list.append("chooseCommand"); calls.choose = $0 },
        setCommand: { calls.list.append("setCommand \($0.lastPathComponent)") },
        setModel: { calls.list.append("setModel \($0)") },
        setCommandModel: { calls.list.append("setCommandModel \($0)") },
        sendTest: { calls.list.append("sendTest") },
        loadModels: { calls.list.append("loadModels") })
    return SettingsModel.demo(route: route, smart: smart)
}

@MainActor @Suite struct SmartSettingsActionTests {
    init() { _ = TestEnv.support }

    @Test func eachActionCallsItsControlOnceOnTheSmartPage() {
        let calls = Calls()
        let m = model(state(command: true), calls)
        m.perform(.smart(.select(.command)))
        m.perform(.smart(.pasteKey))
        m.perform(.smart(.removeKey))
        m.perform(.smart(.sendTest))
        #expect(calls.list == ["select command", "removeKey", "sendTest"])
        let off = model(state(.off, key: false), calls)
        off.perform(.smart(.select(.claudeAPI)))
        off.perform(.smart(.pasteKey))
        #expect(calls.list.last == "pasteKey" && calls.list.count == 4)
    }

    @Test func removingAKeyThatIsNotThereAndTestingAnUnreadyProviderDoNothing() {
        let calls = Calls()
        let m = model(state(.claudeAPI, key: false), calls)
        m.perform(.smart(.removeKey))
        m.perform(.smart(.sendTest))
        #expect(calls.list.isEmpty)
        let off = model(state(.off, key: true), calls)
        off.perform(.smart(.sendTest))
        #expect(calls.list.isEmpty, "Off is not ready")
        let running = model(state(test: .running), calls)
        running.perform(.smart(.sendTest))
        #expect(calls.list.isEmpty, "one test at a time")
    }

    @Test func theSmartActionsDoNothingOnAnotherPageOrWithTheIslandClosed() {
        let calls = Calls()
        let other = model(state(), route: .root, calls)
        other.perform(.smart(.pasteKey))
        other.perform(.smart(.select(.off)))
        other.perform(.smart(.openModel))
        #expect(calls.list.isEmpty)
        #expect(other.route == .root)
        let closed = model(state(), calls)
        closed.islandClosed()
        closed.perform(.smart(.pasteKey))
        #expect(calls.list.isEmpty)
    }

    @Test func theModelPageOpensOnlyForTheClaudeAPIAndLoadsTheList() {
        let calls = Calls()
        let command = model(state(.command, key: false, command: true), calls)
        command.perform(.smart(.openModel))
        #expect(command.route == .smart, "a command has a free-text model, not a page")
        let api = model(state(), calls)
        api.perform(.smart(.openModel))
        #expect(api.route == .smartModel)
        #expect(calls.list == ["loadModels"], "the list is asked for when the page opens")
        api.perform(.back)
        #expect(api.route == .smart)
        api.perform(.back)
        #expect(api.route == .root)
    }

    @Test func whatGetsSentOpensFromTheSmartPageAndBacksOutOfIt() {
        let m = model(state(.off, key: false))
        m.perform(.smart(.openSent))
        #expect(m.route == .smartSent)
        m.perform(.back)
        #expect(m.route == .smart)
    }

    @Test func aModelCanBeChosenOnlyIfItIsListed() {
        let calls = Calls()
        let other = ClaudeModel(id: "claude-opus-4-1-20250805", name: "Claude Opus 4.1", created: Date(timeIntervalSince1970: 1))
        let m = model(state(models: listed(other)), route: .smartModel, calls)
        m.perform(.smart(.chooseModel("claude-opus-4-1-20250805")))
        m.perform(.smart(.chooseModel(SmartModels.builtIn[1].id)))
        m.perform(.smart(.chooseModel("claude-not-listed")))
        #expect(calls.list == ["setModel claude-opus-4-1-20250805", "setModel \(SmartModels.builtIn[1].id)"])
        let elsewhere = model(state(models: listed(other)), route: .smart, calls)
        elsewhere.perform(.smart(.chooseModel("claude-opus-4-1-20250805")))
        #expect(calls.list.count == 2, "only the Model page picks a model")
    }

    @Test func aBuiltInModelTheKeyCannotUseIsNotReachable() {
        let only = [ClaudeModel(id: SmartModels.builtIn[0].id, name: "x", created: Date(timeIntervalSince1970: 1))]
        let calls = Calls()
        let m = model(state(models: only), route: .smartModel, calls)
        m.perform(.smart(.chooseModel(SmartModels.builtIn[2].id)))
        #expect(calls.list.isEmpty, "the list lacks it, so the row is dimmed and ignores a key")
        #expect(!m.keyRows.contains(.smart(.chooseModel(SmartModels.builtIn[2].id))))
    }

    @Test func choosingACommandHoldsTheIslandOpenUntilTheChooserAnswers() {
        let calls = Calls()
        let m = model(state(.command, key: false, command: false), calls)
        m.perform(.smart(.chooseCommand))
        #expect(calls.list == ["chooseCommand"] && m.choosingFile, "the panel opening must not close the island")
        m.perform(.smart(.chooseCommand))
        #expect(calls.list.count == 1, "a second press while the chooser is up is ignored")
        calls.choose?(nil)
        #expect(calls.list == ["chooseCommand"], "cancelling leaves the saved configuration alone")
        #expect(!m.choosingFile)
        calls.choose?(URL(fileURLWithPath: "/tmp/title-writer"))
        #expect(!m.choosingFile, "a stray answer changes nothing")
        #expect(calls.list == ["chooseCommand"])
        m.perform(.smart(.chooseCommand))
        calls.choose?(URL(fileURLWithPath: "/tmp/title-writer"))
        #expect(calls.list.suffix(2) == ["chooseCommand", "setCommand title-writer"])
        #expect(!calls.list.contains { $0.hasPrefix("select") })
    }

    @Test func aChooserAnswerAfterNavigationDoesNotSaveTheProgram() {
        let calls = Calls()
        let m = model(state(.off, key: false), calls)
        m.perform(.smart(.chooseCommand))
        m.perform(.smart(.openSent))
        m.perform(.back)
        calls.choose?(URL(fileURLWithPath: "/tmp/title-writer"))
        #expect(!m.choosingFile && calls.list == ["chooseCommand"])
    }
}

@MainActor @Suite struct SmartSettingsKeyRowsTests {
    init() { _ = TestEnv.support }

    @Test func theKeyboardReachesTheProvidersThenModelTestAndWhatGetsSent() {
        let ready = model(state())
        #expect(ready.keyRows == [.smart(.select(.off)), .smart(.removeKey), .smart(.select(.onDevice)),
                                  .smart(.chooseCommand), .smart(.openModel), .smart(.sendTest), .smart(.openSent)])
        let noKey = model(state(.claudeAPI, key: false))
        #expect(noKey.keyRows == [.smart(.select(.off)), .smart(.pasteKey), .smart(.select(.onDevice)),
                                  .smart(.chooseCommand), .smart(.openSent)], "no model or test without a key")
        let command = model(state(.command, key: false, command: true))
        #expect(command.keyRows.contains(.smart(.sendTest)) && !command.keyRows.contains(.smart(.openModel)))
        let off = model(state(.off, key: true))
        #expect(off.keyRows == [.smart(.removeKey), .smart(.select(.claudeAPI)), .smart(.select(.onDevice)),
                               .smart(.chooseCommand), .smart(.openSent)])
    }

    @Test func theModelPageListsTheBuiltInsThenWhatTheKeyOffers() {
        let extra = ClaudeModel(id: "claude-opus-4-1-20250805", name: "Claude Opus 4.1", created: Date(timeIntervalSince1970: 1))
        let m = model(state(models: listed(extra)), route: .smartModel)
        let ids = SmartModels.builtIn.map(\.id) + [extra.id]
        #expect(m.keyRows == ids.map { .smart(.chooseModel($0)) })
    }

    @Test func whatGetsSentHasNothingToPress() {
        #expect(model(state(), route: .smartSent).keyRows.isEmpty)
    }

    @Test func theSmartPagesShareOneHeightAndTheRootHoldsNineRows() {
        for route in [SettingsRoute.smart, .smartModel, .smartSent] {
            #expect(SettingsLayout.height(for: route) == 432, "\(route)")
        }
        #expect(SettingsLayout.height(for: .root) == 416)
    }

    @Test func theRootRowCarriesTheServicesLineAndItsDot() throws {
        func row(_ line: SmartLine) throws -> RootRow {
            try #require(SystemRows.rootRows(.healthy, smart: line).first { $0.kind == .smart })
        }
        let off = try row(SmartLine("Off"))
        #expect(off.value == "Off" && off.dot == nil)
        #expect(try row(SmartLine("Needs an API key", .warning)).dot == .amber)
        #expect(try row(SmartLine("Key rejected", .error)).dot == .red)
        #expect(try row(SmartLine("Haiku 5.5")).dot == nil)
    }
}

@MainActor @Suite struct SmartSettingsFieldTests {
    init() { _ = TestEnv.support }

    @Test func aValidModelIDIsAppliedWhenTheFieldIsLeft() {
        let calls = Calls()
        let m = model(state(), route: .smartModel, calls)
        m.smart.setModelIDText("claude-opus-4-1-20250805")
        #expect(calls.list.isEmpty, "typing alone sends nothing")
        m.setTextFocused(true)
        m.setTextFocused(false)
        #expect(calls.list == ["setModel claude-opus-4-1-20250805"])
        #expect(m.smart.modelIDDraft == nil)
    }

    @Test func anInvalidIDIsKeptOnScreenWithAMessageAndNeverApplied() {
        let calls = Calls()
        let m = model(state(), route: .smartModel, calls)
        m.smart.setModelIDText("opus 4")
        m.smart.commitDrafts()
        #expect(calls.list.isEmpty)
        #expect(m.smart.modelIDText == "opus 4" && m.smart.modelIDInvalid)
        #expect(m.smart.modelIDStatus == SmartLine("Not a valid ID", .error))
        m.smart.setModelIDText("opus")
        #expect(!m.smart.modelIDInvalid, "editing clears the message")
    }

    @Test func aTypedIDTheAPIDoesNotKnowSaysNotFoundNotNotValid() {
        var s = state()
        s.model = "claude-opus-9-9"
        s.problem = .modelNotFound
        let m = model(s, route: .smartModel)
        #expect(m.smart.modelIDText == "claude-opus-9-9")
        #expect(m.smart.modelIDStatus == SmartLine("Not found", .error))
        m.smart.setModelIDText("opus 4")
        m.smart.commitDrafts()
        #expect(m.smart.modelIDStatus == SmartLine("Not a valid ID", .error), "malformed input is told apart")
    }

    @Test func anEmptyIDChangesNothingAndTheSameIDIsNotSentAgain() {
        let calls = Calls()
        var s = state()
        s.model = "claude-custom-1"
        let m = model(s, route: .smartModel, calls)
        m.smart.setModelIDText("   ")
        m.smart.commitDrafts()
        m.smart.setModelIDText("claude-custom-1")
        m.smart.commitDrafts()
        #expect(calls.list.isEmpty)
    }

    @Test func leavingThePageDropsADraftThatWasNeverValid() {
        let m = model(state(), route: .smartModel)
        m.smart.setModelIDText("opus 4")
        m.perform(.back)
        #expect(m.smart.modelIDDraft == nil && !m.smart.modelIDInvalid)
    }

    @Test func theCommandsModelIsSavedWhenTheFieldIsLeftAndOnlyIfItChanged() {
        let calls = Calls()
        var s = state(.command, key: false, command: true)
        s.commandModel = "haiku"
        let m = model(s, calls)
        m.smart.setCommandModelText("haiku")
        m.smart.commitDrafts()
        #expect(calls.list.isEmpty, "unchanged")
        m.smart.setCommandModelText("sonnet")
        m.smart.commitDrafts()
        #expect(calls.list == ["setCommandModel sonnet"])
    }

    @Test func closingTheIslandCommitsWhatWasTyped() {
        let calls = Calls()
        let m = model(state(.command, key: false, command: true), calls)
        m.smart.setCommandModelText("opus")
        m.islandClosed()
        #expect(calls.list == ["setCommandModel opus"])
    }
}

// MARK: - Drawing

@MainActor private func render(_ model: SettingsModel, hover: SettingsAction? = nil) throws -> Shot {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    ui.hovered = hover.map { .settings($0) }
    let view = SettingsIslandFrame(model: model, ui: ui)
        .environment(\.bellhopSnapshot, true)
        .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage), scale: 1)
}

@MainActor @Suite struct SmartSettingsDrawingTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    @Test func consentAndPrivacyCopyFitsAtTheExpandedWidth() throws {
        func width(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> CGFloat {
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            return ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        let rows = SmartCopy.providerRows(SmartSettingsDemoState.commandReplacement.state)
        let replacement = try #require(rows.first { $0.provider == .command })
        let setup = try #require(replacement.setup)
        let activation = try #require(replacement.activation)
        let buttonsWidth = width(setup.label, size: 12, weight: .semibold)
            + width(activation.label, size: 12, weight: .semibold) + 2 * 24 + 6
        let disclosureWidth = Metrics.expandedWidth - SettingsGrid.markEdge - SettingsGrid.marginEdge - 8 - buttonsWidth
        #expect(width(replacement.disclosure, size: 11) <= disclosureWidth)

        let privacyWidth = Metrics.expandedWidth - 2 * SettingsGrid.marginEdge
        for row in SmartCopy.sent {
            #expect(width(row.title, size: 13) + 12 + width(row.detail, size: 11) <= privacyWidth, "\(row.title)")
        }
        for line in SmartCopy.sentFooter.split(separator: "\n") {
            #expect(width(String(line), size: 11) <= privacyWidth, "\(line)")
        }
        let privacyPage = SmartSentPage().frame(width: Metrics.expandedWidth).environment(\.bellhopSnapshot, true)
        #expect(NSHostingView(rootView: privacyPage).fittingSize.height <= SettingsLayout.smart)
    }

    @Test(arguments: SmartSettingsDemoState.allCases)
    func everyStateRendersAtItsPagesHeight(state: SmartSettingsDemoState) throws {
        let px = try render(state.makeModel(), hover: state.hover)
        let height = SettingsLayout.height(for: state.route)
        #expect(CGFloat(px.height) == notch.height + height, "\(state)")
        #expect(CGFloat(px.width) == Metrics.expandedWidth + 2 * ear, "\(state)")
    }

    @Test(arguments: [SmartSettingsDemoState.off, .ready, .tested, .command, .model, .modelList, .modelListFailed,
                      .modelKeyUnreadable, .modelKeyDenied, .sent])
    func aPageWithNothingWrongHasNoHueAtAll(state: SmartSettingsDemoState) async throws {
        let px = try render(state.makeModel(), hover: state.hover)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        #expect(found.isEmpty, "\(state): \(found.prefix(3))")
    }

    @Test(arguments: [SmartSettingsDemoState.needsKey, .rejected, .unreadableKey, .commandMissing, .modelBadID, .modelNotFound,
                      .commandTestFailed])
    func aProblemHasOnlyItsDotAsHue(state: SmartSettingsDemoState) async throws {
        let px = try render(state.makeModel(), hover: state.hover)
        let found = await px.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
        }
        let xs = found.map(\.x), ys = found.map(\.y)
        #expect(!found.isEmpty && xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "\(state): one dot")
    }

    @Test func theRootsSmartTileIsPurpleAndItsRejectedKeyAddsOneDot() async throws {
        let ear = ear
        let smartCenterY = notch.height + ExpectedSettingsRootTiles.smartTitles
        let ready = try render(SmartSettingsDemoState.rootReady.makeModel())
        #expect(ready.isColour(ear + 22, smartCenterY, "BF5AF2", tolerance: 3), "Smart Titles is purple")
        let tiles = ExpectedSettingsRootTiles.rects(ear: ear, notchHeight: notch.height)
        let rejected = try render(SmartSettingsDemoState.rootRejected.makeModel())
        let extra = await rejected.scan { shot in
            shot.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(shot.width), height: CGFloat(shot.height)), over: 24)
                .filter { p in !tiles.contains { $0.insetBy(dx: -1, dy: -1).contains(p) } }
        }
        try #require(!extra.isEmpty, "a visible dot")
        let xs = extra.map(\.x), ys = extra.map(\.y)
        #expect(xs.max()! - xs.min()! <= 7 && ys.max()! - ys.min()! <= 7, "one dot")
        #expect(abs(ys.min()! - smartCenterY) < 6, "on the Smart Titles row")
        #expect(xs.min()! > ear + 300, "beside the value")
    }

    @Test func theDemoStatesAreDistinctPicturesAndFileNames() {
        let names = SmartSettingsDemoState.allCases.map(\.fileName)
        #expect(Set(names).count == names.count)
        #expect(names.allSatisfy { $0.hasPrefix("settings-") })
    }
}
