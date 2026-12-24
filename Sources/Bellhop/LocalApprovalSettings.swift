import BellhopSupport
import Foundation

// The switch that lets Bellhop show an agent's permission requests in the island, and the one
// function that keeps the agent's config in step with it. A local preference like "Open on hover":
// it grants nothing by itself and works without a phone pairing, so it lives in UserDefaults and
// not in the Keychain record. The Approval, Relay and Phone files hold no UserDefaults on purpose;
// this type stays outside them and the coordinator is handed it as a closure.

/// One switch per agent, off until the user turns it on. A missing value, a value of another type
/// (a stored 1 included) and an agent without an approval hook all read as off.
enum LocalApprovalSetting {
    /// The agents whose hook can wait for an answer: the static registry's agents with `localApproval`.
    /// A page's own roster never widens it.
    static var agents: [AgentID] {
        AgentDescriptor.all.filter { $0.support[.localApproval]?.isAvailable == true }.map(\.id)
    }

    static func key(for agent: AgentID) -> String? {
        agents.contains(agent) ? "localApproval.\(agent.rawValue)" : nil
    }

    static func isOn(_ agent: AgentID, in defaults: UserDefaults = .standard) -> Bool {
        guard let key = key(for: agent) else { return false }
        // Foundation bridges any stored number to Bool, so a 1 would read as on; only a real Boolean counts.
        guard let stored = defaults.object(forKey: key) as? NSNumber, CFGetTypeID(stored) == CFBooleanGetTypeID() else {
            return false
        }
        return stored.boolValue
    }

    static func set(_ on: Bool, agent: AgentID, in defaults: UserDefaults = .standard) {
        guard let key = key(for: agent) else { return }
        defaults.set(on, forKey: key)
    }
}

/// The setting as closures, so a test hands the controller a private defaults suite.
struct LocalApprovalControls {
    var isOn: (AgentID) -> Bool
    var set: (_ on: Bool, _ agent: AgentID) -> Void

    init(isOn: @escaping (AgentID) -> Bool, set: @escaping (_ on: Bool, _ agent: AgentID) -> Void) {
        self.isOn = isOn
        self.set = set
    }

    init(defaults: UserDefaults) {
        isOn = { LocalApprovalSetting.isOn($0, in: defaults) }
        set = { LocalApprovalSetting.set($0, agent: $1, in: defaults) }
    }

    static let live = LocalApprovalControls(defaults: .standard)
}

/// What the Hooks page knows about the switches, per agent.
struct LocalApprovalState: Equatable {
    /// The saved setting, as the controller last read or wrote it.
    var on: Set<AgentID> = []
    /// The hook entry is being changed and the row says so. The switch waits only while turning off;
    /// turning on can be called off.
    var running: Set<AgentID> = []
    /// Any change of the hook entry in flight, shown or not (the one after a hooks command touches the
    /// entry without a word on the row). The agent's hook switch waits for it, because the installers
    /// rewrite the same file and take no lock.
    var syncing: Set<AgentID> = []
    /// The last change did not take and the switch went back off.
    var failed: Set<AgentID> = []
    /// Codex has the entry in its hooks file and has not trusted it, so it never runs.
    var untrusted: Set<AgentID> = []

    /// The agent's config file is being rewritten by an approval change.
    func busy(_ agent: AgentID) -> Bool { running.contains(agent) || syncing.contains(agent) }
}

// MARK: - The hook entry

/// How an `approve-install` or `approve-uninstall` ended.
enum ApprovalSyncResult: Equatable {
    case installed, removed
    /// Codex's exit for an entry that is written but not trusted yet (or whose trust it could not
    /// confirm). The entry is in place, so the switch stays on and offers Repair.
    case untrusted
    /// Nothing ran: whether the entry is still needed could not be told, because the hooks' status or
    /// the phone setting could not be read, and removing an entry the phone may still need is worse than
    /// leaving one that nothing asks for.
    case skipped
    case failed(Int32, installing: Bool)
}

/// What the island holds, so a test replaces the one thing that edits the owner's config.
protocol ApprovalHooking {
    /// Brings the agent's approval hook entry in line with the switches and says how that ended.
    /// The completion runs on the main queue.
    func sync(_ agent: AgentID, completion: @escaping (ApprovalSyncResult) -> Void)
}

/// One entry serves the local switch and the phone's, so one function owns it: installed while the
/// agent's hooks are on and either approval is on, removed otherwise, and left alone while that cannot
/// be told.
struct ApprovalHooks: ApprovalHooking {
    typealias Runner = (_ arguments: [String], _ completion: @escaping (Int32, String) -> Void) -> Void

    /// Nil when the hooks' status does not say.
    var hooksOn: (AgentID) -> Bool?
    var localOn: (AgentID) -> Bool
    /// Nil when the pairing cannot be read.
    var phoneOn: (AgentID) -> Bool?
    /// Runs `bellhop-hook` with these arguments; the completion gets the exit code and the output.
    var run: Runner

    /// Whether the entry should be there, or nil when that depends on the hooks' status or a phone setting
    /// that cannot be read.
    func wantsEntry(for agent: AgentID) -> Bool? {
        switch hooksOn(agent) {
        case false?: return false
        case true?: return localOn(agent) ? true : phoneOn(agent)
        // With both approvals off, nothing could use the entry whatever the hooks turn out to be.
        case nil: return !localOn(agent) && phoneOn(agent) == false ? false : nil
        }
    }

    func sync(_ agent: AgentID, completion: @escaping (ApprovalSyncResult) -> Void) {
        guard LocalApprovalSetting.agents.contains(agent) else {
            completion(.removed)
            return
        }
        guard let install = wantsEntry(for: agent) else {
            completion(.skipped)
            return
        }
        run([install ? "approve-install" : "approve-uninstall", agent.rawValue]) { code, _ in
            completion(Self.result(exitCode: code, agent: agent, installing: install))
        }
    }

    /// Codex's installer exits 0 trusted, 3 trusted with a running host to restart (still a
    /// success), 2 untrusted and 4 trust unknown; the last two leave the entry written. Anything
    /// else, and any non-zero exit of the other commands, is a failure.
    static func result(exitCode: Int32, agent: AgentID, installing: Bool) -> ApprovalSyncResult {
        guard installing else { return exitCode == 0 ? .removed : .failed(exitCode, installing: false) }
        switch (agent, exitCode) {
        case (_, 0), (.codex, 3): return .installed
        case (.codex, 2), (.codex, 4): return .untrusted
        default: return .failed(exitCode, installing: true)
        }
    }

    /// The detached runner, with a deadline so a hung installer ends as a failure and the switch
    /// does not wait for ever. Only the exit code is logged: the output names files in the owner's config.
    static func runner(binary: String = Paths.hookBinary.path) -> Runner {
        { arguments, completion in
            // Inherits the app's environment on purpose: the installer finds ~/.claude and ~/.codex through
            // HOME, CODEX_HOME and BELLHOP_HOME, and reads nothing else from it.
            Run.detached(binary, arguments, timeout: 60) { code, output in
                if code != 0 { NSLog("Bellhop: \(arguments.joined(separator: " ")) failed (\(code))") }
                completion(code, output)
            }
        }
    }
}
