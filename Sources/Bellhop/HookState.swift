import BellhopSupport

/// What Bellhop knows about one agent's hooks, whichever agent it is.
struct HookState: Equatable {
    enum Condition: Equatable {
        /// Not asked yet, or no answer yet.
        case unknown
        case notInstalled
        /// Complete and working.
        case installed
        /// Bellhop's entries are there but incomplete or altered.
        case partial
        /// Written; the agent has not trusted them.
        case untrusted
        /// Trusted; a running host must restart to load them.
        case needsReload
        /// Written; trust could not be confirmed.
        case trustUnknown
        case failed(Failure)
        /// The hook's name belongs to something that is not Bellhop's.
        case nameTaken
    }

    enum Failure: Equatable {
        /// The status answer could not be read.
        case read
        /// An install or removal exited non-zero.
        case update
    }

    struct Events: Equatable {
        var count: Int
        var total: Int
    }

    var condition: Condition = .unknown
    /// For an agent whose status counts events (Claude).
    var events: Events?
    /// The count read before a failure, so the switch stays where it was.
    var lastCount: Int?
    /// Installed in 0.1.0's form: working, with an Update. Read only while `condition == .installed`.
    var outdated = false
    /// Why the last command failed, when its output said. The guide's footer reads it.
    var connectFailure: ConnectFailure?
    /// The agent's hooks file is missing, or was read and names no Bellhop hook, so an agent that starts
    /// now has no approval hook either. A status command's "not installed" does not prove that.
    var absentFromFile = false

    /// Whether Bellhop's entries are in the agent's file; nil while unknown.
    var entriesPresent: Bool? {
        switch condition {
        case .unknown: nil
        case .notInstalled, .nameTaken: false
        case .installed, .partial, .untrusted, .needsReload, .trustUnknown: true
        case .failed: (lastCount ?? 0) > 0
        }
    }

    /// `entriesPresent` for a decision that must not take "could not be read" as "no": also nil after a
    /// failure with no count to go by.
    var knownEntriesPresent: Bool? {
        if case .failed = condition, lastCount == nil { return nil }
        return entriesPresent
    }

    /// The state for a status that counts events: none installed, all of them, or some.
    static func counted(_ count: Int, of total: Int) -> HookState {
        let condition: Condition = count <= 0 ? .notInstalled : count >= total ? .installed : .partial
        return HookState(condition: condition, events: Events(count: count, total: total), lastCount: count)
    }
}

/// The two words a hook row needs that differ by agent. An agent with an entry has a hook driver.
struct HookWords: Equatable {
    /// "settings.json", "hooks.json".
    var file: String
    /// What a complete install reads as when the status carries no count.
    var installed: String

    static let all: [AgentID: HookWords] = [
        .claude: HookWords(file: "settings.json", installed: "Installed"),
        .codex: HookWords(file: "hooks.json", installed: "Trusted"),
        .agy: HookWords(file: "hooks.json", installed: "Installed"),
    ]
}
