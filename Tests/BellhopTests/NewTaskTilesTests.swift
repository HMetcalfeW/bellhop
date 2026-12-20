import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bellhop
@testable import BellhopSupport

// The launcher's row of tiles comes from the agent registry: only an agent with a wire case and the
// registry's `launch` support is a live tile, and every other one is one dimmed note line under the
// row with its reason, named by no target.

private let notch = CGSize(width: 200, height: 37)

private func descriptor(_ name: String, launch: AgentDescriptor.Support?) -> AgentDescriptor {
    var support = Dictionary(uniqueKeysWithValues: AgentDescriptor.Feature.allCases.map { ($0, AgentDescriptor.Support.native) })
    support[.launch] = launch
    return AgentDescriptor(id: AgentID(rawValue: name.lowercased()), name: name, shortName: name, processModel: .ownProcess,
                           approvalTiming: nil, support: support)
}

private let futureDeclaring = descriptor("Future", launch: .native)
private let futureWithout = descriptor("Later", launch: .unsupported("not offered for Later yet"))
private let futureSilent = descriptor("Silent", launch: nil)

private final class TargetProbe {
    var targets: [TargetFrame] = []
    var renderedSnapshot: CGImage?
    func frame(_ action: NewTaskAction) -> CGRect? { targets.first { $0.target == .newTask(action) }?.rect }
}

/// The form laid out live, so the targets it registers are the ones a click or the keyboard can reach.
@MainActor private func hosted(_ model: NewTaskModel, renderSnapshot: Bool = false) async throws -> TargetProbe {
    let probe = TargetProbe()
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    let usage = TaskUsage(codexRoot: TestEnv.support, support: TestEnv.support, claudeStatus: .installed)
    let size = CGSize(width: Metrics.expandedWidth, height: notch.height + NewTaskView.height(unavailable: model.notes.count))
    let view = NewTaskView(ui: ui, model: model, usage: usage, now: Date(timeIntervalSince1970: 0))
        .frame(width: size.width, height: size.height, alignment: .top)
        .coordinateSpace(name: IslandSpace.name)
        .environment(\.bellhopSnapshot, true)
        .environment(\.colorScheme, .dark)
    let host = NSHostingView(rootView: view.onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 })
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    // The launch button is the last control drawn, so its target means the whole form has registered.
    try await mainActorWait { probe.frame(.launch) != nil }
    if renderSnapshot { probe.renderedSnapshot = ImageRenderer(content: view).cgImage }
    withExtendedLifetime((window, host)) {}
    return probe
}

/// Every harness a target names, sorted so the check does not depend on the order frames arrive in.
private func harnessTargets(_ probe: TargetProbe) -> [String] {
    probe.targets.compactMap {
        if case .newTask(.selectHarness(let harness)) = $0.target { harness.rawValue } else { nil }
    }.sorted()
}

@MainActor @Suite struct NewTaskTilesTests {
    init() { _ = TestEnv.support }

    // MARK: The model

    @Test func claudeAndCodexAreTheLiveTilesInRegistryOrder() {
        #expect(NewTaskModel().liveHarnesses == [.claude, .codex])
        #expect(NewTaskModel().liveHarnesses == TaskHarness.allCases)
    }

    @Test func antigravityIsOneNoteWithTheRegistryReason() throws {
        let notes = NewTaskModel().notes
        #expect(notes.map(\.id) == [.agy])
        let agy = try #require(notes.first)
        #expect(agy.text == "Antigravity · Not offered for Antigravity yet")
        #expect(agy.accessibilityValue == "Unavailable. Not offered for Antigravity yet")
        #expect(agy.agent == "Antigravity")
    }

    @Test func theDefaultHarnessIsStillClaudeAndSelectingStillWorksForBothLiveTiles() {
        let model = NewTaskModel()
        #expect(model.harness == .claude)
        for harness in model.liveHarnesses {
            model.select(harness)
            #expect(model.harness == harness)
        }
    }

    // MARK: A later agent

    @Test func aLaterAgentThatDeclaresLaunchIsANoteWithNotBuiltAndCannotBeSelected() throws {
        let model = NewTaskModel(roster: AgentDescriptor.all + [futureDeclaring])
        let note = try #require(model.notes.last)
        #expect(note.id == AgentID(rawValue: "future"))
        #expect(note.reason == AgentMenu.notBuilt)
        #expect(note.text == "Future · \(AgentMenu.notBuilt)")
        #expect(TaskHarness(rawValue: note.id.rawValue) == nil)
        #expect(model.liveHarnesses == [.claude, .codex])
    }

    @Test func aLaterAgentThatDoesNotDeclareLaunchShowsItsReason() throws {
        let model = NewTaskModel(roster: AgentDescriptor.all + [futureWithout, futureSilent])
        let later = try #require(model.notes.first { $0.id.rawValue == "later" })
        let silent = try #require(model.notes.first { $0.id.rawValue == "silent" })
        #expect(later.reason == "Not offered for Later yet")
        #expect(silent.reason == AgentMenu.notOffered)
        #expect(model.notes.map(\.id.rawValue) == ["agy", "later", "silent"], "roster order")
        #expect(model.liveHarnesses == [.claude, .codex])
    }

    @Test func aRosterWithoutAntigravityHasNoNotes() {
        let model = NewTaskModel(roster: [.claude, .codex])
        #expect(model.liveHarnesses == [.claude, .codex])
        #expect(model.notes.isEmpty)
    }

    @Test func theFormGrowsByOneLinePerUnavailableAgent() {
        let base = NewTaskView.height(unavailable: NewTaskModel(roster: [.claude, .codex]).notes.count)
        let shipped = NewTaskView.height(unavailable: NewTaskModel().notes.count)
        let more = NewTaskView.height(unavailable: NewTaskModel(roster: AgentDescriptor.all + [futureDeclaring]).notes.count)
        #expect(shipped - base == NewTaskView.noteHeight)
        #expect(more - shipped == NewTaskView.noteHeight)
        #expect(base == 356, "the closed composer fits the folder, prompt, agent and destination controls")
        #expect(NewTaskView.height == shipped, "the island sizes its panel for the shipped agents")
        #expect(NewTaskView.height(chooserOpen: true) - NewTaskView.height(chooserOpen: false) == NewTaskView.regionHeight)
    }

    // MARK: Launching is as before

    @Test func aLaunchRequestEncodesByteForByteAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let epoch = Date(timeIntervalSince1970: 0)
        func json(_ harness: TaskHarness, model: String? = nil, effort: String? = nil) throws -> String {
            let spec = TaskLaunch(harness: harness, cwd: "/work", prompt: "hello", model: model, effort: effort, now: epoch)
            return String(decoding: try encoder.encode(spec), as: UTF8.self)
        }
        #expect(try json(.claude) == #"{"created":0,"cwd":"\/work","harness":"claude","prompt":"hello","v":1}"#)
        #expect(try json(.codex, model: "gpt-6.2-sol", effort: "low")
            == #"{"created":0,"cwd":"\/work","effort":"low","harness":"codex","model":"gpt-6.2-sol","prompt":"hello","v":1}"#)
    }

    @Test func launchingStillBuildsTheRequestForTheSelectedLiveAgent() throws {
        let model = NewTaskModel(roster: AgentDescriptor.all + [futureDeclaring])
        model.finishChoosing(TestEnv.support)
        model.prompt = "hello"
        for harness in model.liveHarnesses {
            model.select(harness)
            var spec: TaskLaunch?
            var reply: (String?) -> Void = { _ in }
            model.launch { request, _, done in
                spec = request
                reply = done
            } didLaunch: {}
            #expect(spec?.harness == harness)
            reply(nil)
            model.prompt = "hello"
        }
    }

    // MARK: The rendered row

    @Test func theNoteRegistersNoTargetAndTheLiveTilesRegisterExactlyOne() async throws {
        let shipped = try await hosted(NewTaskModel())
        let liveOnly = try await hosted(NewTaskModel(roster: [.claude, .codex]))
        #expect(harnessTargets(shipped) == ["claude", "codex"])
        #expect(shipped.targets.count == liveOnly.targets.count, "the note added a target")
        #expect(shipped.targets.allSatisfy { if case .newTask = $0.target { true } else { false } })
    }

    @Test func aLaterAgentAddsNoTargetWhetherOrNotItDeclaresLaunch() async throws {
        let baseline = try await hosted(NewTaskModel(roster: [.claude, .codex]))
        let roster = AgentDescriptor.all + [futureDeclaring, futureWithout, futureSilent]
        let probe = try await hosted(NewTaskModel(roster: roster))
        #expect(harnessTargets(probe) == ["claude", "codex"])
        #expect(probe.targets.count == baseline.targets.count)
    }

    @Test func theKeyboardCanOnlyReachWhatIsRegisteredSoTheNoteIsUnreachable() async throws {
        let probe = try await hosted(NewTaskModel())
        let reachable = Set(probe.targets.map(\.target))
        #expect(reachable.contains(.newTask(.selectHarness(.claude))) && reachable.contains(.newTask(.selectHarness(.codex))))
        #expect(reachable.filter { if case .newTask(.selectHarness) = $0 { true } else { false } }.count == 2)
    }

    @Test func eachNoteLineMovesTheRestOfTheFormDownByOneLine() async throws {
        let none = try await hosted(NewTaskModel(roster: [.claude, .codex]))
        let one = try await hosted(NewTaskModel())
        let two = try await hosted(NewTaskModel(roster: AgentDescriptor.all + [futureDeclaring]))
        func y(_ probe: TargetProbe) throws -> CGFloat { try #require(probe.frame(.launch)).minY }
        #expect(try y(one) - y(none) == NewTaskView.noteHeight)
        #expect(try y(two) - y(one) == NewTaskView.noteHeight)
    }

    // MARK: Width

    @Test func theLiveTilesShareTheWholeRowAsTwoEqualTiles() async throws {
        let probe = try await hosted(NewTaskModel())
        let claude = try #require(probe.frame(.selectHarness(.claude)))
        let codex = try #require(probe.frame(.selectHarness(.codex)))
        let expected = (Metrics.expandedWidth - 2 * NewTaskView.horizontalInset - NewTaskView.tileSpacing) / 2
        #expect(expected == 256)
        #expect(abs(claude.width - expected) < 1 && abs(codex.width - expected) < 1)
        #expect(claude.height == 76 && codex.height == 76)
        let alone = try await hosted(NewTaskModel(roster: [.claude, .codex]))
        #expect(abs(try #require(alone.frame(.selectHarness(.claude))).width - claude.width) < 1,
                "an unavailable agent takes nothing from the tiles")
    }

    @Test func theFolderPrecedesAgentAndDestinationControlsInTheLayout() async throws {
        let probe = try await hosted(NewTaskModel())
        let folder = try #require(probe.frame(.folderList))
        let agent = try #require(probe.frame(.selectHarness(.claude)))
        let terminal = try #require(probe.frame(.destinationList(.terminal)))
        let style = try #require(probe.frame(.destinationList(.style)))
        let location = try #require(probe.frame(.destinationList(.location)))
        let launch = try #require(probe.frame(.launch))
        #expect(folder.maxY < agent.minY && agent.maxY < terminal.minY && terminal.maxY < launch.minY)
        #expect(terminal.maxX < style.minX && style.maxX < location.minX)
        #expect(location.maxX <= Metrics.expandedWidth - NewTaskView.horizontalInset)
    }

    @Test func theSnapshotPromptStartsAtTheTopOfItsEditor() async throws {
        let model = NewTaskModel()
        model.prompt = "MMMMMMMM"
        let probe = try await hosted(model, renderSnapshot: true)
        let folder = try #require(probe.frame(.folderList))
        let image = try #require(probe.renderedSnapshot)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let afterFolder = Int(folder.maxY.rounded(.up))
        let editorTop = try #require((afterFolder..<afterFolder + 54).first { y in
            (bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.alphaComponent ?? 0) > 0.9
        })
        let textColumns = (Int(folder.minX) + 12)..<(Int(folder.minX) + 100)
        let textTop = try #require((editorTop..<editorTop + 40).first { y in
            textColumns.contains { x in
                (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.45
            }
        })
        // The AppKit editor uses a 7 pt top inset, plus the font's space above the glyph.
        #expect((7...14).contains(textTop - editorTop))
    }
}
