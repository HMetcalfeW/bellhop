import Foundation

enum QuestionFocusSnapshot {
    case standard
    case excerpt
    case empty

    @MainActor func prepare(_ ui: IslandUI, store: SessionStore, now: Date) {
        let external = ExternalNoticeStore()
        store.clock = { now.addingTimeInterval(-47 * 60) }
        ui.returnBrief.willSleep(store: store, external: external)
        store.clock = { now }
        if self != .empty {
            Self.ask(in: store, session: "sounds", fields: [
                ["question": "When a task finishes while you’re working in another app, should Bellhop play a sound or only show the alert?"],
                ["question": "Should quiet hours silence sounds until morning?"]
            ], at: now.addingTimeInterval(-8 * 60))
        }
        ui.returnBrief.sample(isAway: false, store: store, external: external)
        ui.navigation = IslandNavigation(destination: .questions)
        if self == .excerpt {
            ui.availableQuestionWidth = 410
            let index = store.questionIndex
            if let excerpt = index.entries.first(where: \.isClipped) {
                ui.questionSelection.select(excerpt.id, in: index.entries.map(\.id))
            }
        }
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

    private static func send(_ name: String, to store: SessionStore, session: String, at: Date, fields: [String: Any]) {
        var event = fields
        event["hook_event_name"] = name
        event["session_id"] = session
        event["cwd"] = "/Example/Bellhop"
        store.ingest(["ts": at.timeIntervalSince1970, "event": event])
    }
}
