import AppKit
import BellhopSupport
import CoreImage
import os
import SwiftUI

/// `Bellhop --snapshot <dir>` renders each island state over a fake menu bar to PNG, for design
/// review without needing screen-recording permission. Harness icons use the fallback glyphs;
/// `--local-icons` reads the icons installed on this Mac instead (never commit those).
enum Snapshot {
    // The simulated menu bar shows Friday at 11:24 UTC.
    static let fixtureDate = Date(timeIntervalSince1970: 1_800_012_240)

    struct Shot {
        var name: String
        var store: SessionStore
        var history: HistoryStore
        var mode: IslandMode
        var peek: String? = nil
        var hover: IslandTarget? = nil
        var historyOpen = false
        var freezeBeforeQuestion = false
        /// Sessions drawn with their details open.
        var openDetails: [String] = []
        var showsJumpHints = false
        var recovery: JumpIssue? = nil
        var recentRecovery = false
        var finderQuery: String? = nil
        var questions: QuestionFocusSnapshot? = nil
        var newTask = false
        var settings: SettingsDemoState? = nil
        fileprivate var usage: UsageDemo? = nil
        var setup: SetupDemo? = nil
        fileprivate var newTaskUsage: UsageDemo = .fresh
        var newTaskState: NewTaskDemo = .codexDefault
        var tree: AgentTreeDisclosure? = nil
        var referenceDate = Snapshot.fixtureDate
        var notices: [StatusNotice] = []
        var approval: ApprovalDemo? = nil
        var placement: IslandPlacement? = nil
        var appearance: AppearancePreferences = .classic
        var signals: SignalDemo? = nil
        var privacy: IslandPrivacy = .details

        func approvalDisplay() -> ApprovalDisplay {
            approval?.display(sessions: store.ordered, at: referenceDate) ?? ApprovalDisplay()
        }

        @MainActor func island(ui: IslandUI, external: ExternalNoticeStore? = nil) -> IslandView {
            IslandView(store: store, history: history, externalStore: external, ui: ui, referenceDate: referenceDate)
        }

        @MainActor func prepareUsage(_ ui: IslandUI, support: URL = Snapshot.demoRoot) {
            guard let usage else { return }
            ui.newTaskModel = NewTaskModel()
            ui.taskUsage = Snapshot.demoUsage(usage, now: referenceDate, support: support)
            ui.usagePage = { usage, now, _ in
                AnyView(UsagePanel(usage: usage, now: now))
            }
        }
    }

    static func run(dir: String, localIcons: Bool = CommandLine.arguments.contains("--local-icons"),
                    agentTreeFixture: (Date) throws -> SessionStore = { try demoAgentTreeStore(now: $0) }) throws {
        try MainActor.assumeIsolated {
            let referenceDate = fixtureDate
            let (shots, full, recent) = try fixtures(now: referenceDate, agentTreeFixture: agentTreeFixture)
            let out = URL(fileURLWithPath: dir, isDirectory: true)
            let signalSupport = FileManager.default.temporaryDirectory
                .appendingPathComponent("bellhop-snapshot-signals-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: signalSupport) }
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            for old in ["4-empty-no-hooks.png"] { try? FileManager.default.removeItem(at: out.appendingPathComponent(old)) }

            configureIcons(localIcons: localIcons)
            RowLabels.clockTimeZone = TimeZone(identifier: "UTC")!
            RowLabels.clockLocale = Locale(identifier: "en_US")
            RowLabels.dayTimeZone = RowLabels.clockTimeZone
            RowLabels.dayLocale = RowLabels.clockLocale

            for shot in shots {
                let ui = IslandUI(appearance: IslandAppearance(shot.appearance))
                ui.notch = shot.placement?.notch ?? shot.approval?.notch ?? CGSize(width: 200, height: 37)
                ui.hasNotch = shot.placement?.hasNotch ?? true
                ui.mode = shot.mode
                ui.privacy = shot.privacy
                ui.showsJumpHints = shot.showsJumpHints
                ui.peekID = shot.peek
                if let approval = shot.approval {
                    ui.approval = shot.approvalDisplay()
                    if shot.mode == .peek { ui.permissionNotification = ui.approval.open }
                    if approval.isNotificationReview { ui.permissionReview = ui.approval.open }
                }
                ui.peekGeneration = 1
                ui.hovered = shot.hover
                for notice in shot.notices { ui.notices.raise(notice) }
                ui.historyOpen = shot.historyOpen
                for id in shot.openDetails {
                    if let session = shot.store.sessions[id] {
                        ui.sessionDetails[id] = SessionDetailLayout(session: session, now: referenceDate)
                    }
                }
                ui.setup = shot.setup.map { SetupGuide($0.inputs) }
                if let tree = shot.tree { ui.agentTree = tree }
                if let query = shot.finderQuery {
                    ui.finderOpen = true
                    ui.finderQuery = query
                    ui.newTaskModel = NewTaskModel()
                }
                shot.questions?.prepare(ui, store: shot.store, now: referenceDate)
                shot.prepareUsage(ui)
                if shot.newTask {
                    ui.newTaskOpen = true
                    ui.newTaskModel = .demo(shot.newTaskState)
                    ui.taskUsage = demoUsage(shot.newTaskUsage, now: referenceDate)
                }
                if let settings = shot.settings {
                    ui.settingsOpen = true
                    ui.settingsModel = .demo(settings)
                }
                let external = shot.signals?.prepare(ui, sessions: shot.store, now: referenceDate, support: signalSupport)
                let sessions = shot.store.ordered
                if let issue = shot.recovery,
                   let id = shot.recentRecovery ? shot.history.entries.first?.id : sessions.first?.id {
                    ui.jumpRecovery = JumpRecovery(sessionID: id, issue: issue, isRecent: shot.recentRecovery)
                }
                if shot.freezeBeforeQuestion {
                    let before = sessions.map { session in
                        var row = session
                        if row.id == "d2" { row.phase = .working; row.attention = nil }
                        return row
                    }
                    ui.frozen = FrozenOrder(Metrics.groups(before), agentTree: ui.agentTree, now: referenceDate)
                }
                let hist = Metrics.historyShown(shot.history, sessions)
                let island = shot.island(ui: ui, external: external)
                let externalSnapshot = external?.activeSnapshot()
                let signals = PinnedSignals.make(ui, snapshot: externalSnapshot)
                let brief = ReturnBriefPresentation.make(ui, store: shot.store, snapshot: externalSnapshot)
                let mode = Metrics.mode(ui, sessions, externalNotices: externalSnapshot?.notices ?? [])
                let frame = Metrics.frameSize(mode, ui, sessions, hist,
                                              now: referenceDate, signals: signals, brief: brief)
                let w: CGFloat = 760
                let h = max(90, frame.height + 60)
                let view = ZStack(alignment: .top) {
                    Backdrop(notch: ui.notch, hasNotch: ui.hasNotch).frame(width: w, height: h)
                    island.frame(width: w, height: h, alignment: .top)
                }
                .frame(width: w, height: h)
                .environment(\.colorScheme, .dark)
                .environment(\.bellhopSnapshot, true)
                write(view.environment(\.bellhopSnapshotContrast, shot.approval == .contrast),
                      out.appendingPathComponent("\(shot.name).png"))
            }
            write(MarkSheet().environment(\.bellhopSnapshot, true), out.appendingPathComponent("8-mark-sheet.png"))
            writeLegend(out)
            writeSettingsShots(out)
            writeStatusItemShots(out, full: full, recent: recent, now: referenceDate)
            writeApprovalStatusItemShot(out, now: referenceDate)
            writeApprovalStatusItemShot(out, privacy: .countsOnly, now: referenceDate)
            writeSessionDetailShots(out, now: referenceDate)
            writeGlanceShots(out, now: referenceDate, support: signalSupport.appendingPathComponent("glance"))
            writeUsagePanelShots(out, now: referenceDate)
            writeStorageShots(out, now: referenceDate)
            writeAppearanceShots(out, now: referenceDate)
            print("Wrote snapshots to \(out.path)")
        }
    }

    static func fixtures(now referenceDate: Date = fixtureDate, root: URL = demoRoot,
                         agentTreeFixture: (Date) throws -> SessionStore = { try demoAgentTreeStore(now: $0) })
        throws -> (shots: [Shot], full: SessionStore, recent: HistoryStore) {
        let agentTree = try agentTreeFixture(referenceDate)
        let waitingTree = try demoAgentTreeStore(now: referenceDate, wait: .live)
        let staleWaitingTree = try demoAgentTreeStore(now: referenceDate, wait: .possiblyStale)
        let full = demoStore(now: referenceDate)
        let followUps = demoStore(now: referenceDate)
        for id in ["d1", "d3"] {
            if let context = followUps.sessionContext(for: id) {
                followUps.setFollowUp(true, for: id, context: context)
            }
        }
        let working = demoStore(only: ["d1"], now: referenceDate)
        let empty = inlineStore(now: referenceDate)
        let history = HistoryStore(preview: demoHistory(now: referenceDate))
        let noHistory = HistoryStore(preview: [])
        let recent = HistoryStore(preview: Array(demoHistory(now: referenceDate).prefix(5)))
        let longTitles = demoLongTitleStore(now: referenceDate, root: root)
        let longHistory = HistoryStore(preview: demoLongHistory(now: referenceDate))
        let gitContext = demoGitContextStore(root: root, now: referenceDate)
        let checks = demoPullRequestChecksStore(now: referenceDate, root: root)
        let openedPulls = demoOpenedPullRequestsStore(now: referenceDate, root: root)
        let sameFolder = demoSameFolderStore(now: referenceDate)
        let antigravity = demoAntigravityStore(now: referenceDate)
        let smart = demoSmartStore(now: referenceDate)
        var shots = [
            Shot(name: "0-idle-notch", store: empty, history: noHistory, mode: .collapsed),
            Shot(name: "1-collapsed", store: full, history: history, mode: .collapsed),
            Shot(name: "2-peek-question", store: full, history: history, mode: .peek, peek: "d2"),
            Shot(name: "3-expanded", store: full, history: recent, mode: .expanded),
            Shot(name: "3-expanded-keyboard", store: full, history: recent, mode: .expanded, showsJumpHints: true),
            Shot(name: "3-expanded-distinct-folder-paths", store: demoMatchingFolders(now: referenceDate), history: noHistory, mode: .expanded),
            Shot(name: "3-expanded-long-folder-paths", store: demoLongFolders(now: referenceDate), history: noHistory, mode: .expanded),
            Shot(name: "3-expanded-same-folder", store: sameFolder, history: noHistory, mode: .expanded),
            Shot(name: "3-expanded-history-shown", store: full, history: recent, mode: .expanded, historyOpen: true),
            Shot(name: "3-expanded-antigravity", store: antigravity, history: noHistory, mode: .expanded),
            Shot(name: "3-expanded-hover", store: full, history: recent, mode: .expanded, hover: .jump("d3")),
            Shot(name: "3-expanded-hover-dismiss", store: full, history: recent, mode: .expanded, hover: .dismiss("d3")),
            Shot(name: "4-empty-history", store: empty, history: history, mode: .expanded),
            Shot(name: "4-empty-history-shown", store: empty, history: history, mode: .expanded, historyOpen: true),
            Shot(name: "5-empty-no-hooks", store: empty, history: noHistory, mode: .expanded),
            Shot(name: "5-empty-hooks-focus", store: empty, history: noHistory, mode: .expanded, hover: EmptyLine.hooksTarget),
            Shot(name: "6-collapsed-quiet", store: demoQuietStore(now: referenceDate), history: history, mode: .collapsed),
            Shot(name: "3-expanded-frozen-question", store: full, history: recent, mode: .expanded, hover: .jump("d2"), freezeBeforeQuestion: true),
            Shot(name: "7-expanded-working-only", store: working, history: noHistory, mode: .expanded),
            Shot(name: "7-expanded-background-work", store: demoBackgroundWork(now: referenceDate), history: noHistory, mode: .expanded),
            Shot(name: "10-expanded-long-title", store: longTitles, history: longHistory, mode: .expanded, historyOpen: true),
            Shot(name: "11-peek-long-title", store: longTitles, history: noHistory, mode: .peek, peek: "l1"),
            Shot(name: "11-peek-same-folder-long-title", store: sameFolder, history: noHistory, mode: .peek, peek: "f3"),
            Shot(name: "12-recent-recovery", store: full, history: recent, mode: .expanded,
                 recovery: .codexCommandMissing, recentRecovery: true),
            Shot(name: "11-jump-recovery-closed", store: full, history: recent, mode: .expanded, recovery: .codexTerminalClosed),
            Shot(name: "11-jump-recovery-no-terminal", store: full, history: recent, mode: .expanded, recovery: .codexNoTerminal),
            Shot(name: "11-jump-recovery-unknown", store: full, history: recent, mode: .expanded, recovery: .codexTabNotFound),
            Shot(name: "11-jump-recovery-denied", store: full, history: recent, mode: .expanded, recovery: .automationDenied),
            Shot(name: "12-session-finder", store: full, history: history, mode: .expanded, finderQuery: "site"),
            Shot(name: "12-session-finder-questions", store: demoStore(questionBatch: true, now: referenceDate), history: history,
                 mode: .expanded, finderQuery: "is:question "),
            Shot(name: "12-session-finder-follow-ups", store: followUps, history: history,
                 mode: .expanded, finderQuery: SessionMatch.followUpFilter + " "),
            Shot(name: "12-session-finder-recovery", store: full, history: history, mode: .expanded,
                 recovery: .automationDenied, finderQuery: "site"),
            Shot(name: "settings-clip-recovery", store: full, history: history, mode: .expanded,
                 recovery: .codexTerminalClosed, settings: .clip),
            Shot(name: "15-expanded-git-context", store: gitContext, history: noHistory, mode: .expanded),
            Shot(name: "15-peek-long-branch", store: gitContext, history: noHistory, mode: .peek, peek: "g4"),
            Shot(name: "15-expanded-pr-checks", store: checks, history: noHistory, mode: .expanded,
                 openDetails: ["g1", "g2", "g3", "g4"]),
            Shot(name: "15-peek-pr-checks", store: checks, history: noHistory, mode: .peek, peek: "g3"),
            Shot(name: "12-session-finder-pr-checks", store: checks, history: noHistory, mode: .expanded,
                 finderQuery: "checks"),
            Shot(name: "15-expanded-opened-prs", store: openedPulls, history: noHistory, mode: .expanded,
                 openDetails: ["o1", "o2", "o3"]),
        ] + SetupDemo.allCases.map {
            Shot(name: $0.fileName, store: empty, history: $0.hasHistory ? history : noHistory, mode: .expanded,
                 hover: $0.hover, setup: $0)
        } + [
            // A session that has started and not been prompted is quiet, so the first one peeks once.
            Shot(name: "5-setup-first-session-peek", store: demoStore(only: ["d5"], now: referenceDate), history: history, mode: .peek, peek: "d5"),
            Shot(name: "16-collapsed-notice", store: empty, history: noHistory, mode: .collapsed,
                 notices: [.restartAfterUpdate]),
            Shot(name: "16-collapsed-notice-sessions", store: full, history: history, mode: .collapsed,
                 notices: [.restartAfterUpdate]),
            Shot(name: "16-notice-update", store: full, history: recent, mode: .expanded, notices: [.restartAfterUpdate]),
            Shot(name: "16-notice-update-hover", store: full, history: recent, mode: .expanded,
                 hover: .notice(.restart), notices: [.restartAfterUpdate]),
            Shot(name: "16-notice-socket", store: empty, history: noHistory, mode: .expanded,
                 notices: [.eventSocketFailed(reason: "No permission to create Bellhop's socket.")]),
            Shot(name: "16-notice-different-version", store: working, history: noHistory, mode: .expanded,
                 notices: [.restartAfterDifferentVersion]),
            Shot(name: "16-notices-both", store: working, history: noHistory, mode: .expanded,
                 notices: [.eventSocketFailed(reason: "No permission to create Bellhop's socket."), .restartAfterUpdate]),
            Shot(name: "16-collapsed-notice-app-update", store: full, history: history, mode: .collapsed,
                 notices: [updateNotice(.available(updateOffer))]),
            Shot(name: "16-notice-app-update-available", store: full, history: recent, mode: .expanded,
                 notices: [updateNotice(.available(updateOffer))]),
            Shot(name: "16-notice-app-update-available-hover", store: full, history: recent, mode: .expanded,
                 hover: .notice(.update(.install(updateOffer))), notices: [updateNotice(.available(updateOffer))]),
            Shot(name: "16-notice-app-update-downloading", store: full, history: recent, mode: .expanded,
                 notices: [updateNotice(.downloading("0.3.1", fraction: 0.42))]),
            Shot(name: "16-notice-app-update-installing", store: full, history: recent, mode: .expanded,
                 notices: [updateNotice(.installing("0.3.1"))]),
            Shot(name: "16-notice-app-update-failed", store: full, history: recent, mode: .expanded,
                 notices: [updateNotice(.failed(.unreachable))]),
            Shot(name: "16-notice-app-update-long", store: full, history: recent, mode: .expanded,
                 notices: [updateNotice(.available(longUpdateOffer))]),
            Shot(name: "17-expanded-smart-titles", store: smart, history: noHistory, mode: .expanded),
            Shot(name: "17-peek-smart-summary", store: smart, history: noHistory, mode: .peek, peek: "m2"),
            Shot(name: "17-peek-smart-long-title", store: smart, history: noHistory, mode: .peek, peek: "m4"),
        ]
        let realNotch = DisplayGeometry.placement(on: DisplayInfo(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656))
        let flat = DisplayGeometry.placement(on: DisplayInfo(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 958)))
        let failure = demoStore(only: ["d6"], now: referenceDate)
        let ready = demoStore(only: ["d3"], now: referenceDate)
        let stale = demoStore(only: ["d1"], now: referenceDate.addingTimeInterval(-SessionReadout.staleAfter))
        shots += [
            Shot(name: "18-collapsed-working-real-notch", store: working, history: noHistory,
                 mode: .collapsed, placement: realNotch),
            Shot(name: "18-collapsed-ready-real-notch", store: ready, history: noHistory,
                 mode: .collapsed, placement: realNotch),
            Shot(name: "18-collapsed-stale-real-notch", store: stale, history: noHistory,
                 mode: .collapsed, placement: realNotch),
            Shot(name: "18-collapsed-update-idle-real-notch", store: empty, history: noHistory,
                 mode: .collapsed, notices: [updateNotice(.available(updateOffer))], placement: realNotch),
            Shot(name: "18-collapsed-update-busy-real-notch", store: ApprovalDemo.queue.store(now: referenceDate), history: noHistory,
                 mode: .collapsed, notices: [updateNotice(.available(updateOffer))], approval: .queue,
                 placement: realNotch, signals: .pinned),
            Shot(name: "18-decision-bell-real-notch", store: ApprovalDemo.queue.store(now: referenceDate), history: noHistory,
                 mode: .collapsed, approval: .queue, placement: realNotch,
                 appearance: AppearancePreferences(palette: .glacier, finish: .rim)),
            Shot(name: "18-decision-peek-no-notch", store: full, history: noHistory, mode: .peek, peek: "d2",
                 placement: flat, appearance: AppearancePreferences(palette: .ember, finish: .mist)),
            Shot(name: "18-failed-collapsed", store: failure, history: noHistory, mode: .collapsed),
            Shot(name: "18-failed-peek", store: failure, history: noHistory, mode: .peek, peek: "d6"),
            Shot(name: "counts-only-collapsed", store: full, history: history, mode: .collapsed,
                 placement: realNotch, privacy: .countsOnly),
            Shot(name: "counts-only-expanded", store: full, history: history, mode: .expanded,
                 placement: realNotch, appearance: AppearancePreferences(palette: .dune), privacy: .countsOnly),
        ]
        shots += newTaskShots(store: full, history: history)
        shots += agentTreeShots(store: agentTree, waitingStore: waitingTree, staleWaitingStore: staleWaitingTree,
                                history: noHistory, referenceDate: referenceDate)
        var claudeTree = AgentTreeDisclosure()
        claudeTree.toggleSession("d1")
        claudeTree.toggleDetail("a2", in: "d1")
        shots.append(Shot(name: "15-claude-agents", store: working, history: noHistory, mode: .expanded,
                          tree: claudeTree))
        shots += UsageDemo.allCases.map {
            Shot(name: "14-expanded-usage-\($0.rawValue)", store: empty, history: noHistory, mode: .expanded, usage: $0)
        }
        shots += questionFocusShots(now: referenceDate, history: noHistory, placement: realNotch)
        shots += ApprovalDemo.allCases.map {
            Shot(name: $0.fileName, store: $0.store(now: referenceDate), history: noHistory, mode: $0.mode, peek: $0.peek,
                 hover: $0.hover, notices: $0.notices, approval: $0)
        }
        shots.append(Shot(name: "17-approval-codex-network-gradient",
                          store: ApprovalDemo.codexNetwork.store(now: referenceDate), history: noHistory,
                          mode: .expanded, approval: .codexNetwork,
                          appearance: AppearancePreferences(palette: .dune)))
        shots += SignalDemo.allCases.map {
            Shot(name: $0.fileName, store: inlineStore(now: referenceDate), history: noHistory, mode: $0.mode,
                 referenceDate: referenceDate, signals: $0)
        }
        shots.append(Shot(name: "19-signals-hidden-during-approval", store: ApprovalDemo.longTitle.store(now: referenceDate),
                          history: noHistory, mode: .expanded, approval: .longTitle, signals: .pinned))
        let workerReview = try workerPermissionReviewShot(now: referenceDate, placement: realNotch)
        shots.append(workerReview)
        var workerPeek = workerReview
        workerPeek.name += "-peek"
        workerPeek.mode = .peek
        workerPeek.peek = workerReview.store.ordered.first?.id
        shots.append(workerPeek)
        shots.append(try workerPermissionReviewShot(now: referenceDate, placement: realNotch, collapsed: true))
        for index in shots.indices { shots[index].referenceDate = referenceDate }
        return (shots, full, recent)
    }

    private static func questionFocusShots(now: Date, history: HistoryStore, placement: IslandPlacement) -> [Shot] {
        let palettes: [AppearancePreferences.Palette] = [.classic, .dune, .focus]
        let standard = palettes.map { palette in
            Shot(name: "20-questions-\(palette.rawValue)", store: QuestionFocusSnapshot.store(now: now),
                 history: history, mode: .expanded, questions: .standard, referenceDate: now,
                 appearance: AppearancePreferences(palette: palette))
        }
        let narrow = Shot(name: "20-questions-narrow-excerpt", store: QuestionFocusSnapshot.store(now: now, long: true),
                          history: history, mode: .expanded, questions: .excerpt, referenceDate: now,
                          appearance: AppearancePreferences(palette: .dune))
        let wide = Shot(name: "20-questions-wide-excerpt", store: QuestionFocusSnapshot.store(now: now, long: true),
                        history: history, mode: .expanded, questions: .wideExcerpt, referenceDate: now)
        let recovery = Shot(name: "20-questions-recovery", store: QuestionFocusSnapshot.store(now: now, long: true),
                            history: history, mode: .expanded, questions: .recovery, referenceDate: now,
                            appearance: AppearancePreferences(palette: .dune))
        let empty = Shot(name: "20-questions-empty", store: inlineStore(now: now),
                         history: history, mode: .expanded, questions: .empty, referenceDate: now)
        let mixed = QuestionFocusSnapshot.staleStore(now: now)
        let stale = Shot(name: "20-questions-possibly-stale", store: mixed, history: history, mode: .expanded,
                         questions: .possiblyStale, referenceDate: now, placement: placement)
        let finder = Shot(name: "12-session-finder-possibly-stale", store: mixed, history: history, mode: .expanded,
                          finderQuery: "is:question ", referenceDate: now, placement: placement)
        let ended = Shot(name: "20-questions-ended", store: QuestionFocusSnapshot.store(now: now),
                         history: history, mode: .expanded, questions: .ended, referenceDate: now)
        let index = Shot(name: "20-questions-index", store: QuestionFocusSnapshot.store(now: now, long: true),
                         history: history, mode: .expanded, questions: .index, referenceDate: now)
        let longTitle = Shot(name: "20-questions-long-title",
                             store: QuestionFocusSnapshot.staleStore(now: now, title: QuestionFocusSnapshot.longTitle),
                             history: history, mode: .expanded, questions: .possiblyStaleIndex, referenceDate: now)
        return standard + [narrow, wide, recovery, empty, stale, ended, index, longTitle, finder]
    }

    /// Off unless `--local-icons`, so committed screenshots never carry a third-party logo.
    @MainActor static func configureIcons(localIcons: Bool, icons: AgentIcons = .shared) {
        icons.enabled = localIcons
        if localIcons { for agent in ["claude", "codex", "agy"] { icons.resolveNow(agent: agent) } }
    }

    static let updateOffer = UpdateOffer(version: "0.3.1")
    // Match the restore verifier's 64-byte version limit.
    static let longUpdateOffer = UpdateOffer(version: "12345678901234567890.123456789012345678901.123456789012345678901")

    /// The updater's notice for a phase in a shot; every phase used here has one.
    static func updateNotice(_ phase: UpdatePhase) -> StatusNotice {
        StatusNotice.appUpdate(for: phase)!
    }

    @MainActor static func write(_ view: some View, _ url: URL) {
        guard let img = render(view) else { return }
        writeCG(img, url)
    }

    @MainActor static func render(_ view: some View, scale: CGFloat = 2) -> CGImage? {
        let renderer = ImageRenderer(content: view.environment(\.displayScale, scale))
        renderer.scale = scale
        return renderer.cgImage
    }

    static func writeCG(_ img: CGImage, _ url: URL) {
        guard let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }

    // Deuteranopia, Machado et al. 2009 (severity 1), applied in linear RGB.
    private static let deuteranopiaRed = SIMD3(0.367322, 0.860646, -0.227968)
    private static let deuteranopiaGreen = SIMD3(0.280085, 0.672501, 0.047413)
    private static let deuteranopiaBlue = SIMD3(-0.011820, 0.042940, 0.968881)

    static func coreImageDeuteranopia(_ img: CGImage) -> CGImage? {
        func vector(_ row: SIMD3<Double>) -> CIVector {
            CIVector(x: CGFloat(row.x), y: CGFloat(row.y), z: CGFloat(row.z), w: 0)
        }
        let ci = CIImage(cgImage: img)
        guard let f = CIFilter(name: "CIColorMatrix") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(vector(deuteranopiaRed), forKey: "inputRVector")
        f.setValue(vector(deuteranopiaGreen), forKey: "inputGVector")
        f.setValue(vector(deuteranopiaBlue), forKey: "inputBVector")
        guard let outImg = f.outputImage else { return nil }
        return CIContext().createCGImage(outImg, from: ci.extent)
    }

    private static let legendScale: CGFloat = 2

    @MainActor static func canvasDeuteranopia(_ img: CGImage) -> CGImage? {
        var matrix = ColorMatrix()
        (matrix.r1, matrix.r2, matrix.r3) = (Float(deuteranopiaRed.x), Float(deuteranopiaRed.y), Float(deuteranopiaRed.z))
        (matrix.g1, matrix.g2, matrix.g3) = (Float(deuteranopiaGreen.x), Float(deuteranopiaGreen.y), Float(deuteranopiaGreen.z))
        (matrix.b1, matrix.b2, matrix.b3) = (Float(deuteranopiaBlue.x), Float(deuteranopiaBlue.y), Float(deuteranopiaBlue.z))
        let scale = legendScale
        let size = CGSize(width: CGFloat(img.width) / scale, height: CGFloat(img.height) / scale)
        // Extended linear preserves the signed matrix output until conversion to the final PNG's colour space.
        let canvas = Canvas(colorMode: .extendedLinear) { context, size in
            var context = context
            context.addFilter(.colorMatrix(matrix))
            context.draw(Image(decorative: img, scale: scale), in: CGRect(origin: .zero, size: size))
        }
        .frame(width: size.width, height: size.height)
        .environment(\.displayScale, scale)
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = scale
        renderer.colorMode = .extendedLinear
        return renderer.cgImage
    }

    @MainActor static func writeLegend(
        _ out: URL,
        primary: (CGImage) -> CGImage? = coreImageDeuteranopia,
        fallback: @MainActor (CGImage) -> CGImage? = canvasDeuteranopia
    ) {
        let name = "9-state-legend.png"
        let legend = StateLegend().environment(\.bellhopSnapshot, true)
        guard let normal = render(legend, scale: legendScale) else {
            NSLog("Bellhop: could not render the normal panel of \(name). Any existing file is unchanged.")
            return
        }
        let native = primary(normal)
        guard let simulated = native ?? fallback(normal) else {
            NSLog("Bellhop: Core Image and SwiftUI could not render the simulated panel of \(name). Any existing file is unchanged.")
            return
        }
        if native == nil {
            NSLog("Bellhop: Core Image failed for \(name). Using the SwiftUI simulation.")
        }
        let label = { (text: String) in
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text3)
        }
        let both = VStack(alignment: .leading, spacing: 0) {
            label("Normal vision").padding([.leading, .top], 20)
            Image(decorative: normal, scale: legendScale)
            label("Deuteranopia (simulated, Machado 2009)").padding(.leading, 20)
            Image(decorative: simulated, scale: legendScale)
        }
        .background(Color.black)
        write(both, out.appendingPathComponent(name))
    }

    // MARK: Demo data

    /// `codexOnly`: Claude's switch is off, so the strip has Codex's line alone. `.none`: all
    /// provider switches are off. The expanded island still offers This Mac.
    /// `threeLines`: Antigravity's status line is installed too. `agyOnly`: it is the only line.
    /// `staleAgy`: all three, Antigravity last read an hour ago.
    /// `waitingAgy`: Antigravity's status line is installed but has not run yet, so its line waits.
    enum UsageDemo: String, CaseIterable {
        case fresh, stale, codexOnly = "codex-only", none
        case threeLines = "three-lines", agyOnly = "agy-only", staleAgy = "stale-agy", waitingAgy = "waiting-agy"
        case waiting

        var sources: [UsageSource] {
            switch self {
            case .fresh, .stale: [.claude, .codex]
            case .codexOnly: [.codex]
            case .none: []
            case .threeLines, .staleAgy, .waitingAgy, .waiting: [.claude, .codex, .agy]
            case .agyOnly: [.agy]
            }
        }

        var readings: [UsageSource] {
            switch self {
            case .waitingAgy: [.claude, .codex]
            case .waiting: []
            default: sources
            }
        }
    }

    static func demoUsage(_ demo: UsageDemo, now: Date, nearLimit: Bool = false,
                          omitting: UsageSource? = nil, support: URL = demoRoot) -> TaskUsage {
        let on = demo.sources
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("bellhop-hook"),
                              claudeStatus: on.contains(.claude) ? .installed : .absent,
                              agyStatus: on.contains(.agy) ? .installed : .absent, showCodex: on.contains(.codex),
                              clock: { now })
        func window(_ minutes: Int, used: Double, resetsIn seconds: TimeInterval) -> LimitWindow? {
            LimitWindow(minutes: minutes, used: used, reset: now.timeIntervalSince1970 + seconds)
        }
        for source in demo.readings where source != omitting {
            let stale = demo == .stale || (demo == .staleAgy && source == .agy)
            let seenAt = now.addingTimeInterval(stale ? -3600 : -120)
            let limits: [LimitWindow?] = switch source {
            case .claude: [window(300, used: nearLimit ? 92 : 78, resetsIn: 8700),
                           window(10_080, used: 39, resetsIn: 201_600)]
            case .codex: [window(300, used: 36, resetsIn: 14_100), window(10_080, used: 18, resetsIn: 260_400)]
            case .agy: [window(10_080, used: 26, resetsIn: 345_600)]
            }
            usage.record(UsageReading(windows: limits.compactMap { $0 }, seenAt: seenAt), for: source)
        }
        return usage
    }

    private static let resources = MacResourceReading(cpu: 21.4, memory: 62.8, diskUsed: 47, agents: [
        AgentResourceReading(agent: .claude, cpu: 3.2, memory: 1.6, diskIO: 78.5),
        AgentResourceReading(agent: .codex, cpu: 0.8, memory: 0.5, diskIO: 21.5),
    ])

    static let macOverviewReading = MacResourceReading(cpu: 24.9, memory: 64.1, diskUsed: 47, agents: [
        AgentResourceReading(agent: .claude, cpu: 3.2, memory: 1.6, diskIO: 59),
        AgentResourceReading(agent: .codex, cpu: 0.8, memory: 0.5, diskIO: 26),
        AgentResourceReading(agent: .agy, cpu: 1.4, memory: 1.1, diskIO: 15),
    ])

    @MainActor static func usageReadingsPanel(now: Date, support: URL = demoRoot) -> UsagePanel {
        let usage = demoUsage(.threeLines, now: now, support: support)
        if let agy = usage.readings[.agy],
           let fiveHour = LimitWindow(minutes: 300, used: 52, reset: now.timeIntervalSince1970 + 10_200) {
            usage.record(UsageReading(windows: [fiveHour] + agy.windows, seenAt: agy.seenAt), for: .agy)
        }
        return UsagePanel(usage: usage, now: now)
    }

    @MainActor private static func writeUsagePanelShots(_ out: URL, now: Date) {
        let statuses = demoUsage(.waitingAgy, now: now)
        statuses.receiveClaude(name: "StopFailure", error: "rate_limit", at: now.addingTimeInterval(-60))
        let waitingProviders = demoUsage(.waiting, now: now)
        if let reset = LimitWindow(minutes: 300, used: 84, reset: now.timeIntervalSince1970 - 60) {
            statuses.record(UsageReading(windows: [reset], seenAt: now), for: .codex)
        }
        let notch = ApprovalDemo.realNotch.notch ?? CGSize(width: 200, height: 37)
        let panelWidth = Metrics.expandedWidth
        let backdropWidth: CGFloat = 760
        func writePanel(_ name: String, panel content: UsagePanel, palettes: [AppearancePreferences.Palette]) {
            let panel = content
                .padding(.top, notch.height)
                .frame(width: panelWidth)
                .environment(\.locale, Locale(identifier: "en_US"))
                .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
            let size = CGSize(width: panelWidth, height: NSHostingView(rootView: panel).fittingSize.height)
            let backdropHeight = size.height + 60
            for palette in palettes {
                let view = ZStack(alignment: .top) {
                    Backdrop(notch: notch).frame(width: backdropWidth, height: backdropHeight)
                    panel.modifier(IslandSurface(size: size, mode: .expanded, housing: notch,
                                                 preferences: AppearancePreferences(palette: palette)))
                }
                .environment(\.colorScheme, .dark)
                .environment(\.bellhopSnapshot, true)
                write(view, out.appendingPathComponent("14-usage-panel-\(palette.rawValue)-\(name).png"))
            }
        }
        let usagePalettes: [AppearancePreferences.Palette] = [.classic, .dune, .focus]
        writePanel("readings", panel: usageReadingsPanel(now: now), palettes: usagePalettes)
        for (name, usage) in [("statuses", statuses), ("waiting", waitingProviders)] {
            writePanel(name, panel: UsagePanel(usage: usage, now: now), palettes: usagePalettes)
        }

        let support = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-usage-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let detailSupport = support.appendingPathComponent("provider-details", isDirectory: true)
        let demoReadings = demoUsage(.threeLines, now: now).readings
        let detailUsage = TaskUsage(codexRoot: detailSupport, support: detailSupport, claudeStatus: .installed,
                                    agyStatus: .installed, clock: { now }, idleIO: IdleUsageIO(
            query: { source, _, includingDetails, completion in
                guard source == .codex, includingDetails, let demo = demoReadings[source] else { return nil }
                let quota = UsageReading(windows: demo.windows, seenAt: now)
                let details = CodexAccountDetails(snapshot: ["planType": "plus", "credits": [
                    "hasCredits": true, "unlimited": false, "balance": "42.5",
                ]])
                completion(IdleUsageReply(quota: quota, codexDetails: details))
                return nil
            },
            local: { _, completion in completion(nil) },
            status: { _, completion in completion(.installed) }))
        if detailUsage.setShowProviderDetails(true) {
            for source in [UsageSource.claude, .agy] { detailUsage.record(demoReadings[source], for: source) }
            detailUsage.refreshUsageWhileIdle = true
            detailUsage.receive(["kind": AgyPlanReading.kind, "agent": "agy", "plan": "Google AI Ultra",
                                 "ts": now.timeIntervalSince1970])
            writePanel("provider-details", panel: UsagePanel(usage: detailUsage, now: now), palettes: [.classic])
        }
        var clock = now.addingTimeInterval(-300)
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("bellhop-hook"),
                              claudeStatus: .installed, agyStatus: .installed, clock: { clock })
        for (source, reading) in demoUsage(.threeLines, now: now).readings { usage.record(reading, for: source) }
        guard usage.setShowClaudeCost(true) else { return }
        clock = now
        let priced = [("Review deploy plan", 3.974), ("Check the build", 0.846), ("Inspect the release notes", 0.0)]
        let sessions = priced.enumerated().map { index, fixture in
            let id = "00000000-0000-0000-0000-00000000000\(index)"
            var row = AgentSession(id: id, at: now.addingTimeInterval(-900))
            row.title = fixture.0
            let readAt = now.addingTimeInterval(-Double(index + 1) * 60)
            usage.receive(["kind": "usage", "agent": "claude", "session_id": id,
                           "total_cost_usd": fixture.1, "ts": readAt.timeIntervalSince1970])
            return row
        }
        var codex = AgentSession(id: "codex-no-estimate", at: now)
        codex.agent = "codex"
        let waiting = AgentSession(id: "claude-no-estimate", at: now)
        writePanel("costs", panel: UsagePanel(usage: usage, now: now, sessions: sessions),
                   palettes: [.classic, .dune, .focus])
        writePanel("partial-costs", panel: UsagePanel(usage: usage, now: now, sessions: sessions + [codex, waiting],
                                                    costDetailsExpanded: true),
                   palettes: [.classic, .dune, .focus])

        let store = inlineStore(now: now)
        for session in sessions + [codex, waiting] {
            var event: [String: Any] = ["session_id": session.id, "hook_event_name": "SessionStart"]
            if let title = session.title { event["session_title"] = title }
            store.ingest(["agent": session.agent, "event": event, "ts": session.startedAt.timeIntervalSince1970], replay: true)
        }
        let ui = IslandUI()
        ui.notch = notch
        ui.mode = .expanded
        ui.availableSettingsHeight = 350
        ui.appearance.preferences = AppearancePreferences(palette: .dune)
        ui.taskUsage = usage
        ui.usagePage = { [weak ui] usage, now, _ in
            AnyView(UsagePanel(usage: usage, now: now, sessions: store.ordered,
                               costDetailsExpanded: ui?.usageCostDetailsExpanded == true))
        }
        func writeRoute(_ name: String) {
            let height = Metrics.bodySize(.expanded, ui, store.ordered, [], now: now).height + 60
            let view = ZStack(alignment: .top) {
                Backdrop(notch: notch).frame(width: backdropWidth, height: height)
                IslandView(store: store, history: HistoryStore(preview: []), ui: ui, referenceDate: now)
                    .frame(width: backdropWidth, height: height, alignment: .top)
            }
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
            write(view, out.appendingPathComponent("14-usage-panel-dune-\(name).png"))
        }
        ui.hovered = .openUsage
        writeRoute("footer")
        ui.hovered = nil
        ui.navigation = IslandNavigation(destination: .usage)
        ui.usageCostDetailsExpanded = true
        writeRoute("constrained")
        ui.usageCostDetailsExpanded = false
        ui.availableSettingsHeight = .infinity
        let plan = usageReadingsPanel(now: now)
        ui.taskUsage = plan.usage
        ui.usagePage = { usage, now, _ in AnyView(UsagePanel(usage: usage, now: now)) }
        writeRoute("plan")
        ui.navigation = IslandNavigation(destination: .macResources)
        ui.taskUsage = demoUsage(.none, now: now)
        ui.usagePage = { usage, now, _ in
            AnyView(UsagePanel(usage: usage, now: now, resourceSnapshot: macOverviewReading, showsMacResources: true))
        }
        writeRoute("resources")
        ui.availableSettingsHeight = 233
        writeRoute("resources-short")
        ui.availableSettingsHeight = .infinity
        let unavailable = MacResourceReading(cpu: nil, memory: 62.8, diskUsed: 47, agents: nil)
        ui.usagePage = { usage, now, _ in
            AnyView(UsagePanel(usage: usage, now: now, resourceSnapshot: unavailable, showsMacResources: true))
        }
        writeRoute("resources-unavailable")
    }

    @MainActor static func storageShotUI(usage: TaskUsage, content: StorageWatchContent, reading: MacResourceReading,
                                         concern: MacUsageConcern?, sort: StorageSort, onGlance: Bool, now: Date) -> IslandUI {
        let ui = IslandUI()
        ui.mode = .expanded
        ui.taskUsage = usage
        ui.usageConcernFixture = concern
        if !onGlance {
            ui.navigation = IslandNavigation(destination: .macResources)
            ui.usageStorageExpanded = true
            ui.usageStorageSort = sort
            ui.usageStorageConcern = concern?.opensStorage == true ? concern : nil
            ui.usageStorageEvidence = concern == .folderGrowth ? content.growthEvidence(now: now) : nil
        }
        ui.usagePage = { [weak ui] usage, date, destination in
            AnyView(UsagePanel(usage: usage, now: date, resourceSnapshot: reading, storage: content,
                               storageExpanded: ui?.usageStorageExpanded == true, storageSort: ui?.usageStorageSort ?? .size,
                               storageConcern: ui?.usageStorageConcern, storageEvidence: ui?.usageStorageEvidence,
                               concern: ui?.usageConcern(now: date), showsMacResources: destination == .macResources))
        }
        return ui
    }

    @MainActor private static func writeStorageShots(_ out: URL, now: Date) {
        let demo = ApprovalDemo.realNotch
        let notch = demo.notch ?? CGSize(width: 200, height: 37)
        let store = demo.store(now: now)
        let history = HistoryStore(preview: [])
        let usage = demoUsage(.threeLines, now: now)
        let exampleHome = URL(fileURLWithPath: "/Users/demo", isDirectory: true)
        let workspace = exampleHome.appendingPathComponent("Workspace/Animation", isDirectory: true)
        let archive = exampleHome.appendingPathComponent("Archive/Animation", isDirectory: true)
        let caches = exampleHome.appendingPathComponent("Library/Caches", isDirectory: true)
        let render = caches.appendingPathComponent("Frame Preview Cache", isDirectory: true)
        let long = workspace.appendingPathComponent("Animation source archives from the winter editorial review", isDirectory: true)
        let gib: Int64 = 1_024 * 1_024 * 1_024
        let readings = [
            StorageRow(url: caches, bytes: 41 * gib, change: -gib),
            StorageRow(url: render, bytes: 14 * gib, change: 7 * gib),
            StorageRow(url: workspace, bytes: 28 * gib, change: 4 * gib),
            StorageRow(url: archive, bytes: 13 * gib, change: -2 * gib),
            StorageRow(url: workspace.appendingPathComponent("Proxies", isDirectory: true), bytes: 12 * gib, change: gib),
            StorageRow(url: archive.appendingPathComponent("Proxies", isDirectory: true), bytes: 8 * gib, change: gib),
            StorageRow(url: long, bytes: 9 * gib, change: 3 * gib),
        ]
        let report = StorageReport(checkedAt: now.addingTimeInterval(-3_600), rows: readings, incomplete: false,
                                   previousCheckedAt: now.addingTimeInterval(-90_000))
        let growth = StorageWatchContent(enabled: true, roots: [caches, workspace, archive], caches: caches, report: report)
        var short = growth
        short.report = StorageReport(checkedAt: report.checkedAt, rows: readings, incomplete: false,
                                     previousCheckedAt: report.checkedAt.addingTimeInterval(-66_600))
        let measured = [StorageRow(url: render, bytes: 14 * gib, change: nil), readings[2], readings[4]]
        let incomplete = StorageReport(checkedAt: report.checkedAt, rows: measured, incomplete: true,
                                       previousCheckedAt: report.previousCheckedAt)
        let partial = StorageWatchContent(enabled: true, roots: growth.roots, caches: caches, report: incomplete)
        let pressureReading = MacResourceReading(cpu: 21.4, memory: 62.8, diskUsed: 96.2, agents: resources.agents)
        let pressure = MacUsageConcern.resource(.disk(freeBytes: 4 * gib))
        let unavailable = MacResourceReading(cpu: nil, memory: 62.8, diskUsed: nil, agents: nil)

        func capture(_ name: String, content: StorageWatchContent, mac: MacResourceReading,
                     concern: MacUsageConcern? = nil, sort: StorageSort = .size,
                     onGlance: Bool = false, availableHeight: CGFloat = .infinity,
                     palette: AppearancePreferences.Palette = .classic) {
            let ui = storageShotUI(usage: usage, content: content, reading: mac, concern: concern,
                                   sort: sort, onGlance: onGlance, now: now)
            ui.notch = notch
            ui.appearance.preferences = AppearancePreferences(palette: palette)
            ui.availableSettingsHeight = availableHeight
            let height = Metrics.bodySize(.expanded, ui, store.ordered, [], now: now).height + 60
            let view = ZStack(alignment: .top) {
                Backdrop(notch: notch).frame(width: 760, height: height)
                IslandView(store: store, history: history, ui: ui, referenceDate: now)
                    .frame(width: 760, height: height, alignment: .top)
            }
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
            write(view, out.appendingPathComponent("14-usage-storage-\(name).png"))
        }

        capture("opt-in", content: .off, mac: resources)
        capture("growth", content: growth, mac: resources, concern: .folderGrowth, sort: .growth, palette: .dune)
        capture("short", content: short, mac: resources, concern: .folderGrowth, sort: .growth, availableHeight: 233)
        capture("partial", content: partial, mac: unavailable)
        capture("pressure", content: growth, mac: pressureReading, concern: pressure, onGlance: true)
        capture("growth-footer", content: growth, mac: resources, concern: .folderGrowth, onGlance: true)
        capture("memory-pressure-footer", content: growth, mac: resources, concern: .resource(.memory), onGlance: true)
        capture("pressure-detail", content: growth, mac: pressureReading, concern: pressure, palette: .dune)
        let stableNames = ["Audio", "Exports", "Footage", "Proxies", "Reference", "Renders"]
        let stableChildren = stableNames.map {
            StorageRow(url: workspace.appendingPathComponent($0, isDirectory: true), bytes: gib, change: 0)
        }
        let grownFolder = StorageRow(url: workspace, bytes: 28 * gib, change: 7 * gib)
        let directGrowth = StorageReport(checkedAt: report.checkedAt, rows: [grownFolder] + stableChildren,
                                         incomplete: false, previousCheckedAt: report.previousCheckedAt)
        capture("more", content: StorageWatchContent(enabled: true, roots: [workspace], caches: caches, report: directGrowth),
                mac: resources, concern: .folderGrowth, sort: .growth)
    }

    static func appearanceStore(now: Date) -> SessionStore {
        let store = ApprovalDemo.realNotch.store(now: now)
        for index in 0..<10 {
            let event: [String: Any] = ["session_id": "surface-\(index)", "hook_event_name": "SessionStart",
                                        "cwd": demoRoot.appendingPathComponent("Projects/relay").path,
                                        "source": "startup", "session_title": "Review the progress of the snapshot fixture \(index + 1)"]
            store.ingest(["ts": now.timeIntervalSince1970 - 30 * Double(index + 1), "event": event], replay: true)
        }
        return store
    }

    @MainActor private static func writeAppearanceShots(_ out: URL, now: Date) {
        let demo = ApprovalDemo.realNotch
        let store = appearanceStore(now: now)
        let history = HistoryStore(preview: [])
        let ui = IslandUI()
        ui.notch = demo.notch ?? ui.notch
        ui.mode = .expanded
        func capture(_ name: String, contrast: Bool = false, comparison: SessionStore? = nil) {
            let fixture = comparison ?? store
            let sessions = fixture.ordered
            let mode = Metrics.mode(ui, sessions)
            let height = max(90, Metrics.bodySize(mode, ui, sessions, [], now: now).height + 60)
            let view = ZStack(alignment: .top) {
                Backdrop().frame(width: 760, height: height)
                IslandView(store: fixture, history: history, ui: ui, referenceDate: now)
                    .frame(width: 760, height: height, alignment: .top)
            }
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
            .environment(\.bellhopSnapshotContrast, contrast)
            write(view, out.appendingPathComponent("18-appearance-\(name).png"))
        }

        let comparison = demoStore(now: now)
        let freshUsage = demoUsage(.threeLines, now: now)
        for palette in [AppearancePreferences.Palette.glacier, .ember, .dune] {
            ui.appearance.preferences = AppearancePreferences(palette: palette)
            ui.taskUsage = palette == .dune ? freshUsage : nil
            capture("\(palette.rawValue)-sessions", comparison: comparison)
        }

        ui.approval = demo.display(sessions: store.ordered, at: now)
        let staleUsage = demoUsage(.staleAgy, now: now, nearLimit: true)
        for palette in [AppearancePreferences.Palette.classic, .focus, .glacier, .ember, .dune] {
            ui.taskUsage = palette == .dune ? freshUsage : staleUsage
            ui.appearance.preferences = AppearancePreferences(palette: palette)
            capture(palette.rawValue)
        }
        ui.taskUsage = staleUsage
        ui.appearance.preferences = .preview
        capture("increase-contrast", contrast: true)
        ui.appearance.preferences = AppearancePreferences(palette: .custom, light: .init(rawValue: 100)!,
            customStops: .init(base: "FFFFFF", light: "FFFFFF", shadow: "FFFFFF")!)
        capture("custom-white")
        ui.appearance.preferences.customStops = .init(base: "000000", light: "000000", shadow: "000000")!
        capture("custom-black")

        ui.newTaskOpen = true
        ui.newTaskModel = .demo(.codexDefault)
        ui.taskUsage = demoUsage(.stale, now: now, nearLimit: true, omitting: .codex)
        ui.appearance.preferences = AppearancePreferences(palette: .ember)
        capture("ember-new-task")
        ui.newTaskOpen = false

        ui.mode = .peek
        ui.peekID = store.ordered.first(where: { ui.approval.waiting.contains($0.id) })?.id
        ui.appearance.preferences = AppearancePreferences(palette: .glacier, finish: .mist)
        capture("mist-peek")

        ui.mode = .expanded
        let flat = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                               visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 958), safeAreaTop: 0)
        let placement = DisplayGeometry.placement(on: flat)
        ui.notch = placement.notch
        ui.hasNotch = placement.hasNotch
        ui.appearance.preferences = AppearancePreferences(palette: .ember, finish: .rim)
        capture("rim-no-notch")

        let settings = SettingsModel.demo(route: .root)
        settings.appearance.preferences = .preview
        writeSettingsShot(settings, hover: nil, to: out.appendingPathComponent("18-appearance-settings.png"))

        let custom = SettingsModel.demo(route: .appearance, appearance: IslandAppearance(.preview))
        custom.perform(.appearance(.palette(.custom)))
        custom.editCustomGradientColor(.base, "#126EFC")
        custom.editCustomGradientColor(.light, "#59F5CC")
        custom.editCustomGradientColor(.shadow, "#582EEE")
        custom.highlight(.appearance(.customColor(.base)))
        writeSettingsShot(custom, hover: nil, to: out.appendingPathComponent("18-appearance-custom-draft.png"))
        writeSettingsShot(custom, hover: nil, contrast: true,
                          to: out.appendingPathComponent("18-appearance-custom-contrast.png"))
        custom.editCustomGradientColor(.light, "#59F")
        custom.highlight(.appearance(.customColor(.light)))
        writeSettingsShot(custom, hover: nil, to: out.appendingPathComponent("18-appearance-custom-invalid.png"))

        let appearance = SettingsModel.demo(route: .appearance)
        writeSettingsShot(appearance, hover: nil, to: out.appendingPathComponent("18-appearance-page-classic.png"))
        appearance.appearance.preferences = AppearancePreferences(palette: .ember, finish: .rim)
        appearance.highlight(.appearance(.palette(.glacier)))
        writeSettingsShot(appearance, hover: nil, to: out.appendingPathComponent("18-appearance-page-ember.png"))
        appearance.clearKeyFocus()
        appearance.appearance.preferences = .preview
        writeSettingsShot(appearance, hover: nil, to: out.appendingPathComponent("18-appearance-page-glacier.png"))
        writeSettingsShot(appearance, hover: nil, contrast: true,
                          to: out.appendingPathComponent("18-appearance-page-contrast.png"))
        appearance.appearance.preferences = AppearancePreferences(palette: .dune,
            customStops: .init(base: "001122", light: "CCDDEE", shadow: "554433")!)
        writeSettingsShot(appearance, hover: nil, to: out.appendingPathComponent("18-appearance-page-dune.png"))
        appearance.perform(.appearance(.preview(.peek)))
        appearance.perform(.appearance(.finish(.mist)))
        writeSettingsShot(appearance, hover: nil, to: out.appendingPathComponent("18-appearance-page-dune-peek.png"))
        writeSettingsShot(appearance, hover: nil, contrast: true,
                          to: out.appendingPathComponent("18-appearance-page-peek-contrast.png"))
    }

    /// Where the demo sessions live. Only `site` is a repository, so its branch shows.
    static var demoRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-demo", isDirectory: true)
    }

    static let demoEnv = ["TERM_PROGRAM": "Apple_Terminal"]

    enum SignalDemo: String, CaseIterable {
        case collapsed = "collapsed-real-notch", crowded = "crowded-real-notch"
        case pinned, disclosed, detailed = "detail-iris", returnBrief = "return-brief-dune"
        case returnClassic = "return-brief-classic", returnFocus = "return-brief-focus"
        case returnSessionDetails = "return-session-details-dune"

        var fileName: String { "19-signals-\(rawValue)" }
        var mode: IslandMode { self == .collapsed || self == .crowded ? .collapsed : .expanded }
        private var returnPalette: AppearancePreferences.Palette? {
            switch self {
            case .returnBrief, .returnSessionDetails: .dune
            case .returnClassic: .classic
            case .returnFocus: .focus
            default: nil
            }
        }

        private static let askingID = "AEA8E630-AB25-4557-B6B8-E7BF00D20420"

        @MainActor func prepare(_ ui: IslandUI, sessions: SessionStore, now: Date, support: URL) -> ExternalNoticeStore {
            let unix = Int64(now.timeIntervalSince1970)
            let clock = OSAllocatedUnfairLock(initialState: unix - 60 * 60)
            let external = ExternalNoticeStore(
                now: { clock.withLock { $0 } },
                scheduleFlush: { _, flush in
                    flush()
                    return {}
                },
                deliverMain: { work in MainActor.assumeIsolated { work() } }
            )
            let source = "doorman"
            let generation = external.activate()
            func notice(_ number: Int, _ kind: ExternalNoticeKind, _ urgency: ExternalNoticeUrgency,
                        _ title: String, _ detail: String) -> ExternalNotice {
                ExternalNotice(id: "pr:\(number)", eventID: "snapshot-\(number)", kind: kind, urgency: urgency,
                               title: title, detail: detail, url: "https://github.com/example-org/example/pull/\(number)",
                               expiresAtUnix: unix + 3600)
            }
            let notices = [
                notice(42, .readyToMerge, .attention,
                       "Ready to merge #42 · Preserve cached build metadata when switching between linked worktrees",
                       "The required checks passed and the pull request has an approval."),
                notice(43, .changesRequested, .attention, "PR #43 · Palette contrast",
                       "The reviewer requested another look at the focused row contrast."),
                notice(44, .info, .done, "PR #44 · Watch controls", "The macOS checks passed."),
                notice(45, .closed, .done, "PR #45 · Settings metadata", "")
            ]
            func receive(_ notices: [ExternalNotice], minutesAgo: Int64) {
                clock.withLock { $0 = unix - minutesAgo * 60 }
                _ = external.applySnapshot(source: source, notices: notices, generation: generation)
            }
            if let returnPalette {
                ui.appearance.preferences = AppearancePreferences(palette: returnPalette)
                ui.newTaskModel = NewTaskModel()
                ui.taskUsage = Self.demoCost(now: now, support: support)
                ui.usagePage = { usage, now, _ in
                    AnyView(UsagePanel(usage: usage, now: now, sessions: sessions.ordered))
                }
                if let notch = ApprovalDemo.realNotch.notch { ui.notch = notch }
                receive(Array(notices.dropFirst()), minutesAgo: 53)
                populateBrief(ui, sessions: sessions, external: external, now: now)
                receive(notices, minutesAgo: 12)
                ui.returnBrief.sample(isAway: false, store: sessions, external: external)
                ui.returnBrief.presentOnOpen()
                if self == .returnFocus { ui.availableSettingsHeight = 315 }
                if self == .returnSessionDetails, let session = sessions.sessions["failed"],
                   let context = sessions.sessionContext(for: session.id) {
                    ui.returnBrief.inspection = ReturnBrief.Inspection(id: session.id, context: context, openedDetails: true)
                    ui.sessionDetails[session.id] = SessionDetailLayout(session: session, now: now)
                }
            } else {
                switch self {
                case .collapsed:
                    receive(Array(notices.prefix(1)), minutesAgo: 12)
                    if let notch = ApprovalDemo.realNotch.notch { ui.notch = notch }
                case .crowded:
                    let marked = (46...55).map { notice($0, .reviewPassed, .done, "Review passed on #\($0)", "") }
                    receive(Array(notices.prefix(2)) + marked, minutesAgo: 12)
                    populateCrowdedNotch(ui, sessions: sessions, now: now)
                default:
                    receive(Array(notices.prefix(1)), minutesAgo: 60)
                    receive(Array(notices.prefix(2)), minutesAgo: 53)
                    receive(notices, minutesAgo: 12)
                    if ui.approval.open == nil { ui.navigation = IslandNavigation(destination: .signals) }
                    ui.signalsExpanded = self == .disclosed
                    if self == .detailed, let first = external.activeNoticesSnapshot().first {
                        ui.appearance.preferences = AppearancePreferences(palette: .iris)
                        ui.expandedExternalDetails.insert(SignalReceipt(first))
                    }
                }
            }
            clock.withLock { $0 = unix }
            return external
        }

        private func populateCrowdedNotch(_ ui: IslandUI, sessions: SessionStore, now: Date) {
            let display = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                      visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
                                      safeAreaTop: 32, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656)
            ui.notch = DisplayGeometry.placement(on: display).notch
            ui.notices.raise(.restartAfterUpdate)
            sessions.clock = { now }
            for index in 1...12 {
                let event: [String: Any] = [
                    "session_id": "working-\(index)", "hook_event_name": "UserPromptSubmit",
                    "cwd": Snapshot.demoRoot.path, "prompt": "Check the pull request"
                ]
                sessions.ingest(["ts": now.timeIntervalSince1970 - 10, "event": event], replay: true)
            }
        }

        private func populateBrief(_ ui: IslandUI, sessions: SessionStore, external: ExternalNoticeStore, now: Date) {
            func send(_ id: String, _ name: String, ago: TimeInterval, fields: [String: Any]) {
                var event = fields
                event["hook_event_name"] = name
                event["session_id"] = id
                event["cwd"] = Snapshot.demoRoot.appendingPathComponent("Projects").path
                sessions.ingest(["ts": now.timeIntervalSince1970 - ago, "event": event])
            }
            sessions.clock = { now.addingTimeInterval(-47 * 60) }
            for (id, title) in [(Self.askingID, Snapshot.longTitle),
                                ("waiting", "Review new settings"),
                                ("running", "Read the integration tests"),
                                ("finished", "Refine the usage card"),
                                ("failed", "Trace a slow build")] {
                send(id, "SessionStart", ago: 52 * 60, fields: ["source": "startup", "session_title": title])
            }
            send("waiting", "PreToolUse", ago: 50 * 60, fields: [
                "tool_name": "AskUserQuestion", "tool_use_id": "old-question",
                "tool_input": ["questions": [["question": "Should the menu keep its current shortcut?"]]]
            ])
            ui.returnBrief.sample(isAway: true, store: sessions, external: external)
            sessions.clock = { now }

            send(Self.askingID, "PreToolUse", ago: 8 * 60, fields: [
                "tool_name": "AskUserQuestion", "tool_use_id": "new-questions", "tool_input": ["questions": [
                    ["question": "When a task finishes while you’re working in another app, should Bellhop play a sound or only show the alert?"],
                    ["question": "Which agents should use that setting?"]
                ]]
            ])
            send("finished", "Stop", ago: 19 * 60, fields: ["last_assistant_message": "Added reset times for all three agents."])
            let failure = "The build timed out while compiling the CLI."
            send("failed", "StopFailure", ago: 27 * 60, fields: [
                "error": self == .returnSessionDetails ? failure + " The test suite never started." : failure,
            ])
            send("running", "UserPromptSubmit", ago: 2 * 60, fields: ["prompt": "Read the integration tests"])
        }

        private static func demoCost(now: Date, support: URL) -> TaskUsage {
            let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("bellhop-hook"),
                                  claudeStatus: .installed, agyStatus: .installed, clock: { now })
            for (source, reading) in Snapshot.demoUsage(.threeLines, now: now).readings { usage.record(reading, for: source) }
            usage.setShowClaudeCost(true)
            usage.receive(["kind": "usage", "agent": "claude", "session_id": askingID,
                           "total_cost_usd": 0.84, "ts": now.timeIntervalSince1970])
            return usage
        }
    }

    static func demoHistory(now: Date = Date()) -> [HistoryEntry] {
        let projects = demoRoot.appendingPathComponent("Projects").path
        func e(_ n: Int, _ proj: String, _ title: String, ago: TimeInterval, agent: String = "claude") -> HistoryEntry {
            HistoryEntry(id: String(format: "0a1b2c3d-0000-4000-8000-%012x", n), agent: agent,
                         cwd: proj.isEmpty ? projects : "\(projects)/\(proj)",
                         title: title, lastActive: now.addingTimeInterval(-ago),
                         origin: agent == "codex" ? .cli : .unknown, originator: agent == "codex" ? "codex-tui" : nil)
        }
        return [
            e(1, "", "Rename the hook installer flags", ago: 12 * 60),
            e(2, "", "Why does the island get stuck open after the menu", ago: 3 * 3600),
            e(3, "site", "Tighten the pricing table on mobile", ago: 26 * 3600),
            e(4, "", "Port the settings screen to SwiftUI", ago: 3 * 86400, agent: "codex"),
            e(5, "", "Bump the toolchain and fix new warnings", ago: 12 * 86400),
            e(6, "", "Draft the export API and its auth model", ago: 13 * 86400),
            e(7, "", "Investigate p99 latency spikes in the batch writer", ago: 20 * 86400),
        ]
    }

    /// A store that looks up metadata on the calling thread. The default hands lookups to a
    /// background queue and writes the results back on the main queue, which races any caller
    /// that builds a fixture off the main thread, as the tests do.
    private static func inlineStore(now: Date? = nil) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        if let now { store.clock = { now } }
        return store
    }

    static func newTaskShots(store: SessionStore, history: HistoryStore) -> [Shot] {
        [
            Shot(name: "13-new-task", store: store, history: history, mode: .expanded, newTask: true),
            Shot(name: "13-new-task-recovery", store: store, history: history, mode: .expanded,
                 recovery: .tabUnavailable, newTask: true),
            Shot(name: "13-new-task-claude-off", store: store, history: history, mode: .expanded, newTask: true,
                 newTaskUsage: .codexOnly),
        ] + NewTaskDemo.allCases.filter { $0 != .codexDefault }.map {
            let palette: AppearancePreferences.Palette = switch $0 {
            case .terminalStyle: .dune
            case .terminalLocation: .focus
            default: .classic
            }
            return Shot(name: $0.fileName, store: store, history: history, mode: .expanded, hover: $0.hover, newTask: true,
                        newTaskState: $0, appearance: AppearancePreferences(palette: palette))
        }
    }

    static func agentTreeShots(store: SessionStore, waitingStore: SessionStore, staleWaitingStore: SessionStore,
                               history: HistoryStore, referenceDate: Date) -> [Shot] {
        var disclosure = AgentTreeDisclosure()
        disclosure.toggleSession("tree")
        disclosure.toggleDetail("review", in: "tree")
        disclosure.toggleDetail("tests", in: "tree")
        // Exercise a long model ID and a long task name with their details open.
        var longModels = disclosure
        longModels.toggleDetail("fixtures", in: "tree")
        longModels.toggleDetail("ux", in: "tree")
        var staleWaiting = AgentTreeDisclosure()
        staleWaiting.toggleSession("tree")
        staleWaiting.toggleDetail("ux", in: "tree")
        return [
            Shot(name: "15-codex-agents", store: store, history: history, mode: .expanded,
                 referenceDate: referenceDate),
            Shot(name: "15-codex-agents-expanded", store: store, history: history, mode: .expanded,
                 hover: .agentNode(session: "tree", agent: "tests"), tree: longModels, referenceDate: referenceDate),
            Shot(name: "15-codex-agents-iris", store: store, history: history, mode: .expanded,
                 tree: longModels, referenceDate: referenceDate, appearance: AppearancePreferences(palette: .iris)),
            Shot(name: "15-codex-agents-waiting", store: waitingStore, history: history, mode: .expanded,
                 tree: disclosure, referenceDate: referenceDate),
            Shot(name: "15-codex-agents-waiting-closed", store: waitingStore, history: history, mode: .expanded,
                 referenceDate: referenceDate),
            Shot(name: "15-codex-agents-possibly-stale", store: staleWaitingStore, history: history, mode: .expanded,
                 tree: staleWaiting, referenceDate: referenceDate),
        ]
    }

    @MainActor
    private static func writeSessionDetailShots(_ out: URL, now: Date) {
        let store = inlineStore(now: now)
        let folder = demoRoot.appendingPathComponent("Projects").path
        func send(_ id: String, _ name: String, ago: TimeInterval, extra: [String: Any]) {
            var event = extra
            event["session_id"] = id
            event["hook_event_name"] = name
            event["cwd"] = "\(folder)/\(id == "ready" ? "studio" : "bellhop")"
            store.ingest(["event": event, "ts": now.timeIntervalSince1970 - ago], replay: true)
        }
        let titles = [
            ("child", "Inspect the history cache"), ("failed", "Fix the menu layout"),
            ("working", "Check the gradient render"), ("turn", "Read the release notes"),
            ("ready", "Draft the settings copy"), ("stale", "Measure the menu opening"),
        ]
        for (id, title) in titles {
            send(id, "SessionStart", ago: 420, extra: ["session_title": title, "model": "claude-sonnet-4-6"])
        }
        send("stale", "UserPromptSubmit", ago: 390, extra: ["prompt": "Measure the menu"])
        send("child", "UserPromptSubmit", ago: 45, extra: ["prompt": "Check parsing results"])
        send("child", "SubagentStart", ago: 25, extra: ["agent_id": "review", "agent_type": "Explore"])
        send("child", "PreToolUse", ago: 9, extra: [
            "agent_id": "review", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "Which cache fixture should I use?",
                                           "options": [["label": "Current"], ["label": "Legacy"]]]]],
        ])
        send("failed", "StopFailure", ago: 22, extra: ["error_details": "The provider reported a network error"])
        send("working", "PreToolUse", ago: 11, extra: [
            "tool_name": "Read", "tool_input": ["file_path": "/project/GradientTests.swift"],
        ])
        send("turn", "Stop", ago: 38, extra: ["last_assistant_message": "I found two changes for the release notes."])
        let sessions = store.ordered
        let history = HistoryStore(preview: [])
        let readouts = SessionReadout.make(sessions, now: now, home: "/")
        func capture(_ detail: AppearancePreferences.Detail, finish: AppearancePreferences.Finish = .silk,
                     suffix: String = "") {
            let appearance = AppearancePreferences(palette: .iris, finish: finish, detail: detail)
            let ui = IslandUI(appearance: IslandAppearance(appearance))
            ui.notch = CGSize(width: 200, height: 37)
            ui.mode = .expanded
            if detail == .brief {
                let before = sessions.map { session in
                    var earlier = session
                    if earlier.id == "child" { earlier.phase = .working; earlier.attention = nil }
                    return earlier
                }
                ui.frozen = FrozenOrder(Metrics.groups(before), detail: .brief, now: now)
            }
            if detail == .detailed, let child = readouts.first(where: { $0.id == "child" }),
               let session = sessions.first(where: { $0.id == child.id }) {
                ui.sessionDetails[child.id] = SessionDetailLayout(child, session: session)
                ui.hovered = .sessionDetails(child.id)
            }
            let frame = Metrics.frameSize(.expanded, ui, sessions, [], now: now)
            let size = CGSize(width: 760, height: frame.height + 44)
            let island = IslandView(store: store, history: history, ui: ui, referenceDate: now)
            let view = ZStack(alignment: .top) {
                Backdrop().frame(width: size.width, height: size.height)
                island.frame(width: size.width, height: size.height, alignment: .top)
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
            write(view, out.appendingPathComponent("19-session-rows-\(detail.rawValue)\(suffix).png"))
        }
        for detail in AppearancePreferences.Detail.allCases {
            capture(detail)
        }
        capture(.brief, finish: .mist, suffix: "-mist")
    }

    @MainActor
    private static func writeGlanceShots(_ out: URL, now: Date, support: URL) {
        let fixture = glanceStore(now: now)
        let sessions = fixture.ordered
        let usage = TaskUsage(codexRoot: support, support: support, hook: support.appendingPathComponent("bellhop-hook"),
                              claudeStatus: .installed, agyStatus: .installed, clock: { now })
        for (source, reading) in demoUsage(.threeLines, now: now).readings { usage.record(reading, for: source) }
        usage.setShowClaudeCost(true)
        for (index, session) in sessions.filter({ $0.agent == "claude" }).enumerated() {
            usage.receive(["kind": "usage", "agent": "claude", "session_id": session.id,
                           "total_cost_usd": Double(index + 1) * 0.43, "ts": now.timeIntervalSince1970])
        }
        let history = HistoryStore(preview: [])
        func capture(_ name: String, finish: AppearancePreferences.Finish, details: Bool = false,
                     finder: Bool = false, contrast: Bool = false) {
            let preferences = AppearancePreferences(palette: .ember, finish: finish)
            let ui = IslandUI(appearance: IslandAppearance(preferences))
            ui.mode = .expanded
            ui.notch = CGSize(width: 200, height: 37)
            ui.showsJumpHints = true
            ui.taskUsage = usage
            ui.usagePage = { usage, date, _ in
                AnyView(UsagePanel(usage: usage, now: date, sessions: sessions))
            }
            if finder {
                ui.finderOpen = true
                ui.finderQuery = "accessibility-lab"
            }
            if details, let session = sessions.first(where: { $0.id.hasSuffix("000002") }),
               let readout = SessionReadout.make([session], now: now, home: "/").first {
                ui.sessionDetails[session.id] = SessionDetailLayout(readout, session: session)
                ui.hovered = .sessionDetails(session.id)
            }
            let frame = Metrics.frameSize(.expanded, ui, sessions, [], now: now)
            let size = CGSize(width: 760, height: frame.height + 44)
            let view = ZStack(alignment: .top) {
                Backdrop().frame(width: size.width, height: size.height)
                IslandView(store: fixture, history: history, ui: ui, referenceDate: now)
                    .frame(width: size.width, height: size.height, alignment: .top)
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            .environment(\.bellhopSnapshot, true)
            .environment(\.bellhopSnapshotContrast, contrast)
            write(view, out.appendingPathComponent("21-glance-\(name).png"))
        }
        capture("busy-mist", finish: .mist)
        capture("busy-silk", finish: .silk)
        capture("busy-contrast", finish: .mist, contrast: true)
        capture("details-mist", finish: .mist, details: true)
        capture("path-match", finish: .silk, finder: true)
    }

    static func glanceStore(now: Date) -> SessionStore {
        let store = inlineStore(now: now)
        store.detailsLookup = { agent, _, _ in
            agent == "codex" ? TitleLookup.Details(originator: "codex-tui") : nil
        }
        defer { store.detailsLookup = nil }
        let fixtures = [
            ("claude", "Bellhop", "Review the notification sound defaults"),
            ("claude", "Bellhop CLI", "Run the fresh-install and upgrade checks"),
            ("codex", "accessibility-lab/Bellhop", "Check keyboard navigation when several sessions ask a question at once"),
            ("claude", "Bellhop", "Trace the slow snapshot build"),
            ("agy", "layout-lab/Bellhop", "Compare the Mist and Silk finishes"),
            ("claude", "Bellhop CLI", "Polish the release notes"),
            ("codex", "Bellhop", "Check focus after returning from Usage"),
        ]
        func send(_ index: Int, _ event: String, ago: TimeInterval, fields: [String: Any]) {
            let (agent, folder, _) = fixtures[index - 1]
            var payload = fields
            payload["cwd"] = demoRoot.appendingPathComponent("Projects/\(folder)").path
            payload["session_id"] = String(format: "d0010000-0000-4000-8000-%012d", index)
            payload["hook_event_name"] = event
            store.ingest(["agent": agent, "event": payload, "ts": now.timeIntervalSince1970 - ago], replay: true)
        }
        for (index, (_, _, title)) in fixtures.enumerated() {
            send(index + 1, "SessionStart", ago: 300 + Double(index) * 61, fields: ["session_title": title])
            send(index + 1, "UserPromptSubmit", ago: 260, fields: ["prompt": title])
        }
        send(1, "PreToolUse", ago: 45, fields: [
            "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "When a task finishes in another app, should Bellhop play a sound or only show an alert?",
                                           "options": [["label": "Play a sound"], ["label": "Show an alert"]]]]],
        ])
        send(2, "PreToolUse", ago: 14, fields: [
            "tool_name": "Bash", "tool_use_id": "upgrade-check",
            "tool_input": ["command": "swift test --filter 'InstallAndUpgradeTests|ReceiptValidationTests|PreservedHooksTests' --configuration release",
                           "run_in_background": true],
        ])
        send(3, "PreToolUse", ago: 110, fields: [
            "tool_name": "Read", "tool_input": ["file_path": "/demo/Bellhop/KeyboardTests.swift"],
        ])
        send(4, "StopFailure", ago: 138, fields: ["error": "The fixture build timed out while compiling the CLI."])
        send(5, "Stop", ago: 95, fields: [
            "last_assistant_message": "**Finish samples are ready.** Mist keeps the camera housing black.",
        ])
        send(6, "Stop", ago: 80, fields: [
            "last_assistant_message": "**Release notes updated** with guidance on reopening a session.",
        ])
        send(7, "SubagentStart", ago: 20, fields: ["agent_id": "review", "agent_type": "reviewer"])
        send(7, "SubagentStart", ago: 17, fields: ["agent_id": "tests", "agent_type": "tester", "parent_agent_id": "review"])
        return store
    }

    enum AgentTreeWait {
        case none, live, possiblyStale
    }

    static func demoAgentTreeStore(now: Date = Date(), additionalLevels: Int = 0,
                                   wait: AgentTreeWait = .none) throws -> SessionStore {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-agents-\(UUID().uuidString)")
        let rollouts = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.codexHome = home
        store.codexSpoolDirectory = home.appendingPathComponent("spool")
        store.clock = { now }
        // The workers' own models, as their thread records would give them; the host's comes from its hook.
        let workerModels = ["docs": "gpt-6.1-mini", "ux": "gpt-6.2-sol", "build": "gpt-6.1-mini", "review": "gpt-6.2-sol",
                            "tests": "gpt-6.2-sol", "fixtures": "gpt-6.2-sol-experimental-preview-2026"]
        store.detailsLookup = { _, id, _ in TitleLookup.Details(model: workerModels[id], originator: "codex-tui") }
        defer { store.detailsLookup = nil }

        func send(_ name: String, ago: TimeInterval, sessionID: String = "tree", replay: Bool = true,
                  _ payload: [String: Any]) {
            var event = payload
            event["session_id"] = sessionID
            event["hook_event_name"] = name
            store.ingest(["agent": "codex", "event": event, "ts": now.timeIntervalSince1970 - ago], replay: replay)
        }

        let staleAge = AgentSession.subagentExpiry + 20
        send("SessionStart", ago: wait == .possiblyStale ? staleAge + 90 : 480,
             ["session_title": "Verify the new history parser", "model": "gpt-6.2-sol"])
        func requestApproval(for id: String, ago: TimeInterval, detached: Bool = false) {
            send("PermissionRequest", ago: ago, sessionID: detached ? id : "tree", replay: !detached, [
                "agent_id": id, "tool_name": "Bash", "tool_use_id": "parser-tests",
                "tool_input": ["command": "swift test", "description": "Run the parser tests"]
            ])
        }
        let workers = [
            (id: "docs", parent: "tree", path: "/root/documentation"),
            (id: "ux", parent: "tree", path: "/root/interface-accessibility-and-keyboard-navigation-review"),
            (id: "build", parent: "tree", path: "/root/release"),
            (id: "review", parent: "tree", path: "/root/parser-review"),
            (id: "tests", parent: "review", path: "/root/parser-review/test-coverage"),
            (id: "fixtures", parent: "tests", path: "/root/parser-review/test-coverage/parser-fixtures"),
        ]
        let deeper = (0..<additionalLevels).map {
            (id: "worker-\($0)", parent: $0 == 0 ? "fixtures" : "worker-\($0 - 1)", path: "/root/worker-\($0)")
        }
        for (index, worker) in (workers + deeper).enumerated() {
            let staleWaiter = wait == .possiblyStale && worker.id == "ux"
            // An approval from a detached worker can be retained after the worker joins its parent.
            if staleWaiter { requestApproval(for: worker.id, ago: staleAge + 10, detached: true) }
            let rollout = rollouts.appendingPathComponent("rollout-\(worker.id).jsonl")
            let spawn = ["parent_thread_id": worker.parent, "agent_path": worker.path, "agent_role": "default"]
            var header = try JSONSerialization.data(withJSONObject: [
                "type": "session_meta",
                "payload": ["id": worker.id, "source": ["subagent": ["thread_spawn": spawn]]]
            ])
            header.append(10)
            try header.write(to: rollout)
            send("SubagentStart", ago: staleWaiter ? staleAge : 240 - Double(index), replay: !staleWaiter, [
                "agent_id": worker.id, "agent_type": "default", "transcript_path": rollout.path
            ])
        }
        send("PostToolUse", ago: 20, [
            "agent_id": "tests", "tool_name": "Read", "tool_input": ["file_path": "/project/Tests/ParserTests.swift"]
        ])
        if wait == .live { requestApproval(for: "tests", ago: 15) }
        if wait == .possiblyStale { store.prune(now: now, alive: { _ in true }) }
        return store
    }

    /// Five sessions: four in one folder, one Codex, one working row with two subagents and a
    /// shell, one with a dev server still running, one untitled.
    static func demoStore(only: Set<String>? = nil, questionBatch: Bool = false, now date: Date? = nil) -> SessionStore {
        let projects = demoRoot.appendingPathComponent("Projects").path
        let site = "\(projects)/site"
        let store = inlineStore(now: date)
        store.branchLookup = { $0 == site ? "hero-motion" : nil }
        // The fixture's Codex session represents a terminal rollout.
        store.detailsLookup = { agent, _, _ in agent == "codex" ? TitleLookup.Details(originator: "codex-tui") : nil }
        // What each subagent's metadata file would say; nothing here reads a real home.
        let subagentMeta = ["a1": ClaudeSubagentMeta.Info(model: "claude-haiku-5-5", effort: nil),
                            "a2": ClaudeSubagentMeta.Info(model: "claude-sonnet-5-5", effort: "high")]
        store.subagentMetaLookup = { _, agentID in subagentMeta[agentID] }
        defer {
            store.detailsLookup = nil
            store.subagentMetaLookup = nil
        }

        let now = (date ?? Date()).timeIntervalSince1970
        /// `ago` is seconds before now; each session's events run oldest first.
        func send(_ id: String, _ event: [String: Any], ago: Double, extra: [String: Any] = [:]) {
            if let only, !only.contains(id) { return }
            var ev = event
            ev["session_id"] = id
            if ev["cwd"] == nil { ev["cwd"] = projects }
            var envelope: [String: Any] = ["ts": now - ago, "event": ev, "env": demoEnv]
            for (k, v) in extra { envelope[k] = v }
            store.ingest(envelope, replay: true)
        }
        send("d1", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Notch hover feels slow to open", "model": "claude-opus-5-5"], ago: 20 * 60)
        send("d1", ["hook_event_name": "UserPromptSubmit", "prompt": "the island takes a moment to open when I hover, make it feel native"], ago: 14 * 60)
        for (i, task) in [("Explore", "Map click timing"), ("general-purpose", "Audit springs")].enumerated() {
            let ago = i == 0 ? 95.0 : 61.0
            send("d1", ["hook_event_name": "PreToolUse", "tool_name": "Agent",
                        "tool_input": ["subagent_type": task.0, "description": task.1, "run_in_background": true]], ago: ago + 1)
            send("d1", ["hook_event_name": "SubagentStart", "agent_id": "a\(i + 1)", "agent_type": task.0,
                        "transcript_path": "\(projects)/.claude/d1.jsonl"], ago: ago)
        }
        send("d1", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "sh1",
                    "tool_input": ["command": "swift build", "run_in_background": true]], ago: 40)
        send("d1", ["hook_event_name": "PreToolUse", "tool_name": "Edit",
                    "tool_input": ["file_path": "\(projects)/bellhop/Sources/Bellhop/IslandController.swift"]], ago: 20)

        send("d2", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Codex hook installer", "model": "claude-sonnet-5-5"], ago: 12 * 60)
        var questions: [[String: Any]] = [
            ["question": "Install the Codex hooks globally or only for this project?",
             "options": [["label": "Global"], ["label": "This project"], ["label": "Ask each time"]]],
        ]
        if questionBatch { questions.append(["question": "Keep the current hook settings?"]) }
        send("d2", ["hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
                    "tool_input": ["questions": questions]],
             ago: 75, extra: ["tty": "ttys007"])

        send("d3", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Fix flaky history parser test", "model": "gpt-6.2-sol"],
             ago: 13 * 60, extra: ["agent": "codex"])
        send("d3", ["hook_event_name": "Stop", "last_assistant_message": "Fixed: the parser now skips the line cut at a chunk edge. All 42 tests pass."],
             ago: 240, extra: ["agent": "codex"])

        send("d4", ["hook_event_name": "SessionStart", "source": "startup", "cwd": site, "session_title": "Landing page hero animation", "model": "claude-sonnet-5-5"], ago: 15 * 60)
        send("d4", ["hook_event_name": "PreToolUse", "cwd": site, "tool_name": "Bash", "tool_use_id": "dev1",
                    "tool_input": ["command": "npm run dev", "run_in_background": true]], ago: 14 * 60)
        send("d4", ["hook_event_name": "Stop", "cwd": site,
                    "last_assistant_message": "The hero now eases in over 600 ms. The dev server is still running on :5173.",
                    "background_tasks": [["id": "bx1", "type": "shell", "command": "npm run dev"]]], ago: 60)

        send("d5", ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-opus-5-5"], ago: 10 * 60, extra: ["tty": "ttys007"])
        if only?.contains("d6") == true {
            send("d6", ["hook_event_name": "SessionStart", "source": "startup",
                        "session_title": "Check the sidebar spacing"], ago: 120)
            send("d6", ["hook_event_name": "StopFailure", "error": "The test runner timed out."], ago: 12)
        }
        return store
    }

    /// Antigravity CLI beside Claude Code. Antigravity sends no session title, so its rows are named by
    /// their first prompt: one working on a test run, one at your turn with a prompt too long for its row.
    static func demoAntigravityStore(now date: Date = Date()) -> SessionStore {
        let projects = demoRoot.appendingPathComponent("Projects").path
        let store = inlineStore(now: date)
        let now = date.timeIntervalSince1970
        func send(_ id: String, _ event: [String: Any], ago: Double, agent: String, cwd: String) {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = cwd
            store.ingest(["ts": now - ago, "event": ev, "env": demoEnv, "agent": agent], replay: true)
        }
        let api = "\(projects)/api"
        send("a1", ["hook_event_name": "SessionStart", "source": "startup", "model": "auto"],
             ago: 8 * 60, agent: AgentID.agy.rawValue, cwd: api)
        send("a1", ["hook_event_name": "UserPromptSubmit", "prompt": "Run the unit tests and fix whatever fails"],
             ago: 7 * 60, agent: AgentID.agy.rawValue, cwd: api)
        // The installer registers no PreToolUse, so a working Antigravity row never shows a running tool.
        send("a1", ["hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_use_id": "t1",
                    "tool_input": ["command": "npm test"]], ago: 25, agent: AgentID.agy.rawValue, cwd: api)

        let web = "\(projects)/web"
        send("a2", ["hook_event_name": "SessionStart", "source": "startup", "model": "auto"],
             ago: 20 * 60, agent: AgentID.agy.rawValue, cwd: web)
        send("a2", ["hook_event_name": "UserPromptSubmit",
                    "prompt": "Walk through every route in the web app, list the ones that still fetch on the client, and propose which could move to server components without changing the loading states"],
             ago: 19 * 60, agent: AgentID.agy.rawValue, cwd: web)
        send("a2", ["hook_event_name": "Stop"], ago: 3 * 60, agent: AgentID.agy.rawValue, cwd: web)

        send("c1", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Notch hover feels slow to open",
                    "model": "claude-opus-5-5"], ago: 14 * 60, agent: "claude", cwd: projects)
        send("c1", ["hook_event_name": "UserPromptSubmit", "prompt": "make the island feel native"],
             ago: 13 * 60, agent: "claude", cwd: projects)
        send("c1", ["hook_event_name": "Stop", "last_assistant_message": "The island now opens on hover without a pause."],
             ago: 90, agent: "claude", cwd: projects)
        return store
    }

    static let longTitle = "Refactor the Codex hook installer to preserve user hooks and back up config"

    static func demoMatchingFolders() -> SessionStore {
        demoMatchingFolders(now: Date())
    }

    private static func demoMatchingFolders(now date: Date) -> SessionStore {
        let store = inlineStore(now: date)
        let now = date.timeIntervalSince1970
        for (project, tty) in [("api", "ttys001"), ("web", "ttys002")] {
            let cwd = demoRoot.appendingPathComponent("\(project)/src").path
            store.ingest(["ts": now, "tty": tty, "env": demoEnv,
                          "event": ["session_id": project, "hook_event_name": "SessionStart", "cwd": cwd,
                                    "session_title": "Fix the parser", "model": "claude-sonnet-5-5"]], replay: true)
        }
        return store
    }

    /// Four sessions in one folder with no branch to tell them apart: two that started minutes apart
    /// (their start times show) and two long-titled ones that started in the same minute (a short id
    /// shows). The times are fixed, so the render does not change from day to day.
    static func demoSameFolderStore(now: Date = fixtureDate) -> SessionStore {
        let store = inlineStore(now: now)
        let cwd = demoRoot.appendingPathComponent("api").path
        let base = now.timeIntervalSince1970 - (3 * 3600 + 24 * 60)  // 08:00 UTC on the default fixture clock
        func send(_ id: String, _ event: [String: Any], at ts: Double, tty: String) {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = cwd
            store.ingest(["ts": base + ts, "tty": tty, "event": ev, "env": demoEnv], replay: true)
        }
        send("f1", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Fix the parser",
                    "model": "claude-sonnet-5-5"], at: 120, tty: "ttys001")
        send("f2", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Add retries to the sync job",
                    "model": "claude-sonnet-5-5"], at: 2400, tty: "ttys002")
        send("f3", ["hook_event_name": "SessionStart", "source": "startup", "session_title": longTitle,
                    "model": "claude-opus-5-5"], at: 3600, tty: "ttys003")
        send("f4", ["hook_event_name": "SessionStart", "source": "startup", "session_title": longTitle + " in the web app",
                    "model": "claude-opus-5-5"], at: 3630, tty: "ttys004")
        return store
    }

    /// Background work after the turn ended: a subagent's own test run and a main-thread CI watch hold
    /// their rows at working; a main-thread dev server held for `AgentSession.mainShellHold` and then
    /// only lists its command.
    static func demoBackgroundWork(now date: Date = Date()) -> SessionStore {
        let store = inlineStore(now: date)
        let projects = demoRoot.appendingPathComponent("Projects").path
        let now = date.timeIntervalSince1970
        let pids = ["b1": 41001, "b2": 41002, "b3": 41003]
        let folders = ["b1": "drydock", "b2": "site", "b3": "docs"]
        func send(_ id: String, _ event: [String: Any], ago: Double) {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = "\(projects)/\(folders[id] ?? "site")"
            // A pid: the process check can see these shells end, so they may hold the row.
            store.ingest(["ts": now - ago, "event": ev, "env": demoEnv, "pid": pids[id] ?? 0], replay: true)
        }
        send("b1", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Strip the PR scripts",
                    "model": "claude-opus-5-5"], ago: 50 * 60)
        send("b1", ["hook_event_name": "UserPromptSubmit", "prompt": "build WP1 in the background"], ago: 45 * 60)
        send("b1", ["hook_event_name": "PreToolUse", "tool_name": "Agent",
                    "tool_input": ["subagent_type": "builder", "description": "WP1: strip scripts", "run_in_background": true]],
             ago: 44 * 60 + 1)
        send("b1", ["hook_event_name": "SubagentStart", "agent_id": "w1", "agent_type": "builder"], ago: 44 * 60)
        send("b1", ["hook_event_name": "Stop", "last_assistant_message": "WP1 is running in the background.",
                    "background_tasks": [["id": "w1", "type": "subagent", "agent_type": "builder", "description": "WP1: strip scripts"]]],
             ago: 44 * 60 - 5)
        send("b1", ["hook_event_name": "PreToolUse", "agent_id": "w1", "agent_type": "builder", "tool_name": "Bash",
                    "tool_use_id": "g1", "tool_input": ["command": "go test -race ./hack/...", "run_in_background": true]], ago: 6 * 60)
        send("b1", ["hook_event_name": "SubagentStop", "agent_id": "w1", "agent_type": "builder"], ago: 6 * 60 - 3)

        send("b2", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Landing page hero animation",
                    "model": "claude-sonnet-5-5"], ago: 15 * 60)
        send("b2", ["hook_event_name": "UserPromptSubmit", "prompt": "push it and watch CI"], ago: 14 * 60)
        send("b2", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "ci1",
                    "tool_input": ["command": "gh run watch 4821 --exit-status", "run_in_background": true]], ago: 3 * 60)
        send("b2", ["hook_event_name": "Stop", "last_assistant_message": "Pushed. Watching the CI run.",
                    "background_tasks": [["id": "bx1", "type": "shell", "command": "gh run watch 4821 --exit-status"]]], ago: 2 * 60)

        send("b3", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Docs site preview",
                    "model": "claude-sonnet-5-5"], ago: 40 * 60)
        send("b3", ["hook_event_name": "UserPromptSubmit", "prompt": "serve the docs"], ago: 35 * 60)
        send("b3", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_use_id": "dev1",
                    "tool_input": ["command": "npm run dev", "run_in_background": true]], ago: 34 * 60)
        send("b3", ["hook_event_name": "Stop", "last_assistant_message": "The dev server is running on :5173.",
                    "background_tasks": [["id": "bx2", "type": "shell", "command": "npm run dev"]]], ago: 20 * 60)
        // The dev server still runs but outlasted its hold; the tick that sees that is the housekeeping one.
        let commands = [41001: "go test -race ./hack/...", 41002: "gh run watch 4821 --exit-status", 41003: "npm run dev"]
        // Checked the second after its hold ran out, so its row dates "your turn" from then.
        let ran = Date(timeIntervalSince1970: now - 20 * 60).addingTimeInterval(AgentSession.mainShellHold + 1)
        store.prune(now: ran, alive: { _ in true }, descendants: { pid in
            commands[Int(pid)].map {
                [ProcessTree.Descendant(pid: pid + 100, command: demoShellWrapper($0),
                                        started: ran.addingTimeInterval(-40 * 60))]
            } ?? []
        })
        return store
    }

    /// The argv Claude Code runs a Bash command under, as `ShellLiveness.claudeScript` reads it.
    private static func demoShellWrapper(_ command: String) -> String {
        "/bin/zsh -c source /Users/demo/.claude/shell-snapshots/snapshot-zsh-1.sh 2>/dev/null || true && eval '\(command)' < /dev/null"
    }

    /// Three sessions in long, similar folders: the label keeps each one's first component and the basename.
    static func demoLongFolders() -> SessionStore {
        demoLongFolders(now: Date())
    }

    private static func demoLongFolders(now date: Date) -> SessionStore {
        let store = inlineStore(now: date)
        let now = date.timeIntervalSince1970
        for (project, tty) in [("customer-portal", "ttys001"), ("customer-admin", "ttys002"), ("tools", "ttys003")] {
            let cwd = demoRoot.appendingPathComponent("\(project)/service-platform-integration-production/src").path
            store.ingest(["ts": now, "tty": tty, "env": demoEnv,
                          "event": ["session_id": project, "hook_event_name": "SessionStart", "cwd": cwd,
                                    "session_title": "Fix the parser", "model": "claude-sonnet-5-5"]], replay: true)
        }
        return store
    }

    /// A fake repository under `demoRoot`: the main checkout `Projects/bellhop` on `main` and three
    /// linked worktrees under `bellhop-worktrees`, the last detached at a commit starting `7d7d3fe`.
    /// Four sessions: Claude in `codex-picker-resume`, Codex in `install-main`, Claude in the main
    /// checkout, and Claude in `finder-keys` on a branch too long for its row. Pull requests are
    /// injected by branch; there is no watcher and no gh.
    static func demoGitContextStore(root: URL = demoRoot, installHead: String? = nil, mainBranch: String = "main",
                                    mainTitle: String = "Tidy the release notes", now date: Date? = nil) -> SessionStore {
        let fm = FileManager.default
        let main = root.appendingPathComponent("Projects/bellhop", isDirectory: true)
        let trees = root.appendingPathComponent("bellhop-worktrees", isDirectory: true)
        let commit = "7d7d3fe0123456789abcdef0123456789abcdef0"
        let worktrees: [(name: String, head: String)] = [
            ("codex-picker-resume", "ref: refs/heads/feat/codex-picker-resume"),
            ("install-main", installHead.map { "ref: refs/heads/\($0)" } ?? commit),
            ("finder-keys", "ref: refs/heads/feat/session-finder-keyboard-reach-and-usage-strip"),
        ]
        func write(_ text: String, to url: URL) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        write("ref: refs/heads/\(mainBranch)\n", to: main.appendingPathComponent(".git/HEAD"))
        for (name, head) in worktrees {
            let gitDir = main.appendingPathComponent(".git/worktrees/\(name)", isDirectory: true)
            write(head + "\n", to: gitDir.appendingPathComponent("HEAD"))
            write("../..\n", to: gitDir.appendingPathComponent("commondir"))
            let tree = trees.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: tree.appendingPathComponent("Sources", isDirectory: true), withIntermediateDirectories: true)
            write("gitdir: \(gitDir.path)\n", to: tree.appendingPathComponent(".git"))
        }

        let store = inlineStore(now: date)
        store.detailsLookup = { agent, _, _ in agent == "codex" ? TitleLookup.Details(originator: "codex-tui") : nil }
        defer { store.detailsLookup = nil }
        let now = (date ?? Date()).timeIntervalSince1970
        func send(_ id: String, _ event: [String: Any], ago: Double, cwd: String, agent: String = "claude") {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = cwd
            store.ingest(["ts": now - ago, "event": ev, "env": demoEnv, "agent": agent], replay: true)
        }
        func start(_ id: String, title: String, model: String, cwd: String, agent: String = "claude") {
            send(id, ["hook_event_name": "SessionStart", "source": "startup", "session_title": title, "model": model],
                 ago: 9 * 60, cwd: cwd, agent: agent)
        }
        let picker = trees.appendingPathComponent("codex-picker-resume").path
        let install = trees.appendingPathComponent("install-main").path
        let finder = trees.appendingPathComponent("finder-keys/Sources").path

        start("g1", title: "Resume Codex sessions from the picker", model: "claude-opus-5-5", cwd: picker)
        send("g1", ["hook_event_name": "PreToolUse", "tool_name": "Edit",
                    "tool_input": ["file_path": "\(picker)/Sources/Picker.swift"]], ago: 30, cwd: picker)
        start("g2", title: "Reinstall the hooks on main", model: "gpt-6.2-sol", cwd: install, agent: "codex")
        send("g2", ["hook_event_name": "Stop", "last_assistant_message": "Reinstalled. The hooks match main."],
             ago: 120, cwd: install, agent: "codex")
        start("g3", title: mainTitle, model: "claude-opus-5-5", cwd: main.path)
        send("g3", ["hook_event_name": "Stop", "last_assistant_message": "Done. The notes are in order."],
             ago: 200, cwd: main.path)
        start("g4", title: "Reach every finder result from the keyboard", model: "claude-sonnet-5-5", cwd: finder)
        send("g4", ["hook_event_name": "PreToolUse", "tool_name": "Edit",
                    "tool_input": ["file_path": "\(finder)/Finder.swift"]], ago: 15, cwd: finder)

        if let repository = store.sessions["g1"]?.checkout?.repository {
            func pull(_ number: Int, draft: Bool) -> PullRequest? {
                URL(string: "https://github.com/example/bellhop/pull/\(number)").map {
                    PullRequest(number: number, isDraft: draft, url: $0)
                }
            }
            var byBranch: [String: PullRequest] = [:]
            byBranch["feat/codex-picker-resume"] = pull(27, draft: true)
            byBranch["feat/session-finder-keyboard-reach-and-usage-strip"] = pull(131, draft: false)
            store.setPullRequests(byBranch, forRepository: repository)
        }
        return store
    }

    /// The git context sessions, each on a branch with an open pull request: failed, pending and
    /// passed checks, and one whose branch leaves the verdict no room. A root of its own keeps its
    /// branches apart from the other fixture's.
    static func demoPullRequestChecksStore(now: Date = Date(), root: URL = demoRoot) -> SessionStore {
        let store = demoGitContextStore(root: root.appendingPathComponent("pr-verdicts", isDirectory: true),
                                        installHead: "fix/hook-reinstall", mainBranch: "docs/notes",
                                        mainTitle: longTitle, now: now)
        guard let repository = store.sessions["g1"]?.checkout?.repository else { return store }
        var byBranch: [String: PullRequest] = [:]
        let pulls: [(session: String, number: Int, draft: Bool, checks: PullRequest.CheckStatus)] = [
            ("g1", 27, true, .failure), ("g2", 88, false, .pending), ("g3", 9, false, .success),
            ("g4", 131, false, .pending),
        ]
        for pull in pulls {
            guard let branch = store.sessions[pull.session]?.checkout?.branch,
                  let url = URL(string: "https://github.com/example/bellhop/pull/\(pull.number)") else { continue }
            byBranch[branch] = PullRequest(number: pull.number, isDraft: pull.draft, url: url, checkStatus: pull.checks)
        }
        store.setPullRequests(byBranch, forRepository: repository)
        return store
    }

    /// Sessions that opened pull requests: five from `main` with one failing, one more beside a
    /// branch's own, and a single one.
    static func demoOpenedPullRequestsStore(now date: Date = Date(), root: URL = demoRoot) -> SessionStore {
        let root = root.appendingPathComponent("opened-prs", isDirectory: true)
        let main = root.appendingPathComponent("Projects/lighthouse", isDirectory: true)
        let tree = root.appendingPathComponent("lighthouse-worktrees/map-tiles", isDirectory: true)
        let gitDir = main.appendingPathComponent(".git/worktrees/map-tiles", isDirectory: true)
        func write(_ text: String, to url: URL) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        write("ref: refs/heads/main\n", to: main.appendingPathComponent(".git/HEAD"))
        write("ref: refs/heads/feat/map-tiles\n", to: gitDir.appendingPathComponent("HEAD"))
        write("../..\n", to: gitDir.appendingPathComponent("commondir"))
        write("gitdir: \(gitDir.path)\n", to: tree.appendingPathComponent(".git"))

        let store = inlineStore(now: date)
        let now = date.timeIntervalSince1970
        func link(_ number: Int) -> String { "https://github.com/example/lighthouse/pull/\(number)" }
        func run(_ id: String, title: String, cwd: URL, opened: [Int], reply: String, ago: Double) {
            func send(_ event: [String: Any], ago: Double) {
                var event = event
                event["session_id"] = id
                event["cwd"] = cwd.path
                store.ingest(["ts": now - ago, "event": event, "env": demoEnv], replay: true)
            }
            send(["hook_event_name": "SessionStart", "source": "startup", "session_title": title,
                  "model": "claude-opus-5-5"], ago: 9 * 60)
            send(["hook_event_name": "PostToolUse", "tool_name": "Bash",
                  HookDialect.openedPullRequestsKey: opened.map(link)], ago: ago + 1)
            send(["hook_event_name": "Stop", "last_assistant_message": reply], ago: ago)
        }
        run("o1", title: "Split the sync rewrite", cwd: main, opened: [44, 45, 46, 47, 48],
            reply: "Five pull requests are open. One has a failing check.", ago: 40)
        run("o2", title: "Draw the map tiles", cwd: tree, opened: [52],
            reply: "Opened a second pull request for the fixtures.", ago: 90)
        run("o3", title: "Fix the typo in the welcome text", cwd: main, opened: [41],
            reply: "The pull request is open.", ago: 150)

        guard let repository = store.sessions["o2"]?.checkout?.repository else { return store }
        let listed: [[String: Any]] = [39, 41, 44, 45, 46, 47, 48, 52].map { number in
            let conclusion = number == 46 ? "FAILURE" : "SUCCESS"
            return ["number": number, "headRefName": number == 39 ? "feat/map-tiles" : "change-\(number)",
                    "isDraft": number == 48, "url": link(number), "isCrossRepository": false,
                    "statusCheckRollup": [["__typename": "CheckRun", "name": "tests", "status": "COMPLETED",
                                           "conclusion": conclusion]]]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: listed) else { return store }
        store.setShowsOpenedPullRequests(true)
        store.setPullRequestList(PullRequestList(data, started: date), forRepository: repository)
        return store
    }

    /// A title that fills the column, with folder and branch to fit beside it: the meta has to
    /// move under the title, and a plainly long one next to it.
    static func demoLongTitleStore(now date: Date = Date(), root: URL = demoRoot) -> SessionStore {
        let store = inlineStore(now: date)
        let projects = root.appendingPathComponent("Projects").path
        let site = "\(projects)/site"
        let siteGit = root.appendingPathComponent("Projects/site/.git", isDirectory: true)
        try? FileManager.default.createDirectory(at: siteGit, withIntermediateDirectories: true)
        try? "ref: refs/heads/hero-motion\n".write(to: siteGit.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        let now = date.timeIntervalSince1970
        func send(_ id: String, _ event: [String: Any], ago: Double, cwd: String) {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = cwd
            store.ingest(["ts": now - ago, "event": ev, "env": demoEnv], replay: true)
        }
        send("l1", ["hook_event_name": "SessionStart", "source": "startup", "session_title": longTitle,
                    "model": "claude-sonnet-5-5"], ago: 9 * 60, cwd: site)
        send("l1", ["hook_event_name": "PreToolUse", "tool_name": "Edit",
                    "tool_input": ["file_path": "\(site)/installer.swift"]], ago: 20, cwd: site)
        send("l2", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Tighten the pricing table",
                    "model": "claude-opus-5-5"], ago: 8 * 60, cwd: projects)
        send("l2", ["hook_event_name": "Stop", "last_assistant_message": "Done. The table now wraps on mobile."], ago: 90, cwd: projects)
        send("l3", ["hook_event_name": "SessionStart", "source": "startup", "session_title": "Fix the flaky history parser test",
                    "model": "claude-sonnet-5-5"], ago: 7 * 60, cwd: site)
        send("l3", ["hook_event_name": "Stop", "last_assistant_message": "Fixed."], ago: 60, cwd: site)
        return store
    }

    /// Smart titles and a summary, as the classifier would have set them. `m1` and `m3` have no
    /// title from the agent; `m2` has a two-question ask with a summary over the agent's own words;
    /// `m4` has a smart title that fills the column.
    static func demoSmartStore(now date: Date = Date()) -> SessionStore {
        let store = inlineStore(now: date)
        let projects = demoRoot.appendingPathComponent("Projects").path
        let now = date.timeIntervalSince1970
        func send(_ id: String, _ event: [String: Any], ago: Double) {
            var ev = event
            ev["session_id"] = id
            ev["cwd"] = projects
            store.ingest(["ts": now - ago, "event": ev, "env": demoEnv], replay: true)
        }
        send("m1", ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-opus-5-5"], ago: 14 * 60)
        send("m1", ["hook_event_name": "UserPromptSubmit",
                    "prompt": "the island takes a moment to open when I hover, make it feel native"], ago: 12 * 60)
        send("m1", ["hook_event_name": "PreToolUse", "tool_name": "Edit",
                    "tool_input": ["file_path": "\(projects)/bellhop/Sources/Bellhop/IslandController.swift"]], ago: 20)
        send("m2", ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-sonnet-5-5"], ago: 11 * 60)
        send("m2", ["hook_event_name": "UserPromptSubmit", "prompt": "set up the Codex hooks for the installer"], ago: 10 * 60)
        send("m2", ["hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
                    "tool_input": ["questions": [
                        ["question": "Before I touch the installer: should the Codex hooks be installed globally in the home folder or only for this project, and should I back up the existing hooks file first?",
                         "options": [["label": "Global"], ["label": "This project"], ["label": "Ask each time"]]],
                        ["question": "Keep the existing user hooks when the file already has some?"],
                    ]]], ago: 75)
        send("m3", ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-opus-5-5"], ago: 13 * 60)
        send("m3", ["hook_event_name": "UserPromptSubmit", "prompt": "the history parser test fails every few runs"], ago: 12 * 60)
        send("m3", ["hook_event_name": "Stop", "last_assistant_message": "Fixed: the parser now skips the line cut at a chunk edge. All 42 tests pass."],
             ago: 240)
        send("m4", ["hook_event_name": "SessionStart", "source": "startup", "model": "claude-sonnet-5-5"], ago: 9 * 60)
        send("m4", ["hook_event_name": "UserPromptSubmit", "prompt": "make the Codex hook installer keep my hooks"], ago: 8 * 60)
        send("m4", ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": "swift test"]], ago: 15)
        store.setSmartTitle("Speed up the island opening on hover", for: "m1")
        store.setSmartTitle("Codex hook installer setup", for: "m2")
        if let attention = store.sessions["m2"]?.attention {
            store.setAttentionSummary("Install Codex hooks globally or per project, back up first, and keep existing hooks?",
                                      for: "m2", matching: attention)
        }
        store.setSmartTitle("Fix flaky history parser test", for: "m3")
        store.setSmartTitle(longTitle, for: "m4")
        return store
    }

    static func demoLongHistory(now: Date = Date()) -> [HistoryEntry] {
        let projects = demoRoot.appendingPathComponent("Projects").path
        func e(_ n: Int, _ proj: String, _ title: String, ago: TimeInterval) -> HistoryEntry {
            HistoryEntry(id: String(format: "0a1b2c3d-0001-4000-8000-%012x", n), agent: "claude", cwd: "\(projects)/\(proj)",
                         title: title, lastActive: now.addingTimeInterval(-ago), origin: .unknown, originator: nil)
        }
        return [
            e(1, "site", longTitle, ago: 40 * 60),
            e(2, "site", "Why does the island get stuck open after the menu closes on an external display", ago: 5 * 3600),
            e(3, "atlas", "Rename the hook installer flags", ago: 26 * 3600),
        ]
    }

    /// Nothing is working or needs you, and the only finished session is 20 minutes old.
    static func demoQuietStore() -> SessionStore {
        demoQuietStore(now: Date())
    }

    private static func demoQuietStore(now date: Date) -> SessionStore {
        let store = inlineStore(now: date)
        let projects = demoRoot.appendingPathComponent("Projects").path
        let now = date.timeIntervalSince1970
        for (id, ago) in [("q1", 25 * 60.0), ("q2", 20 * 60.0)] {
            store.ingest(["ts": now - ago - 5, "event": ["session_id": id, "hook_event_name": "SessionStart", "cwd": projects]], replay: true)
            store.ingest(["ts": now - ago, "event": ["session_id": id, "hook_event_name": "Stop", "cwd": projects,
                                                    "last_assistant_message": "Done."]], replay: true)
        }
        return store
    }

    /// A stand-in for wallpaper, menu bar and the physical notch.
    struct Backdrop: View {
        static let clockLabel = "Fri 11:24"
        var notch = CGSize(width: 200, height: 37)
        var hasNotch = true

        var body: some View {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(hex: "2B3550"), Color(hex: "6E6A86"), Color(hex: "C9A79A")],
                               startPoint: .top, endPoint: .bottom)
                Rectangle().fill(.black.opacity(0.28)).frame(height: notch.height)
                HStack {
                    Text("  Terminal   Shell   Edit   View   Window   Help")
                    Spacer()
                    Text("\(Self.clockLabel)  ")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(height: notch.height)
                if hasNotch {
                    UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                        .fill(.black)
                        .frame(width: notch.width, height: notch.height)
                }
            }
        }
    }
}

extension Snapshot {
    /// The settings pages and their states, each `SettingsView` in the island's surface at the settings size,
    /// then the kit sheet: every piece of the settings kit once.
    @MainActor static func writeSettingsShots(_ out: URL) {
        for shot in SettingsDemoState.allCases {
            writeSettingsShot(SettingsModel.demo(shot), hover: shot.hover, to: out.appendingPathComponent("\(shot.fileName).png"))
        }
        for shot in SettingsMenuDemoState.allCases {
            writeSettingsShot(SettingsModel.demo(shot), hover: shot.hover, to: out.appendingPathComponent("\(shot.fileName).png"))
            if shot == .usageThreeProviders {
                writeSettingsShot(SettingsModel.demo(shot), hover: nil, contrast: true,
                                  to: out.appendingPathComponent("\(shot.fileName)-contrast.png"))
            }
        }
        let unreachable = SettingsModel.demo(.hooksApprovalClaude)
        unreachable.approvalSocket = ApprovalSocketStatus(failed: true)
        writeSettingsShot(unreachable, hover: nil, to: out.appendingPathComponent("settings-hooks-approval-unreachable.png"))
        for shot in PhoneSettingsDemoState.allCases {
            writeSettingsShot(shot.makeModel(), hover: shot.hover, to: out.appendingPathComponent("\(shot.fileName).png"))
        }
        for shot in AgentsDemoState.allCases {
            writeSettingsShot(agentsModel(shot), hover: nil, to: out.appendingPathComponent("\(shot.fileName).png"))
        }
        for shot in SmartSettingsDemoState.allCases {
            writeSettingsShot(shot.makeModel(), hover: shot.hover, to: out.appendingPathComponent("\(shot.fileName).png"))
        }
        write(SettingsKitSheet().environment(\.bellhopSnapshot, true), out.appendingPathComponent("settings-kit.png"))
    }

    /// An Agents shot: the page, or the root for the one that shows its warning.
    @MainActor private static func agentsModel(_ shot: AgentsDemoState) -> SettingsModel {
        let model = SettingsModel.demo(
            route: shot.route.map(SettingsRoute.agents) ?? .root, agents: AgentsSettingsModel.demo(shot),
            agentsScroll: AgentsSnapshotScroll(toEnd: shot.scrollsToEnd, offset: 0))
        model.updateSystem { $0 = .healthy }
        return model
    }

    /// One settings page in the island's surface at its own height, over the fake menu bar.
    @MainActor private static func writeSettingsShot(_ model: SettingsModel, hover: SettingsAction?, contrast: Bool = false,
                                                     to url: URL) {
        let ui = IslandUI(appearance: model.appearance)
        ui.notch = CGSize(width: 200, height: 37)
        ui.mode = .expanded
        ui.hovered = hover.map { .settings($0) }
        let frame = SettingsView.bodySize(notch: ui.notch, pageHeight: model.pageHeight)
        let w: CGFloat = 760
        let h = frame.height + 60
        let view = ZStack(alignment: .top) {
            Backdrop().frame(width: w, height: h)
            SettingsIslandFrame(model: model, ui: ui)
                .frame(width: w, height: h, alignment: .top)
        }
        .frame(width: w, height: h)
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        .environment(\.bellhopSnapshotContrast, contrast)
        write(view, url)
    }
}

/// The Smart Titles pages and the root row, with fixed state: nothing is read from this Mac and nothing is sent.
enum SmartSettingsDemoState: String, CaseIterable {
    case off, needsKey = "needs-key", ready, tested, rejected, unreadableKey = "key-unreadable", command
    case commandMissing = "command-missing"
    case commandTestFailed = "command-test-failed"
    case keySaved = "key-saved", commandReplacement = "command-replacement"
    case model, modelList = "model-list", modelListFailed = "model-list-failed", modelBadID = "model-bad-id", sent
    case modelKeyUnreadable = "model-key-unreadable", modelKeyDenied = "model-key-denied"
    case modelNotFound = "model-not-found"
    case rootReady = "root-ready", rootRejected = "root-rejected"
    case onDevice = "on-device", onDeviceAIOff = "on-device-ai-off", onDeviceNotReady = "on-device-not-ready"
    case onDeviceIneligible = "on-device-ineligible", onDeviceIneligibleSelected = "on-device-ineligible-selected"
    case onDeviceOldMacOS = "on-device-old-macos", onDeviceNotInBuild = "on-device-not-in-build"
    case onDeviceTested = "on-device-tested", onDeviceTooLong = "on-device-too-long"
    case onDeviceNotResponding = "on-device-not-responding", commandTitlesOnly = "command-titles-only"
    case rootOnDeviceNotReady = "root-on-device-not-ready", rootOnDeviceNotResponding = "root-on-device-not-responding"

    var fileName: String {
        switch self {
        case .rootReady, .rootRejected, .rootOnDeviceNotReady, .rootOnDeviceNotResponding:
            "settings-\(rawValue.replacingOccurrences(of: "root-", with: "root-smart-"))"
        default: "settings-smart-\(rawValue)"
        }
    }

    var route: SettingsRoute {
        switch self {
        case .model, .modelList, .modelListFailed, .modelKeyUnreadable, .modelKeyDenied, .modelBadID, .modelNotFound: .smartModel
        case .sent: .smartSent
        case .rootReady, .rootRejected, .rootOnDeviceNotReady, .rootOnDeviceNotResponding: .root
        default: .smart
        }
    }

    var hover: SettingsAction? {
        switch self {
        case .keySaved: .smart(.select(.claudeAPI))
        case .modelList: .smart(.chooseModel("claude-opus-4-1-20250805"))
        case .rootReady: .openPage(.smart)
        default: nil
        }
    }

    var state: SmartSettingsState {
        var s = SmartSettingsState()
        let key = SmartKeyStatus.stored(hint: "4Fq9")
        switch self {
        case .off: break
        case .needsKey: s.provider = .claudeAPI
        case .keySaved: s.keyStatus = key
        case .ready, .rootReady, .model, .modelList, .modelListFailed, .modelKeyUnreadable, .modelKeyDenied, .modelBadID:
            s.provider = .claudeAPI; s.keyStatus = key; s.requestsToday = 37
        case .tested:
            s.provider = .claudeAPI; s.keyStatus = key; s.requestsToday = 38
            s.test = .passed(title: "Speed up island hover", seconds: 0.8)
        case .rejected, .rootRejected:
            s.provider = .claudeAPI; s.keyStatus = key; s.problem = .keyRejected; s.requestsToday = 12
        case .unreadableKey:
            s.provider = .claudeAPI; s.keyStatus = key; s.problem = .keyUnreadable; s.requestsToday = 12
        case .command:
            s.provider = .command; s.commandStatus = .chosen(fileName: "title-writer"); s.commandModel = "haiku"
            s.requestsToday = 9
        case .commandReplacement:
            s.provider = .command; s.commandStatus = .chosen(fileName: "title-writer")
            s.pendingCommandStatus = .chosen(fileName: "my-local-title-writer")
        case .commandMissing:
            s.provider = .command; s.commandStatus = .notFound(fileName: "title-writer")
        case .commandTestFailed:
            s.provider = .command; s.commandStatus = .chosen(fileName: "title-writer"); s.requestsToday = 3
            s.test = .failed(reason: SmartCopy.reason(for: .commandFailed, timeout: 20))
        case .modelNotFound:
            s.provider = .claudeAPI; s.keyStatus = key; s.model = "claude-opus-9-9"; s.problem = .modelNotFound
            s.requestsToday = 4
        case .sent: break
        case .onDevice:
            s.provider = .onDevice; s.requestsToday = 14
        case .onDeviceAIOff:
            s.provider = .onDevice; s.onDeviceStatus = .appleIntelligenceOff
        case .onDeviceNotReady, .rootOnDeviceNotReady:
            s.provider = .onDevice; s.onDeviceStatus = .notReady
        case .onDeviceIneligible:
            s.onDeviceStatus = .notEligible
        case .onDeviceIneligibleSelected:
            s.provider = .onDevice; s.onDeviceStatus = .notEligible
        case .onDeviceOldMacOS:
            s.onDeviceStatus = .needsMacOS26
        case .onDeviceNotInBuild:
            s.onDeviceStatus = .notInBuild
        case .onDeviceTested:
            s.provider = .onDevice; s.requestsToday = 15
            s.test = .passed(title: "Speed up hover", seconds: 0.7)
        case .onDeviceTooLong:
            s.provider = .onDevice; s.requestsToday = 15
            s.test = .failed(reason: SmartCopy.reason(for: .overLimit))
        case .onDeviceNotResponding, .rootOnDeviceNotResponding:
            s.provider = .onDevice; s.problem = .notResponding; s.requestsToday = 20
        case .commandTitlesOnly:
            s.provider = .command; s.commandStatus = .chosen(fileName: "ollama-classifier"); s.commandModel = "llama3.2"
            s.refusedTask = .turnSummary; s.requestsToday = 31
        }
        switch self {
        case .modelList:
            s.modelList = .loaded([
                ClaudeModel(id: "claude-opus-4-1-20250805", name: "Claude Opus 4.1", created: Date(timeIntervalSince1970: 1_754_000_000)),
                ClaudeModel(id: "claude-3-7-sonnet-20250219", name: "Claude Sonnet 3.7", created: Date(timeIntervalSince1970: 1_740_000_000)),
            ] + SmartModels.builtIn.map { ClaudeModel(id: $0.id, name: $0.name, created: Date(timeIntervalSince1970: 1_760_000_000)) })
        case .modelListFailed: s.modelList = .failed
        case .modelKeyUnreadable: s.modelList = .keyUnavailable
        case .modelKeyDenied: s.modelList = .keyUnavailable; s.problem = .keyAccessDenied
        default: break
        }
        return s
    }

    @MainActor
    func makeModel() -> SettingsModel {
        let smart = SmartSettingsModel(state: state)
        if self == .modelBadID { smart.setModelIDText("opus 4"); smart.commitDrafts() }
        return SettingsModel.demo(route: route, smart: smart)
    }
}

enum PhoneSettingsDemoState: String, CaseIterable {
    case setup, manual, configured, externalOn = "external-on", subscription, mixed, antigravity, paused, disconnect
    case scan, compare, expired
    case equalCounts = "equal-counts", configuredEnd = "configured-end"
    case testError = "test-error"
    case rootPaused = "root-phone-paused"

    var fileName: String { self == .rootPaused ? "settings-\(rawValue)" : "settings-phone-\(rawValue)" }

    var hover: SettingsAction? {
        switch self {
        case .externalOn: return .phone(.toggleExternalAlerts)
        case .mixed: return .phone(.toggleMoment(.claude, .finished))
        case .antigravity: return .phone(.toggleMoment(.agy, .finished))
        case .disconnect: return .phone(.cancelDisconnect)
        default: return nil
        }
    }

    /// `fromEnd` overrides where the list is drawn from, to compare a state with its top-of-list render.
    @MainActor
    func makeModel(fromEnd: Bool? = nil) -> SettingsModel {
        let phone = PhoneSettingsModel(previewSetup: setupFixture,
                                       externalAlertsEnabled: self == .externalOn,
                                       copy: { _ in false })
        phone.notifications = PhoneNotifications(secrets: FixtureStore(data: configFixture),
                                                 presence: FixturePresence(), clock: FixtureClock(),
                                                 makeTransport: { _, _ in FixtureTransport() })
        phone.confirmingDisconnect = self == .disconnect
        if self == .testError { phone.testResult = .failed }
        return SettingsModel.demo(route: route, phone: phone, listAtEnd: fromEnd ?? drawsFromEnd)
    }

    /// The states the live page scrolls to the end for: the rest of the list, the open disconnect question
    /// and a test alert's result.
    var drawsFromEnd: Bool { [.configuredEnd, .disconnect, .testError].contains(self) }

    private var route: SettingsRoute {
        switch self {
        case .rootPaused: return .root
        case .manual, .scan, .compare, .expired: return .phonePairing
        case .mixed: return .phoneAlerts(.claude)
        case .antigravity: return .phoneAlerts(.agy)
        case .subscription: return .phoneSubscription
        default: return .phone
        }
    }

    private var setupFixture: PhonePairing.State? {
        switch self {
        case .manual: return .manual(.init(server: "https://relay.example", topic: "bellhop-example-private-topic"))
        case .scan: return .scan(URL(string: "https://pairing.example/bellhop/#example-pairing")!)
        case .compare: return .compare(code: "241803")
        case .expired: return .failed(.expired)
        default: return nil
        }
    }

    private var configFixture: Data? {
        switch self {
        case .setup, .manual, .scan, .compare, .expired: return nil
        default:
            var config = RelayConfig(secret: Data(repeating: 0, count: 32))
            config.server = "https://relay.example"
            if self == .paused || self == .rootPaused { config.paused = true }
            if self == .mixed { config.alerts = ["claude": ["finished": false]] }
            if self == .antigravity { config.alerts = ["agy": ["finished": true]] }
            if self == .equalCounts { config.alerts = ["claude": ["finished": false], "codex": ["error": false]] }
            return try? StrictJSON.encode(config)
        }
    }

    private enum FixtureError: Error { case offline }
    private struct FixtureStore: SecretStore {
        let data: Data?
        func load() throws -> Data? { data }
        func save(_ data: Data) throws { throw FixtureError.offline }
        func delete() throws { throw FixtureError.offline }
    }
    private struct FixturePresence: PresenceSource {
        func isAway(threshold: TimeInterval) -> Bool { false }
    }
    private struct FixtureTransport: AlertTransport {
        func publish(topic: String, json: [String: Any]) async throws { throw FixtureError.offline }
        func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { $0.finish(throwing: FixtureError.offline) }
        }
    }
    private struct FixtureClock: RelayClock {
        var now: Date { Date(timeIntervalSince1970: 0) }
        var uptime: TimeInterval { 0 }
    }
}

/// Each harness by each state: the 32 pt mark with its dot, the state's name under it; then the
/// three 16 pt history icons.
struct MarkSheet: View {
    static let agents = ["claude", "codex", "other"]
    static let phases: [Phase] = [.attention, .yourTurn, .working, .error, .idle]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Self.agents, id: \.self) { agent in
                HStack(spacing: 0) {
                    Text(agent).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text3)
                        .frame(width: 70, alignment: .leading)
                    ForEach(Self.phases, id: \.self) { phase in
                        VStack(spacing: 8) {
                            HarnessMark(phase: phase, agent: agent)
                            Text(phase.legend).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text2)
                        }
                        .frame(width: 110)
                    }
                }
            }
            HStack(spacing: 24) {
                Text("history").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text3)
                    .frame(width: 46, alignment: .leading)
                ForEach(Self.agents, id: \.self) { agent in
                    HarnessIcon(agent: agent, size: 16).opacity(0.7)
                }
            }
        }
        .padding(24)
        .background(Theme.surface)
        .environment(\.colorScheme, .dark)
    }
}

/// The five states side by side: the mark with its dot, the 6 pt dot beside the state's name and
/// hex, and the 5 pt wing dots.
struct StateLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach(MarkSheet.phases, id: \.self) { p in
                VStack(alignment: .leading, spacing: 10) {
                    HarnessMark(phase: p, agent: "claude").padding(.leading, 10)
                    HStack(spacing: 8) {
                        Circle().fill(p.tint).frame(width: 6, height: 6)
                        Text(p.legend).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 0)
                        Text(p.tintHex).font(.system(size: 10)).foregroundStyle(Theme.text3)
                    }
                    .padding(.horizontal, 10)
                }
                .frame(width: 150)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 4) {
                Text("wing dots at 5 pt:").font(.system(size: 10)).foregroundStyle(Theme.text3)
                ForEach(MarkSheet.phases, id: \.self) { q in
                    Circle().fill(q.tint).frame(width: 5, height: 5)
                }
            }
            .offset(y: 22)
        }
        .padding(EdgeInsets(top: 14, leading: 20, bottom: 36, trailing: 20))
        .background(Theme.surface)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - The approval card

/// The approval card in each state a user can meet it in. The requests are fixtures: nothing here
/// is read from this Mac, and no shot shows a real request.
enum ApprovalDemo: String, CaseIterable {
    case armed, unarmed, hoverOpened = "hover-opened", longCommand = "long-command", tooLong = "too-long"
    case notShown = "not-shown"
    case editEscape = "edit-escape", queue, codex, codexNetwork = "codex-network", peek, highlighted
    case longTitle = "long-title", realNotch = "real-notch", contrast = "increase-contrast"
    case notification = "notification", notificationReview = "notification-open", notificationTooLong = "notification-too-long"
    case notificationRealNotch = "notification-open-real-notch", notificationLongTitle = "notification-open-long-title"

    var fileName: String { "17-approval-\(rawValue)" }

    var mode: IslandMode { peek == nil ? .expanded : .peek }
    var peek: String? {
        switch self {
        case .peek: "p1"
        case .notification: Self.notificationSession.id
        default: nil
        }
    }
    var isNotificationReview: Bool {
        switch self {
        case .notificationReview, .notificationTooLong, .notificationRealNotch, .notificationLongTitle: true
        default: false
        }
    }
    var referenceDate: Date? { self == .notification || isNotificationReview ? Snapshot.fixtureDate : nil }
    var hover: IslandTarget? { self == .highlighted ? .approvalCard : nil }
    var notices: [StatusNotice] { self == .realNotch ? [.restartAfterUpdate] : [] }
    private var userOpened: Bool { self != .hoverOpened && peek == nil }
    private var armed: Bool { userOpened && self != .unarmed }

    /// The notch of a Mac with a camera housing, from the display geometry the app lays out against
    /// (the same fixture as the tests': a 1512 x 982 panel with a 37 pt safe area and 656 pt of
    /// menu bar either side of the housing).
    var notch: CGSize? {
        guard self == .realNotch || self == .notificationRealNotch else { return nil }
        let display = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                  visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
                                  safeAreaTop: 37, auxiliaryLeftWidth: 656, auxiliaryRightWidth: 656)
        return DisplayGeometry.placement(on: display).notch
    }

    var store: SessionStore {
        store(now: referenceDate)
    }

    func store(now: Date?) -> SessionStore {
        Self.store(sessions, requests: requests, runningChecker: self == .queue, referenceDate: now)
    }

    func display(sessions live: [AgentSession], at now: Date) -> ApprovalDisplay {
        let requests = self.requests.enumerated().map { i, spec in
            LocalRequest(id: "r\(i)", agent: spec.session.agent, sessionID: spec.session.id, agentID: nil, tool: spec.tool,
                         cwd: spec.session.cwd,
                         detail: ApprovalDetail.render(tool: spec.tool, input: spec.input, cwd: spec.session.cwd,
                                                       oversize: spec.input == nil, agent: AgentID(rawValue: spec.session.agent),
                                                       home: Snapshot.demoRoot.path),
                         offeredAt: -spec.age, inputDigest: spec.input.flatMap(canonicalDigest))
        }
        let queues = ApprovalQueues(requests: requests)
        var display = ApprovalDisplay()
        display.open = queues.open
        display.position = queues.position
        display.stubs = queues.stubs
        display.userOpened = userOpened
        display.armed = armed
        display.waiting = Set(requests.map(\.sessionID))
        for (i, spec) in self.requests.enumerated() { display.since["r\(i)"] = now.addingTimeInterval(-spec.age) }
        return display
    }

    // MARK: Fixtures

    private struct SessionSpec {
        var id: String
        var title: String
        var agent = "claude"
        var model = "claude-sonnet-5-5"
        var folder: String
        enum Phase { case waiting, working, yourTurn }
        var phase: Phase

        var cwd: String { Snapshot.demoRoot.appendingPathComponent("Projects/\(folder)").path }
        var waiting: Self { var s = self; s.phase = .waiting; return s }
        var working: Self { var s = self; s.phase = .working; return s }
    }

    private struct RequestSpec {
        var session: SessionSpec
        var tool: String
        var input: [String: Any]?
        var age: TimeInterval
    }

    private static let retry = SessionSpec(id: "p1", title: "Fix flaky retry test", model: "claude-opus-5-5", folder: "bellhop", phase: .waiting)
    private static let notchSession = SessionSpec(id: "p2", title: "Notch hover feels slow", agent: "codex", model: "gpt-6.2-sol",
                                                  folder: "bellhop", phase: .working)
    private static let hero = SessionSpec(id: "p3", title: "Landing page hero animation", folder: "site", phase: .yourTurn)
    private static let seed = SessionSpec(id: "p4", title: "Seed the demo data", folder: "site", phase: .waiting)
    private static let fixtures = SessionSpec(id: "p5", title: "Regenerate fixtures", folder: "bellhop", phase: .waiting)
    private static let motion = SessionSpec(id: "p6", title: "Tune the open spring", folder: "bellhop", phase: .waiting)
    private static let refactor = SessionSpec(id: "p7", title: Snapshot.longTitle, folder: "site", phase: .waiting)
    private static let notificationSession = SessionSpec(id: "p8", title: "Define Apple-like autoupgrade", agent: "codex",
                                                        model: "gpt-6.2-sol", folder: "bellhop", phase: .waiting)

    private var notificationFixtureSession: SessionSpec {
        var session = Self.notificationSession
        if self == .notificationLongTitle { session.title = Snapshot.longTitle }
        return session
    }

    private static let npmTest: [String: Any] = ["command": "npm test -- --filter RetryPolicy"]
    private static let swiftBuild: [String: Any] = ["command": "swift build -c release"]

    private var sessions: [SessionSpec] {
        switch self {
        case .armed, .unarmed, .hoverOpened, .highlighted, .peek, .realNotch, .contrast: [Self.retry, Self.notchSession, Self.hero]
        case .longCommand: [Self.seed, Self.notchSession]
        case .tooLong: [Self.fixtures, Self.notchSession]
        case .editEscape: [Self.motion, Self.notchSession]
        case .queue: [Self.retry, Self.hero.waiting, Self.notchSession.waiting]
        case .codex, .codexNetwork, .notShown: [Self.notchSession.waiting, Self.retry.working]
        case .longTitle: [Self.refactor, Self.notchSession]
        case .notification, .notificationReview, .notificationTooLong, .notificationRealNotch, .notificationLongTitle:
            [notificationFixtureSession, Self.retry]
        }
    }

    private var requests: [RequestSpec] {
        switch self {
        case .armed, .unarmed, .hoverOpened, .highlighted, .peek, .contrast:
            [RequestSpec(session: Self.retry, tool: "Bash", input: Self.npmTest, age: 12)]
        case .realNotch:
            [RequestSpec(session: Self.retry, tool: "Bash", input: ["command": Self.heredoc, "run_in_background": false], age: 12)]
        case .longCommand:
            [RequestSpec(session: Self.seed, tool: "Bash", input: ["command": Self.heredoc, "run_in_background": false], age: 4)]
        case .tooLong:
            [RequestSpec(session: Self.fixtures, tool: "Write",
                         input: ["file_path": "Tests/Fixtures/sessions.json",
                                 "content": (1...30).map { "{ \"session\": \($0) }" }.joined(separator: "\n")], age: 9)]
        case .notShown:
            [RequestSpec(session: Self.notchSession, tool: "Bash", input: nil, age: 31)]
        case .editEscape:
            [RequestSpec(session: Self.motion, tool: "Edit",
                         input: ["file_path": "Sources/Bellhop/Motion.swift",
                                 "old_string": "static let dwell: TimeInterval = 0.12",
                                 "new_string": "static let dwell: TimeInterval = 0.08\u{200B}"], age: 7)]
        case .queue:
            [RequestSpec(session: Self.retry, tool: "Bash", input: Self.npmTest, age: 40),
             RequestSpec(session: Self.retry, tool: "Read", input: ["file_path": "Package.swift"], age: 12),
             RequestSpec(session: Self.notchSession, tool: "shell", input: Self.swiftBuild, age: 31),
             RequestSpec(session: Self.hero, tool: "Edit",
                         input: ["file_path": "src/Hero.tsx", "old_string": "ease: 0.4", "new_string": "ease: 0.6"], age: 4)]
        case .codex:
            [RequestSpec(session: Self.notchSession, tool: "shell", input: Self.swiftBuild, age: 31)]
        case .codexNetwork:
            [RequestSpec(session: Self.notchSession, tool: "Bash",
                         input: ["command": "npm install", "description": "network-access https://registry.npmjs.org:443"],
                         age: 31)]
        case .longTitle:
            [RequestSpec(session: Self.refactor, tool: "Bash", input: ["command": Self.longLine], age: 6)]
        case .notification, .notificationReview, .notificationLongTitle:
            [RequestSpec(session: notificationFixtureSession, tool: "Bash", input: Self.swiftBuild, age: 12)]
        case .notificationRealNotch:
            [RequestSpec(session: notificationFixtureSession, tool: "Bash",
                         input: ["command": "swift build -c release\nswift test --filter ApprovalNotificationReviewTests"], age: 12)]
        case .notificationTooLong:
            [RequestSpec(session: notificationFixtureSession, tool: "Bash",
                         input: ["command": (1...35).map { "printf '%s\\n' 'fixture \($0)'" }.joined(separator: "\n")], age: 12)]
        }
    }

    private static let heredoc = """
        python3 - <<'EOF'
        import json, pathlib
        rows = json.loads(pathlib.Path("seed.json").read_text())
        for r in rows:
            pathlib.Path("out", r["name"]).write_text(r["body"])
        EOF
        """
    /// One line that does not fit the box: it wraps with a mark at the start of each row it spills onto.
    private static let longLine = "swift test --filter 'ClickPolicyTests|KeyPolicyTests|ControllerKeyboardTests|ApprovalCardTests' --parallel --enable-code-coverage --verbose"

    private static func store(_ specs: [SessionSpec], requests: [RequestSpec], runningChecker: Bool,
                              referenceDate: Date?) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        if let referenceDate { store.clock = { referenceDate } }
        store.detailsLookup = { agent, _, _ in agent == "codex" ? TitleLookup.Details(originator: "codex-tui") : nil }
        defer { store.detailsLookup = nil }
        let now = (referenceDate ?? Date()).timeIntervalSince1970
        for (i, spec) in specs.enumerated() {
            func send(_ event: [String: Any], ago: Double) {
                var ev = event
                ev["session_id"] = spec.id
                ev["cwd"] = spec.cwd
                store.ingest(["ts": now - ago, "event": ev, "env": Snapshot.demoEnv, "agent": spec.agent], replay: true)
            }
            send(["hook_event_name": "SessionStart", "source": "startup", "session_title": spec.title, "model": spec.model],
                 ago: Double(900 - i * 60))
            if runningChecker, spec.id == Self.retry.id {
                send(["hook_event_name": "SubagentStart", "agent_id": "checker", "agent_type": "checker"], ago: 55)
            }
            switch spec.phase {
            case .waiting:
                let asked = requests.first { $0.session.id == spec.id }
                send(["hook_event_name": "PermissionRequest", "tool_name": asked?.tool ?? "Bash",
                      "tool_input": asked?.input ?? Self.npmTest], ago: 12)
            case .working:
                send(["hook_event_name": "PreToolUse", "tool_name": "Edit",
                      "tool_input": ["file_path": "\(spec.cwd)/Sources/Bellhop/IslandController.swift"]], ago: 20)
            case .yourTurn:
                send(["hook_event_name": "Stop", "last_assistant_message": "The hero now eases in over 600 ms."], ago: 60)
            }
        }
        return store
    }
}

extension Snapshot {
    static func workerPermissionReviewShot(now: Date, placement: IslandPlacement? = nil, collapsed: Bool = false) throws -> Shot {
        let store = inlineStore(now: now)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-worker-\(UUID().uuidString)")
        let rollouts = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: rollouts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        store.codexHome = home
        store.codexSpoolDirectory = home.appendingPathComponent("spool")
        store.detailsLookup = { _, _, _ in TitleLookup.Details(originator: "codex-tui") }
        defer { store.detailsLookup = nil }

        let root = "b3110000-0000-4000-8000-000000000001"
        let worker = "b3110000-0000-4000-8000-000000000002"
        let rollout = rollouts.appendingPathComponent("rollout-\(worker).jsonl")
        let spawn = ["parent_thread_id": root, "agent_path": "/root/review-release-branch", "agent_role": "default"]
        var header = try JSONSerialization.data(withJSONObject: [
            "type": "session_meta",
            "payload": ["id": worker, "source": ["subagent": ["thread_spawn": spawn]]],
        ])
        header.append(10)
        try header.write(to: rollout)

        func send(_ name: String, sessionID: String, age: TimeInterval, fields: [String: Any]) {
            var event = fields
            event["session_id"] = sessionID
            event["hook_event_name"] = name
            event["cwd"] = demoRoot.appendingPathComponent("Projects/bellhop").path
            store.ingest(["agent": "codex", "event": event, "ts": now.timeIntervalSince1970 - age], replay: true)
        }
        send("SessionStart", sessionID: root, age: 90,
             fields: ["session_title": "Verify the release branch", "model": "gpt-6.2-sol"])
        send("PermissionRequest", sessionID: root, age: 4, fields: [
            "transcript_path": rollout.path, "tool_name": "Bash", "tool_use_id": "call_check_release",
            "tool_input": ["command": "git log -1 --oneline origin/main", "sandbox_permissions": "require_escalated",
                           "description": "Verify the release revision"],
        ])
        if collapsed {
            for index in 1..<10 {
                send("UserPromptSubmit", sessionID: "review-peer-\(index)", age: 30,
                     fields: ["prompt": "Check the release notes"])
            }
        }
        let name = collapsed ? "22-codex-worker-pending-review-collapsed" : "22-codex-worker-pending-review"
        return Shot(name: name, store: store, history: HistoryStore(preview: []),
                    mode: collapsed ? .collapsed : .expanded, referenceDate: now, placement: placement)
    }

    static func approvalStatusItemShot(now: Date, privacy: IslandPrivacy) -> Shot {
        let demo = ApprovalDemo.armed
        let name = privacy.masksDetails ? "counts-only-status-item" : "17-approval-status-item"
        return Shot(name: name, store: demo.store(now: now), history: HistoryStore(preview: []), mode: .expanded,
                    referenceDate: now, approval: demo, privacy: privacy)
    }

    /// The card on a display with no camera housing: a plain menu bar with Bellhop's item, and the
    /// panel hung under it.
    @MainActor static func writeApprovalStatusItemShot(_ out: URL, privacy: IslandPrivacy = .details, now: Date = fixtureDate) {
        let shot = approvalStatusItemShot(now: now, privacy: privacy)
        let ui = IslandUI()
        ui.notch = CGSize(width: 0, height: DisplayGeometry.noNotchHeaderHeight)
        ui.hasNotch = false
        ui.mode = shot.mode
        ui.privacy = shot.privacy
        if !privacy.masksDetails { ui.approval = shot.approvalDisplay() }
        let sessions = shot.store.ordered
        let body = Metrics.frameSize(.expanded, ui, sessions, [], now: now)
        let w: CGFloat = 760, bar = plainMenuBar, extras: CGFloat = 150
        let h = bar + body.height + 60
        let content: StatusItemContent = privacy.masksDetails
            ? .countsOnly(IslandPrivacySummary(sessions, localWaiting: []))
            : .make(sessions, now: now)
        let image = StatusItemImage.make(content)
        let itemWidth = max(image.size.width, 18) + 12
        let anchor = CGRect(x: w - extras - itemWidth, y: h - bar, width: itemWidth, height: bar)
        let display = DisplayInfo(frame: CGRect(x: 0, y: 0, width: w, height: h),
                                  visibleFrame: CGRect(x: 0, y: 0, width: w, height: h - bar))
        let panel = Metrics.panelSize(notch: ui.notch)
        let placed = DisplayGeometry.anchoredFrame(anchor: anchor, panel: panel, bodyWidth: body.width, displays: [display])
        let view = ZStack(alignment: .topLeading) {
            StatusBackdrop(image: image, itemWidth: itemWidth, extrasWidth: extras, pressed: true)
                .frame(width: w, height: h)
            shot.island(ui: ui)
                .frame(width: panel.width, height: h - bar, alignment: .top)
                .offset(x: placed?.minX ?? 0, y: bar)
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .environment(\.bellhopSnapshot, true)
        write(view, out.appendingPathComponent("\(shot.name).png"))
    }
}
