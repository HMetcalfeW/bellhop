import AppKit
import BellhopSupport
import Foundation
import Testing
@testable import Bellhop

@MainActor @Suite struct NewTaskComposerTests {
    @Test func liveNewTaskEnablesNamedProfilesForAppleTerminalWindows() throws {
        _ = TestEnv.support
        let terminal = try #require(NewTaskSources.live().terminal)
        #expect(terminal.capabilities(for: .appleTerminal) ==
                TerminalCapabilities(installation: .supported, window: .supported, tab: .unverified, profiles: .supported))
        #expect(TerminalDriver.live().capabilities(for: .appleTerminal).profiles == .unverified)
    }

    @Test func unverifiedAppsStylesAndTabsHaveNoPickTargets() {
        let model = NewTaskModel()
        model.use(.init(terminal: terminal(verified: false) { _, _, _ in
            Issue.record("An unverified terminal option started profile discovery")
        }))
        let choices: [(NewTaskList, NewTaskListLayout.Row.Kind, NewTaskListLayout.Row.Kind)] = [
            (.terminal, .terminal(.appleTerminal), .terminal(.ghostty)),
            (.style, .profile(nil), .profile("Ocean")),
            (.location, .location(.window), .location(.tab)),
        ]
        for (list, offered, unsupported) in choices {
            model.toggleList(list)
            #expect(model.listLayout?.rows.map(\.kind) == [offered])
            #expect(model.listLayout?.status != nil)
            model.pick(unsupported)
            #expect(model.openList == list && model.destination == .default)
            model.pick(offered)
        }
        #expect(model.destinationSummary == "Terminal · New window · Default profile")
    }

    @Test func launchWithAnUntouchedDestinationKeepsTheDefaultWithoutDiscovery() {
        let model = NewTaskModel()
        model.use(.init(terminal: terminal { _, _, _ in
            Issue.record("Profile discovery ran without opening Terminal style")
        }))
        model.opened(sessions: [], history: [])
        model.finishChoosing(TestEnv.support)
        for list in [NewTaskList.terminal, .location] {
            model.toggleList(list)
            #expect(model.listLayout?.rows.count == 1)
            model.toggleList(list)
        }
        model.refreshProfiles()
        model.prompt = "Start the task"
        var destinations: [TerminalDestination] = []
        var completions = 0
        model.launch(using: { _, destination, reply in
            destinations.append(destination)
            reply(nil)
        }, didLaunch: { completions += 1 })
        #expect(destinations == [.default])
        #expect(completions == 1 && model.prompt.isEmpty)
    }

    @Test func chosenProfileHandsOffOneRequestForTheChosenFolder() throws {
        let folder = TestEnv.support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = folder.appendingPathComponent("launch", isDirectory: true)
        let hook = URL(fileURLWithPath: "/usr/bin/true")
        let prompt = "Start the task\nKeep this in the request"
        var discoveries = 0
        var deliveries: [[String]] = []
        let driver = terminal { executable, args, reply in
            #expect(executable == Jumper.osascript)
            if args == ["-e", TerminalDriver.profileNamesScript] {
                discoveries += 1
                reply(0, #"["Basic","Ocean"]"#)
                return
            }
            deliveries.append(args)
            do {
                let id = try #require(args.last?.split(separator: " ").last.flatMap { UUID(uuidString: String($0)) })
                #expect(args == ["-e", TerminalDriver.profileWindowScript, "--", "Ocean",
                                 TaskLauncher.command(hook: hook, id: id)])
                let request = try TaskLaunch.consume(id, in: spool)
                #expect(request.cwd == folder.path && request.prompt == prompt && request.harness == .claude)
                TaskLaunch.acknowledge(.started, for: id, in: spool)
                reply(0, "bellhop-dispatched")
            } catch {
                Issue.record(error)
                reply(1, "")
            }
        }
        let model = NewTaskModel()
        model.use(.init(terminal: driver))
        model.finishChoosing(folder)
        model.prompt = prompt
        model.toggleList(.style)
        try #require(model.listLayout?.rows.map(\.kind) == [.profile(nil), .profile("Basic"), .profile("Ocean")])
        model.pick(.profile("Ocean"))
        #expect(model.destinationSummary == "Terminal · New window · Ocean")
        var completions = 0
        model.launch(using: { request, destination, reply in
            TaskLauncher.start(request, destination: destination, driver: driver, hook: hook, directory: spool,
                               settle: 0, completion: reply)
        }, didLaunch: { completions += 1 })
        #expect(discoveries == 1 && deliveries.count == 1)
        #expect(completions == 1 && model.prompt.isEmpty && model.destination == .default)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).isEmpty)
    }

    @Test func coldTerminalAndDeniedDiscoveryKeepTheDraftAndOfferRetry() {
        var running = false
        var discoveries = 0
        let driver = TerminalDriver(isInstalled: { $0 == .appleTerminal }, terminalRunning: { running },
                                    profileWindowsVerified: true) { _, args, reply in
            discoveries += 1
            #expect(args == ["-e", TerminalDriver.profileNamesScript])
            reply(1, "Not authorized to send Apple events. (-1743)")
        }
        let model = NewTaskModel()
        model.use(.init(terminal: driver))
        model.finishChoosing(TestEnv.support)
        model.prompt = "Keep my draft"
        model.toggleList(.style)
        #expect(discoveries == 0)
        #expect(model.listLayout?.status?.text == TerminalDestinationError.terminalNotRunning.message)
        #expect(model.listLayout?.status?.actions == [.retryProfiles])

        running = true
        #expect(model.listLayout?.rows.map(\.kind) == [.profile(nil)])
        #expect(discoveries == 0)
        model.refreshProfiles()
        #expect(discoveries == 1)
        #expect(model.listLayout?.status?.text == TerminalDestinationError.automationDenied.message)
        #expect(model.listLayout?.status?.actions == [.retryProfiles])
        #expect(model.listLayout?.rows.map(\.kind) == [.profile(nil)])
        #expect(model.destination == .default && model.prompt == "Keep my draft" && model.folder == TestEnv.support.path)
    }

    @Test(arguments: [(SIGTERM, ""), (Int32(0), "not JSON")])
    func profileDiscoveryFailureKeepsTheSelectedProfileAndDraft(status: Int32, output: String) {
        var discoveries = 0
        let driver = terminal { _, args, reply in
            #expect(args == ["-e", TerminalDriver.profileNamesScript])
            discoveries += 1
            if discoveries == 2 { reply(status, output) }
            else { reply(0, #"["Ocean"]"#) }
        }
        let model = NewTaskModel()
        model.use(.init(terminal: driver))
        model.finishChoosing(TestEnv.support)
        model.prompt = "Keep my draft"
        model.toggleList(.style)
        model.pick(.profile("Ocean"))
        model.toggleList(.style)

        #expect(discoveries == 2)
        #expect(model.listLayout?.status?.text == "Couldn’t load Terminal profiles.")
        #expect(model.listLayout?.status?.actions == [.retryProfiles])
        #expect(model.listLayout?.rows.map(\.kind) == [.profile(nil)])
        #expect(model.destination == TerminalDestination(app: .appleTerminal, location: .window, profile: "Ocean"))
        #expect(model.prompt == "Keep my draft" && model.folder == TestEnv.support.path)

        model.refreshProfiles()
        #expect(discoveries == 3)
        #expect(model.listLayout?.status == nil)
        #expect(model.listLayout?.rows.filter(\.selected).map(\.kind) == [.profile("Ocean")])
    }

    @Test func aProfileNamedDefaultProfileHasADistinctLabelAndKeepsItsRawName() throws {
        let name = "Default profile"
        let namedLabel = "Named profile “Default profile”"
        let prefixedLabel = "Named profile “Named profile “Default profile””"
        let names = String(decoding: try JSONEncoder().encode([name, namedLabel, "Ocean"]), as: UTF8.self)
        let model = NewTaskModel()
        model.use(.init(terminal: terminal { _, _, reply in reply(0, names) }))
        model.finishChoosing(TestEnv.support)
        model.prompt = "Keep this draft"
        model.toggleList(.style)

        #expect(model.listLayout?.rows.map(\.name) == ["Default profile", namedLabel, prefixedLabel, "Ocean"])
        #expect(model.listLayout?.rows.filter(\.selected).map(\.kind) == [.profile(nil)])
        model.pick(.profile(name))
        #expect(model.terminalStyleTitle == namedLabel)
        #expect(model.destinationSummary == "Terminal · New window · \(namedLabel)")
        var dispatched: [TerminalDestination] = []
        model.launch(using: { _, destination, reply in
            dispatched.append(destination)
            reply(TerminalDestinationError.profileUnavailable.message)
        }, didLaunch: { Issue.record("The fixture refused launch") })
        #expect(dispatched == [TerminalDestination(app: .appleTerminal, location: .window, profile: name)])

        model.toggleList(.style)
        #expect(model.listLayout?.rows.filter(\.selected).map(\.kind) == [.profile(name)])
        model.pick(.profile(nil))
        #expect(model.destination == .default)
        #expect(model.destinationSummary == "Terminal · New window · Default profile")
        #expect(model.prompt == "Keep this draft")
    }

    @Test func aVanishedProfileOrDeniedAutomationKeepsTheDraftForAnExplicitRetry() throws {
        let terminalReplies: [(Int32, String, TerminalDestinationError)] = [
            (0, "bellhop-profile-unavailable", .profileUnavailable),
            (1, "Not authorized to send Apple events. (-1743)", .automationDenied),
        ]
        let missing = "Ocean's Blue"
        var deliveries: [[String]] = []
        let driver = terminal { _, args, reply in
            if args == ["-e", TerminalDriver.profileNamesScript] {
                reply(0, #"["Basic", "Ocean's Blue"]"#)
            } else {
                let index = deliveries.count
                deliveries.append(args)
                if index < terminalReplies.count {
                    let (exit, output, _) = terminalReplies[index]
                    reply(exit, output)
                } else {
                    reply(0, "bellhop-dispatched")
                }
            }
        }
        let model = NewTaskModel()
        model.use(.init(terminal: driver))
        model.finishChoosing(TestEnv.support)
        model.prompt = "Review the draft\nCheck the reset times"
        model.toggleList(.style)
        model.pick(.profile(missing))
        #expect(model.destinationSummary == "Terminal · New window · Ocean's Blue")
        let launch: NewTaskModel.Start = { request, destination, reply in
            #expect(request.cwd == TestEnv.support.path)
            #expect(request.prompt == "Review the draft\nCheck the reset times")
            driver.deliver("bellhop-hook launch \(UUID())", to: destination) { reply($0?.message) }
        }
        var successes = 0
        for (index, (_, _, error)) in terminalReplies.enumerated() {
            model.launch(using: launch) { successes += 1 }
            #expect(deliveries.count == index + 1)
            #expect(model.message == error.message)
            #expect(model.destination.profile == missing && !model.prompt.isEmpty)
        }
        model.launch(using: launch) { successes += 1 }
        #expect(deliveries.count == 3 && successes == 1)
        for args in deliveries {
            #expect(args.prefix(4) == ["-e", TerminalDriver.profileWindowScript, "--", missing])
        }
        #expect(model.destination == .default && model.prompt.isEmpty)
    }

    @Test func staleProfilesDoNotReplaceASelectionOrARecentDiscovery() throws {
        var replies: [(Int32, String) -> Void] = []
        let model = NewTaskModel()
        model.use(.init(terminal: terminal { _, _, reply in replies.append(reply) }))
        model.toggleList(.style)
        replies[0](0, #"["Ocean"]"#)
        model.pick(.profile("Ocean"))
        model.toggleList(.style)
        model.toggleList(.style)
        model.toggleList(.style)
        try #require(replies.count == 3)
        replies[2](0, #"["Basic"]"#)
        replies[1](0, #"["Ocean", "Pro"]"#)
        #expect(model.listLayout?.rows.map(\.kind) == [.profile(nil), .profile("Basic")])
        #expect(model.destination.profile == "Ocean")
        model.pick(.profile("Ocean"))
        #expect(model.openList == .style && model.destination.profile == "Ocean")
        model.pick(.profile(nil))
        #expect(model.openList == nil && model.destination == .default)
    }

    @Test func everyDiscoveredProfileIsReachableAcrossPages() throws {
        let names = (1...36).map { "Profile \($0)" }
        let json = String(decoding: try JSONEncoder().encode(names), as: UTF8.self)
        let model = NewTaskModel()
        model.use(.init(terminal: terminal { _, _, reply in reply(0, json) }))
        model.toggleList(.style)
        var shown: [String] = []
        for _ in 0..<3 {
            shown += model.listLayout?.rows.compactMap { if case .profile(let name) = $0.kind { name } else { nil } } ?? []
            model.turnProfilePage(1)
        }
        #expect(shown == names)
        #expect(model.listLayout?.status?.actions == [.profilePage(-1)])
        model.pick(.profile("Profile 36"))
        #expect(model.destination.profile == "Profile 36")
    }

    @Test func missingFolderAndUninstalledTerminalBothRefuseBeforeDispatch() {
        var installed = true
        let model = NewTaskModel()
        model.use(.init(terminal: terminal(isInstalled: { _ in installed }) { _, _, _ in
            Issue.record("A terminal command ran before validation")
        }))
        let folder = TestEnv.support.appendingPathComponent(UUID().uuidString)
        model.finishChoosing(folder)
        model.prompt = "Keep my draft"
        let refuse: NewTaskModel.Start = { _, _, _ in Issue.record("An unavailable destination launched") }
        model.launch(using: refuse, didLaunch: {})
        #expect(model.message == "The selected folder is unavailable. Choose another folder.")
        model.finishChoosing(TestEnv.support)
        installed = false
        model.launch(using: refuse, didLaunch: {})
        #expect(model.message == TerminalDestinationError.appUnavailable(.appleTerminal).message)
        #expect(model.prompt == "Keep my draft" && !model.launching)
    }

    @Test func doubleClickAndInFlightActivationNeverSubmitTwice() {
        let model = NewTaskModel()
        model.finishChoosing(TestEnv.support)
        model.prompt = "Keep this draft"
        var results: [(String?) -> Void] = []
        let launch: NewTaskModel.Start = { _, _, done in results.append(done) }
        model.launch(using: launch, didLaunch: {})
        model.launch(using: launch, didLaunch: {})
        #expect(results.count == 1)
        results.first?("Try again")
        let input = ClickInput(shown: .expanded, target: .newTask(.launch), clickCount: 2,
                               sinceOpen: nil, sinceSettingsChange: nil, sinceTargetChange: nil,
                               highlighted: nil, sinceApprovalChange: nil)
        #expect(InteractionPolicy.click(input) == .none, "the second click cannot retry a fast failure")
        model.launch(using: launch, didLaunch: {})
        #expect(results.count == 2)
        results.first?(nil)
        #expect(model.launching && model.prompt == "Keep this draft")
        results.last?(nil)
        #expect(!model.launching && model.prompt.isEmpty)
    }

    @Test func nativePromptReturnInsertsANewline() {
        let field = TaskPromptTextView(promptFrame: CGRect(x: 0, y: 0, width: 200, height: 54))
        field.string = "First line"
        field.setSelectedRange(NSRange(location: 10, length: 0))
        field.insertNewline(nil)
        #expect(field.string == "First line\n")
    }

    @Test func promptDispatchesEditShortcutsOnlyFromTheFirstResponder() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 200, height: 54)
        var actions: [Selector] = []
        let field = TaskPromptTextView(promptFrame: frame) { selector, _ in
            actions.append(selector)
            return true
        }
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = field
        try #require(window.makeFirstResponder(field))
        #expect(window.firstResponder === field)

        func event(_ key: String, modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: key,
                                         charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
        }

        for key in ["a", "c", "v", "x", "z"] {
            let shortcut = try event(key)
            #expect(field.performKeyEquivalent(with: shortcut))
        }
        #expect(actions == EditShortcut.allCases.map(\.selector))
        let optionSelect = try event("a", modifiers: [.command, .option])
        _ = field.performKeyEquivalent(with: optionSelect)
        #expect(actions.count == 5)

        try #require(window.makeFirstResponder(nil))
        let select = try event("a")
        _ = field.performKeyEquivalent(with: select)
        #expect(actions.count == 5)
    }

    private func terminal(verified: Bool = true, isInstalled: @escaping (TerminalDestination.App) -> Bool = { _ in true },
                          run: @escaping TaskLauncher.Runner) -> TerminalDriver {
        TerminalDriver(isInstalled: isInstalled, terminalRunning: { true },
                       profileWindowsVerified: verified, run: run)
    }
}
