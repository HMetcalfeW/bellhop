import AppKit
import BellhopSupport
import SwiftUI
import Testing
@testable import Bellhop

// The guide laid out live: the targets a click can reach and what VoiceOver finds for a row's button.

@MainActor
@Suite struct SetupViewTests {
    init() { _ = TestEnv.support }

    private final class Probe {
        var targets: [TargetFrame] = []
        var pressed: [IslandTarget] = []
    }

    @MainActor private final class Hosted {
        let probe = Probe()
        let host: NSHostingView<AnyView>
        let window: NSWindow
        private static let size = CGSize(width: 540, height: 220)

        init(_ guide: SetupGuide) {
            host = NSHostingView(rootView: Self.root(guide, probe))
            host.frame = CGRect(origin: .zero, size: Self.size)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func show(_ guide: SetupGuide) {
            host.rootView = Self.root(guide, probe)
            host.layoutSubtreeIfNeeded()
        }

        /// Gives the view main-queue turns until `done`. Bounded, so a missing element fails the
        /// expectation after it instead of waiting for ever.
        func settle(until done: () -> Bool) async {
            for _ in 0..<200 where !done() {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }

        private static func root(_ guide: SetupGuide, _ probe: Probe) -> AnyView {
            AnyView(SetupGuideView(guide: guide, ui: IslandUI())
                .frame(width: size.width, height: size.height, alignment: .top)
                .coordinateSpace(name: IslandSpace.name)
                .environment(\.bellhopSnapshot, true)
                .transformEnvironment(\.accessibilityEnabled) { $0 = true }
                .environment(\.islandPerform) { probe.pressed.append($0) }
                .onPreferenceChange(TargetFramesKey.self) { probe.targets = $0 })
        }

        var buttons: [AgentID] {
            probe.targets.compactMap {
                if case .setup(.connect(let agent)) = $0.target { agent } else { nil }
            }.sorted { $0.rawValue < $1.rawValue }
        }

        /// The accessibility element with this label, if VoiceOver can reach one.
        func element(_ label: String) -> NSObject? {
            var nodes = NSAccessibility.unignoredChildrenForOnlyChild(from: host).compactMap { $0 as? NSObject }
            var visited: Set<ObjectIdentifier> = []
            while let node = nodes.popLast() {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if value("accessibilityLabel", of: node) as? String == label { return node }
                if let children = value("accessibilityChildren", of: node) as? [Any] {
                    nodes += NSAccessibility.unignoredChildren(from: children).compactMap { $0 as? NSObject }
                }
            }
            return nil
        }

        private func value(_ name: String, of node: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }

        func isEnabled(_ node: NSObject) -> Bool? {
            (node as? NSAccessibilityProtocol)?.isAccessibilityEnabled()
                ?? (node.value(forKey: "accessibilityEnabled") as? Bool)
        }

        func role(_ node: NSObject) -> String? { value("accessibilityRole", of: node) as? String }

        /// Presses the element as VoiceOver does, and says what the island was asked to do.
        func press(_ node: NSObject) -> [IslandTarget] {
            probe.pressed = []
            _ = node.perform(NSSelectorFromString("accessibilityPerformPress"))
            return probe.pressed
        }
    }

    private func guide(claude: HookState? = nil, running: [AgentID: HookCommand] = [:]) -> SetupGuide {
        var inputs = SetupDemo.notConnected.inputs
        if let claude { inputs.hooks[.claude] = claude }
        inputs.running = running
        return SetupGuide(inputs)
    }

    /// Repair is the grey button and turns white while it connects, so its row changes style as well.
    @Test(arguments: [
        (HookState.counted(0, of: 13), "Connect Claude Code"),
        (HookState.counted(9, of: 13), "Repair Claude Code"),
    ])
    func aConnectingButtonStaysInTheTreeDisabledAndTakesNoClick(claude: HookState, label: String) async throws {
        let all: [AgentID] = [.agy, .claude, .codex]
        let others: [AgentID] = [.agy, .codex]
        let connectingLabel = "Connecting Claude Code"
        let view = Hosted(guide(claude: claude))
        await view.settle { view.buttons == all && view.element(label) != nil }
        #expect(view.buttons == all)
        let live = try #require(view.element(label))
        #expect(view.isEnabled(live) == true)
        #expect(view.role(live) == NSAccessibility.Role.button.rawValue)
        #expect(view.press(live) == [.setup(.connect(.claude))])

        view.show(guide(claude: claude, running: [.claude: .installing]))
        await view.settle { view.buttons == others && view.element(connectingLabel) != nil }
        #expect(view.buttons == others, "no frame for a click to land on")
        let connecting = try #require(view.element(connectingLabel))
        #expect(view.isEnabled(connecting) == false)
        #expect(view.press(connecting).isEmpty)
        #expect(connecting === live, "the same element, so VoiceOver stays on it")
        #expect(view.element(label) == nil)

        view.show(guide(claude: claude))
        await view.settle { view.buttons == all && view.element(label) != nil }
        #expect(view.buttons == all)
        #expect(view.element(label) === live)
    }
}
