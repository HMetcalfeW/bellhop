import Foundation

enum QuestionFocusSnapshot {
    case standard
    case excerpt
    case wideExcerpt
    case recovery
    case possiblyStale
    case ended
    case index
    case possiblyStaleIndex
    case empty

    @MainActor func prepare(_ ui: IslandUI, store: SessionStore, now: Date) {
        let external = ExternalNoticeStore()
        store.clock = { now.addingTimeInterval(-47 * 60) }
        ui.returnBrief.willSleep(store: store, external: external)
        store.clock = { now }
        if self != .possiblyStale && self != .possiblyStaleIndex && self != .empty {
            Self.ask(in: store, session: "sounds", fields: [
                ["question": "When a task finishes while you’re working in another app, should Bellhop play a sound or only show the alert?"],
                ["question": "Should quiet hours silence sounds until morning?"]
            ], at: now.addingTimeInterval(-8 * 60))
        }
        ui.returnBrief.sample(isAway: false, store: store, external: external)
        ui.navigation = IslandNavigation(destination: .questions)
        let index = store.questionIndex
        let queue = QuestionFocusQueue(index: index, newIDs: ui.returnBrief.newQuestionIDs(in: index))
        ui.questionSelection.begin(in: queue.ids, restoring: false)
        switch self {
        case .excerpt, .wideExcerpt, .recovery:
            if self != .wideExcerpt { ui.availableQuestionWidth = 410 }
            if let excerpt = queue.entries.first(where: \.isClipped) {
                ui.questionSelection.select(excerpt.id, in: queue.ids)
                if self == .recovery { ui.questionRecovery = QuestionFocusRecovery(id: excerpt.id, issue: .appUnavailable) }
            }
        case .possiblyStale:
            if let stale = queue.entries.first(where: \.possiblyStale) {
                ui.questionSelection.select(stale.id, in: queue.ids)
            }
        case .ended:
            if let selected = ui.questionSelection.selected {
                Self.send("PostToolUse", to: store, session: selected.sessionID, at: now,
                          fields: ["tool_name": "AskUserQuestion", "tool_use_id": "\(selected.sessionID)-question"])
            }
        case .index, .possiblyStaleIndex:
            ui.questionSelection.showIndex()
        case .standard, .empty:
            break
        }
    }

    static let longTitle = "Review the CLI release notes and the migration guide for shared terminal profile"

    static func staleStore(now: Date, title: String = "Review the CLI release notes") -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { now }
        let root = "release"
        let worker = "release-reviewer"
        let detached = "docs-reviewer"
        let age = AgentSession.subagentExpiry
        send("SessionStart", to: store, session: root, at: now.addingTimeInterval(-age - 900),
             fields: ["session_title": title], agent: "codex")
        send("PreToolUse", to: store, session: root, at: now.addingTimeInterval(-age - 780), fields: [
            "tool_name": "AskUserQuestion", "tool_use_id": "release-question",
            "tool_input": ["questions": [["question": "Which changes should lead the release notes?"]]]
        ], agent: "codex")
        for (id, text, offset) in [(worker, "Should the migration note link to the profiles guide?", 600.0),
                                   (detached, "Which example should the documentation include?", 420.0)] {
            send("PermissionRequest", to: store, session: id, at: now.addingTimeInterval(-age - offset), fields: [
                "agent_id": id, "tool_name": "AskUserQuestion", "tool_use_id": "\(id)-question",
                "tool_input": ["questions": [["question": text]]]
            ], agent: "codex")
        }
        send("SubagentStart", to: store, session: root, at: now.addingTimeInterval(-age - 540),
             fields: ["agent_id": worker], agent: "codex")
        store.prune(now: now, alive: { _ in false }, descendants: { _ in [] })
        return store
    }

    static func store(now: Date, long: Bool = false) -> SessionStore {
        let store = SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })
        store.clock = { now.addingTimeInterval(-52 * 60) }
        for (id, title) in [("release", "Review CLI release notes"), ("sounds", "Tune the notification sounds"),
                            ("build", "Validate the test bundle"), ("copy", "Refresh onboarding copy"),
                            ("cache", "Review cache invalidation")] {
            send("SessionStart", to: store, session: id, at: now.addingTimeInterval(-60 * 60), fields: ["session_title": title])
        }
        let text = long ? """
            When people upgrade the CLI, should the release notes lead with how to keep their terminal profile, \
            or with the new defaults? The old profile still works, but the menu has moved. I can add a short example \
            showing both paths if you want people who use a shared Mac to know which settings belong to their account \
            and which come from the project.
            """ : "Which release note should mention the new terminal profiles?"
        ask(in: store, session: "release", fields: [["question": text]], at: now.addingTimeInterval(-52 * 60))
        send("StopFailure", to: store, session: "build", at: now.addingTimeInterval(-12 * 60), fields: ["error": "Fixture build failed"])
        send("Stop", to: store, session: "copy", at: now.addingTimeInterval(-18 * 60), fields: [:])
        send("UserPromptSubmit", to: store, session: "cache", at: now.addingTimeInterval(-9 * 60), fields: [:])
        return store
    }

    private static func ask(in store: SessionStore, session: String, fields: [[String: String]], at: Date) {
        send("PreToolUse", to: store, session: session, at: at, fields: [
            "tool_name": "AskUserQuestion", "tool_use_id": "\(session)-question", "tool_input": ["questions": fields]
        ])
    }

    private static func send(_ name: String, to store: SessionStore, session: String, at: Date, fields: [String: Any],
                             agent: String = "claude") {
        var event = fields
        event["hook_event_name"] = name
        event["session_id"] = session
        event["cwd"] = "/Example/Bellhop"
        store.ingest(["ts": at.timeIntervalSince1970, "event": event, "agent": agent])
    }
}
