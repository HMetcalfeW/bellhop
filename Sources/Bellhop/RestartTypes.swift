import BellhopSupport
import Foundation

// The values and seams that the restart model and the stop engine meet at. Nothing here decides
// anything: the model owns the rules and the state machine, the engine owns the process table and
// the one signal, and each is tested against fakes of these seams.

/// One settings write that open sessions may not have picked up yet. It names what changed and
/// never its value: Bellhop keeps no copy of a harness setting.
struct SettingsChange: Equatable, Sendable {
    /// Written out because the app has its own `Harness` namespace for display labels.
    var harness: BellhopSupport.Harness
    /// The catalog row's label ("Model"), used in the page's copy.
    var label: String
    /// When the write's result arrived. A process that started before this read the old files.
    var at: Date
    /// A folder whose sessions keep the value of another config layer (a project or local file that
    /// overrides the user file Bellhop wrote). Nil when the write reached every session.
    var exempt: String?
}

/// Whether one session may be restarted now.
enum Verdict: Equatable, Sendable {
    case ready
    /// Restartable later: the reason is shown and the button is disabled.
    case busy(BusyReason)
    /// Never restartable from Bellhop: the reason is shown and there is no button.
    case unavailable(UnavailableReason)
}

enum BusyReason: Equatable, Sendable {
    /// Another restart is stopping or resuming; only one runs at a time.
    case otherRestart
    /// An approval or a question is waiting for the owner.
    case needsYou
    /// A turn is running, or a foreground agent call is outstanding.
    case working
    /// Running subagents, by count.
    case subagents(Int)
    /// A background shell, or a subagent or main shell that is resuming.
    case background
    /// The last turn failed; its text is the owner's to read first.
    case failedTurn
    /// The row changed less than the quiet window ago, so an event may still be in flight.
    case justChanged
}

enum UnavailableReason: Equatable, Sendable {
    /// Not Claude Code or Codex, or the agent cannot resume.
    case unsupportedAgent
    /// A Codex thread that runs in the VS Code extension.
    case editor
    /// A headless run, or an editor extension's own process: no terminal to return to.
    case noTerminal
    /// The process cannot be proved to be this session's.
    case unverifiable
}

/// Everything the engine needs to find and verify one session's process. It is a value taken from
/// the store's row at the click, so the engine never reads the store.
struct StopRequest: Equatable, Sendable {
    var sessionID: String
    var agent: AgentID
    /// The pid the session recorded. Claude's hook reports it; for Codex it is the bound TUI's.
    var pid: Int32
    /// The start time recorded with `pid`; nil when none was recorded (never verifiable for Claude).
    var pidStart: Date?
    /// The session's terminal, "ttys005" form; nil when it has none.
    var tty: String?
    /// The Codex thread id the TUI must provably hold; nil for an agent whose process is its own.
    var thread: String?
    /// The TUI the store pinned to this thread, when it has one.
    var pin: CodexTerminals.Identity?
    /// The row's `pid` and `tty` come from a process-table sweep, so `tty` must match the claimant's.
    var tuiBound: Bool
    /// What the store knows about other TUIs: which moved on, which belong to another row.
    var hints: CodexTerminals.JumpHints
    /// What the hook recorded as the session's entry point (`CLAUDE_CODE_ENTRYPOINT`); nil when it did not
    /// record one. `cli` is the interactive terminal program; any other recorded value is an SDK, an editor
    /// or a headless run and is never stopped.
    var entrypoint: String? = nil
}

/// One process, named by pid and start time together: a pid alone can be reused.
struct StopTarget: Equatable, Sendable {
    var pid: Int32
    var started: Date
    /// The command name and terminal the identity check read from the kernel. Both are required: the
    /// process must still show both just before the signal and while it is waited for, and a target
    /// with no name or no real terminal is never signalled.
    var comm: String
    var tty: String
    /// The executable the kernel resolved the process to; the process must still show it at the signal.
    var path: String
    /// What must still be proved at the signal, by agent. There is no target without one.
    var proof: StopProof
}

/// What the last look before the signal re-proves about a target, beyond its pid, start, name, terminal
/// and executable.
enum StopProof: Equatable, Sendable {
    /// A Claude Code session: the process itself is the session.
    case claude
    /// A Codex TUI: the process still holds this thread's rollout open and no other thread's.
    case codex(thread: String)
}

/// What `SessionStopIO.resolve` found.
enum StopResolution: Equatable, Sendable {
    case target(StopTarget)
    /// Nothing may be signalled. Resolution never reports `changed`; that is the model's recheck.
    case refused(RefusalReason)
}

/// What the one termination request said. The only signal Bellhop sends is a termination request.
enum SignalResult: Equatable, Sendable {
    case sent
    /// No such process: it already exited.
    case gone
    /// The system said not permitted.
    case denied
    /// Bellhop's own last look said no, so nothing was sent.
    case refused
}

enum RefusalReason: Equatable, Sendable {
    /// The process could not be proved to be the session's own.
    case unverified
    /// The session changed between the click and the signal, so it is no longer idle.
    case changed
}

/// How the stop attempt ended. Only `exited` and `alreadyGone` lead to the resume.
enum StopOutcome: Equatable, Sendable {
    case exited
    /// It was already gone at the signal, which is the end state the owner asked for.
    case alreadyGone
    case refused(RefusalReason)
    /// Still running at the deadline. Nothing else is sent.
    case didNotExit
    /// The system refused the signal.
    case denied
}

/// Why a restart ended without the session reopening.
enum RestartFailure: Equatable, Sendable {
    /// Nothing was stopped: the resume could not have worked.
    case preflight(JumpIssue)
    case unverified
    case changed
    case denied
    /// Asked to stop and still running at the deadline; nothing more was sent. It may yet exit.
    case didNotExit
    /// The process was stopped but Terminal did not open the session again.
    case resume(JumpIssue)
}

/// Where one session's restart stands.
enum RestartProgress: Equatable, Sendable {
    /// The owner clicked Restart and has not yet confirmed.
    case confirming
    case stopping
    case resuming
    case done
    case failed(RestartFailure)
}

/// What `SessionStore.restartContext(for:)` knows about a session beyond its row: the facts the
/// store keeps privately and the stop needs.
struct RestartContext: Equatable, Sendable {
    /// The pid the store tracks for the session; 0 when there is none.
    var pid: Int32
    /// The start time the hook recorded with the pid (Claude); nil when it recorded none.
    var recordedStart: Date?
    /// The Codex TUI the store pinned to the thread.
    var pin: CodexTerminals.Identity?
    var tty: String?
    var jumpHints: CodexTerminals.JumpHints

    /// When the session's process started, from whichever record the agent has. A Claude session
    /// records its own start; a Codex thread has its TUI's start in the pin.
    var processStart: Date? { recordedStart ?? pin?.started }
}

/// The only seam through which Bellhop touches another process. A fake serves a scripted process
/// table and records every call, so no test signals anything.
struct SessionStopIO {
    /// Reads the process table once, off the main thread, and names the one process that is
    /// provably the request's, or refuses. It signals nothing and holds no state between calls.
    var resolve: @Sendable (StopRequest) -> StopResolution
    /// Sends one termination request to the verified target, after one last look at it. It takes no
    /// signal number on purpose: no other signal can be expressed through this seam. Returns at once;
    /// it does not wait for the exit.
    var signalTerm: @Sendable (StopTarget) -> SignalResult
    /// Whether the target is still running: the same pid and the same start time. A reused pid, or
    /// no process, is false. Reads the kernel, so it is cheap and safe on the main thread.
    var isSame: @Sendable (StopTarget) -> Bool
    /// Runs the closure after the interval, on the main thread. The poll waits through it and
    /// never reads a clock, so a test steps time by hand.
    var after: (TimeInterval, @escaping () -> Void) -> Void
}
