import AppKit
import BellhopSupport
import Foundation
import SwiftUI
import Testing
@testable import Bellhop

// "Restart to apply" as drawn: every state renders at the island body's size, hue sits only in a
// failure's dot, a long title or folder never runs into the button, and only the rows and buttons
// that should be click targets are. The pages come from the demo states and fakes: no process starts.

private let notch = CGSize(width: 200, height: 37)
private let bodyWidth = Metrics.expandedWidth
private let pageHeight = AgentsSettingsView.height

/// Any one-to-one mapping will do: the view only registers frames and compares `ui.hovered`.
private func stub(_ action: AgentsAction) -> IslandTarget { .jump("agents:\(action)") }
private let stubTargets = AgentsTargets(map: stub)

private func notchUI() -> IslandUI {
    let ui = IslandUI()
    ui.notch = notch
    ui.mode = .expanded
    return ui
}

@MainActor private func render(_ model: AgentsSettingsModel, route: AgentsRoute = .home, scrollsToEnd: Bool = false) throws -> Shot {
    let ui = notchUI()
    let view = SettingsIslandFrame(ui: ui, route: .main, pageHeight: pageHeight) {
        VStack(spacing: 0) {
            Color.clear.frame(height: notch.height)
            AgentsSettingsView(model: model, ui: ui, route: route, targets: stubTargets, scrollsToEnd: scrollsToEnd)
                .frame(height: pageHeight)
        }
    }
    .environment(\.bellhopSnapshot, true)
    .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return Shot(try #require(renderer.cgImage, "the page did not render"))
}

@MainActor private func shot(_ state: AgentsDemoState) throws -> Shot {
    try render(.demo(state), route: state.route ?? .home)
}

/// The coloured pixels of a render, grouped into the dots they belong to.
private func dots(in px: Shot) -> [CGRect] {
    let found = px.chroma(in: CGRect(x: 0, y: 0, width: CGFloat(px.width), height: CGFloat(px.height)), over: 24)
    var boxes: [CGRect] = []
    for point in found {
        let cell = CGRect(x: point.x, y: point.y, width: 0, height: 0)
        if let index = boxes.firstIndex(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) {
            boxes[index] = boxes[index].union(cell)
        } else {
            boxes.append(cell)
        }
    }
    return boxes
}

private let restartShots: [AgentsDemoState] = [
    .restart, .restartCodex, .restartConfirm, .restartStopping, .restartDone, .restartFailedStop,
    .restartFailedResume, .restartLong, .choiceSavedStale,
]

// MARK: - Live hosting, for click targets

/// What a live page registers: every target frame and the list's visible region.
private final class LiveProbe {
    var targets: [TargetFrame] = []
    var region: CGRect?
    var window: NSWindow?

    func frame(_ action: AgentsAction) -> CGRect? { targets.first { $0.target == stub(action) }?.rect }
}

/// The page laid out live (a ScrollView, a lazy list), where targets and the list region register.
@MainActor private func live(_ model: AgentsSettingsModel) async throws -> LiveProbe {
    let probe = LiveProbe()
    let ui = notchUI()
    let size = CGSize(width: bodyWidth, height: notch.height + pageHeight)
    let view = VStack(spacing: 0) {
        Color.clear.frame(height: notch.height)
        AgentsSettingsView(model: model, ui: ui, route: .home, targets: stubTargets).frame(height: pageHeight)
    }
    .frame(width: size.width, height: size.height, alignment: .top)
    .coordinateSpace(name: IslandSpace.name)
    .environment(\.colorScheme, .dark)
    .onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 }
    .onPreferenceChange(ScrollRegionsKey.self) { probe.region = $0[.subMode] }
    let host = NSHostingView(rootView: AnyView(view))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    probe.window = window
    // The list region registers in the same layout pass as the targets, and every page state has one.
    try await mainActorWait { probe.region != nil }
    return probe
}

// MARK: - Rendering

@MainActor @Suite("AgentsRestartRender") struct AgentsRestartRenderTests {
    init() { _ = TestEnv.support }
    private let ear = Metrics.ear(.expanded)

    @Test("every restart shot renders at the island body's size", arguments: restartShots)
    func size(state: AgentsDemoState) throws {
        let px = try shot(state)
        #expect(CGFloat(px.width) == bodyWidth + 2 * ear, "\(state)")
        #expect(CGFloat(px.height) == notch.height + SettingsLayout.full, "\(state)")
    }

    @Test("every restart shot has a file name after settings- and a demo of its own")
    func shotNames() {
        for state in restartShots {
            #expect(state.fileName.hasPrefix("settings-agents-"), "\(state)")
        }
        #expect(Set(restartShots.map(\.fileName)).count == restartShots.count)
        #expect(AgentsDemoState.restartLong.fileName == "settings-agents-restart-long")
        #expect(AgentsDemoState.choiceSavedStale.fileName == "settings-agents-choice-saved-stale")
        #expect(AgentsDemoState.choiceSavedStale.route == .list(HarnessRowID("claude.model")))
        #expect(AgentsDemoState.restart.route == .home)
    }

    @Test("with no failure the list has no hue at all", arguments: [
        AgentsDemoState.restart, .restartCodex, .restartConfirm, .restartStopping, .restartDone, .restartLong,
        .choiceSavedStale,
    ])
    func noHue(state: AgentsDemoState) throws {
        let found = dots(in: try shot(state))
        #expect(found.isEmpty, "\(state): \(found.prefix(3))")
    }

    @Test("a failure has exactly one dot, in its severity's colour, at the start of its line",
          arguments: [(AgentsDemoState.restartFailedStop, Phase.attention.tintHex),
                      (.restartFailedResume, Phase.error.tintHex)])
    func oneDot(state: AgentsDemoState, hex: String) throws {
        let px = try render(.demo(state), scrollsToEnd: state.scrollsToEnd)
        let found = dots(in: px)
        try #require(found.count == 1, "\(state): \(found)")
        let dot = found[0]
        #expect(dot.width <= 7 && dot.height <= 7, "a 6 pt dot, not a block: \(dot)")
        #expect(px.isColour(dot.midX, dot.midY, hex, tolerance: 8), "\(state)")
        #expect(dot.minX < ear + 30, "at the row's text edge, x 20")
    }

    /// The mean brightness of the pixels in `rect`.
    private func mean(_ px: Shot, _ rect: CGRect) -> Double {
        let all = px.brightness(in: rect)
        return Double(all.reduce(0, +)) / Double(max(1, all.count))
    }

    /// The fill left of a button's words, in a render.
    private func fill(_ button: CGRect) -> CGRect {
        CGRect(x: ear + button.minX + 3, y: button.midY - 4, width: 6, height: 8)
    }

    @Test("the question's Restart is a primary button, an ordinary row's Restart is not")
    func confirmHasAPrimaryButton() async throws {
        let asking = try shot(.restartConfirm), rest = try shot(.restart)
        let askingPage = try await live(.demo(.restartConfirm)), restPage = try await live(.demo(.restart))
        let confirm = try #require(askingPage.frame(.confirmRestart))
        let plain = try #require(restPage.frame(.restart("demo-idle")))
        #expect(mean(asking, fill(confirm)) > 180, "black text on a white fill")
        #expect(mean(rest, fill(plain)) < 120, "a plain button is dark")
    }

    @Test("a busy row's Restart is drawn dimmer than an idle row's")
    func busyIsDim() async throws {
        let px = try shot(.restart)
        let probe = try await live(.demo(.restart))
        // The busy row is first, the idle one second, 48 pt apart; only the idle button is a target.
        let idle = try #require(probe.frame(.restart("demo-idle"))).offsetBy(dx: ear, dy: 0)
        let busy = idle.offsetBy(dx: 0, dy: -48)
        #expect(px.brightest(in: busy) > 60, "still readable")
        #expect(px.brightest(in: busy) < px.brightest(in: idle))
    }

    @Test("a long title and a long folder stay in their row and never run into the button")
    func longTextStopsShortOfTheButton() async throws {
        let px = try shot(.restartLong)
        let probe = try await live(.demo(.restartLong))
        let button = try #require(probe.frame(.restart("demo-long")), "the idle row has a Restart button")
        #expect(button.maxX + ear <= ear + 540 + 1)
        // The two rows' buttons line up: 48 pt apart. 8 pt of gap before each, across both text lines.
        for row in 0...1 {
            let top = button.minY - 10 + CGFloat(row) * 48
            let gap = CGRect(x: ear + button.minX - 8, y: top, width: 6, height: button.height + 20)
            #expect(px.brightest(in: gap) < 60, "row \(row): text ends before the button: \(gap)")
        }
    }

    @Test(arguments: [false, true])
    func aNarrowRestartRowKeepsTheEndingOnlyForAnIntactTitle(asking: Bool) throws {
        let prefix = "Check every change in the release notes and confirm the rollout for "
        func renderRow(title: String, shortened: Bool, suffix: String? = nil) throws -> Shot {
            let ending = suffix.map { " · \($0)" } ?? ""
            let question = asking ? AgentsRestartQuestion(text: "Restart \"\(title)\(ending)\"?", detail: "Restart in Terminal.") : nil
            let line = AgentsRestartLine(id: "restart", title: title, titleIsShortened: shortened, titleSuffix: suffix,
                                         place: "Claude Code", state: "Idle", dot: nil, quiet: false,
                                         buttons: [], question: question, spoken: title)
            let row = AgentsRestartRow(line: line, place: .only, ui: notchUI(), targets: stubTargets)
                .frame(width: asking ? 435 : 220)
                .environment(\.bellhopSnapshot, true)
                .environment(\.colorScheme, .dark)
            return Shot(try #require(ImageRenderer(content: row).cgImage))
        }

        let clippedAlpha = try renderRow(title: prefix + "Alpha…", shortened: true, suffix: "ttys001")
        let clippedOmega = try renderRow(title: prefix + "Omega…", shortened: true, suffix: "ttys001")
        let differentTerminal = try renderRow(title: prefix + "Alpha…", shortened: true, suffix: "ttys002")
        let intactAlpha = try renderRow(title: prefix + "Alpha…", shortened: false)
        let intactOmega = try renderRow(title: prefix + "Omega…", shortened: false)
        let headline = CGRect(x: 0, y: 0, width: CGFloat(clippedAlpha.width), height: CGFloat(clippedAlpha.height / 2))
        #expect(clippedAlpha.matches(headline, clippedOmega, headline))
        #expect(!clippedAlpha.matches(headline, differentTerminal, headline))
        #expect(!intactAlpha.matches(headline, intactOmega, headline))
    }
}

// MARK: - Targets

@MainActor @Suite("AgentsRestartTargets") struct AgentsRestartTargetsTests {
    init() { _ = TestEnv.support }

    @Test("an idle row's Restart is a target; a busy row's and an editor's are not")
    func overview() async throws {
        let probe = try await live(.demo(.restart))
        #expect(probe.frame(.restart("demo-idle")) != nil)
        #expect(probe.frame(.restart("demo-busy")) == nil, "busy: drawn dim, no target")
        #expect(probe.frame(.confirmRestart) == nil && probe.frame(.cancelRestart) == nil)
        let codex = try await live(.demo(.restartCodex))
        #expect(codex.frame(.restart("demo-codex")) != nil)
        #expect(codex.frame(.restart("demo-editor")) == nil, "the editor's session has no button at all")
    }

    @Test("asking replaces the row's button with Cancel and Restart, and nothing else is a Restart target")
    func asking() async throws {
        let probe = try await live(.demo(.restartConfirm))
        #expect(probe.frame(.cancelRestart) != nil && probe.frame(.confirmRestart) != nil)
        #expect(probe.frame(.restart("demo-idle")) == nil, "the row is the question now")
        let cancel = try #require(probe.frame(.cancelRestart)), confirm = try #require(probe.frame(.confirmRestart))
        #expect(cancel.maxX < confirm.minX, "Cancel, then Restart")
        #expect(abs(cancel.midY - confirm.midY) < 1)
    }

    @Test("a row that is stopping or restarted offers no button")
    func running() async throws {
        for state in [AgentsDemoState.restartStopping, .restartDone] {
            let probe = try await live(.demo(state))
            for id in ["demo-idle", "demo-done"] {
                for action in [AgentsAction.restart(id), .resumeAgain(id), .dismissRestart(id)] {
                    #expect(probe.frame(action) == nil, "\(state): \(action)")
                }
            }
        }
    }

    @Test("a stop that did not finish offers Restart again; a failed resume offers Resume Again and Dismiss")
    func failures() async throws {
        let stop = try await live(.demo(.restartFailedStop))
        #expect(stop.frame(.restart("demo-idle")) != nil)
        let resume = try await live(.demo(.restartFailedResume))
        #expect(resume.frame(.resumeAgain("demo-gone")) != nil)
        #expect(resume.frame(.dismissRestart("demo-gone")) != nil)
        #expect(resume.frame(.restart("demo-gone")) == nil, "nothing is left to stop")
    }

    @Test("the buttons are list rows: they scroll with the list and are clipped to its region")
    func inTheList() async throws {
        let probe = try await live(.demo(.restart))
        let region = try #require(probe.region)
        let button = try #require(probe.frame(.restart("demo-idle")))
        #expect(region.contains(CGPoint(x: button.midX, y: button.midY)))
        #expect(AgentsAction.restart("demo-idle").inList)
    }
}
