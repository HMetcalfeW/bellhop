# Bellhop: agent identity, capability descriptors, protected agent config, conformance fixtures

PR 1 of multi-agent support. Baseline: `origin/main` at `128cf2b`; line numbers below refer to it.
Branch `refactor/agent-identity`. The playbook binds every builder: stage only, no files outside
the package, positive and negative tests, `scripts/test.sh` (never plain `swift test`).

PR 2 (hook dialect, Antigravity mapped to the Claude hook v1 schema) and PR 3 (Antigravity `agy`
sessions) build on this. Neither is designed here.

## 0. Decisions on record

1. Owner decided (scope): `AgentID`, slim descriptors, `.gemini` protection and characterization
   fixtures are in this PR; behaviour must not change for Claude or Codex.
2. Owner decided (scope change): composite session identity is in this PR. Two agents reporting the
   same native session id must never overwrite or tear down each other's rows. Native ids stay
   unchanged for every external use. It is its own package (WP4), sequenced after the concurrent
   branches because it is invasive in `SessionStore.swift` and the island files.
3. Owner decided (2026-12-16, answers to section 9 items 2-4):
   - Protect `.agents/` (directory) and `GEMINI.md` (name, matched like `claude.md`) alongside
     `.gemini`, in WP1, with the same test cases as `.gemini` (6.4), including a test that a path
     under this repo's own `.agents/skills` is protected.
   - Fixtures are reconstructed from payload shapes already in the suite; no live recording.
   - WP4 ships as a separate PR (queue item `session-keys`) after `feat/project-groups` and
     `feat/session-prs` merge. This PR is WP1-WP3.

## 1. Goal

1. One `AgentID` in `BellhopSupport` whose raw values stay `"claude"` and `"codex"`.
2. One slim `AgentDescriptor` per known agent: names, process model, per-feature support with a
   reason, approval timing. Separate contracts (install targets, phone delivery, launch, harness
   settings) share the identity and opt in explicitly.
3. One `SessionKey(agent, nativeID)` for every internal route and every piece of persisted
   per-session state, with legacy reads of what today's build wrote. Ships separately (WP4,
   queue item `session-keys`); not in this PR.
4. `.gemini`, `.agents` and `GEMINI.md` are protected paths for remote approval (and so for Smart
   Titles redaction), including when the session's working directory is itself inside one.
5. Claude and Codex fixtures per hook scenario, and a conformance test that fails when an
   (agent, scenario) pair has neither a fixture nor a declared gap.

Intended runtime changes in this PR, and only these: item 4; resuming a history entry of an
unknown agent refuses (`JumpIssue.resumeUnsupported`) instead of running `claude --resume`; an
unknown agent gets no approval timing. With WP4 (later PR): two rows instead of one shared row in
the cross-agent same-id case. Everything else keeps today's bytes, strings and snapshots.

## 2. Non-goals

- No typed `BellhopEvent`, no reducer rewrite: `AgentSession.apply` is untouched.
- No hook dialect or payload trimming changes (PR 2). No Antigravity descriptor, installer or
  fixture (PR 3).
- No UI change. `docs/screens/` must re-render byte-identical.
- No optional protocols around Codex extras (origin, worker threads, TUI binding).
- `AgentSession.agent` is not retyped; it stays a `String` holding the raw `AgentID` (3.4).
- No migration that rewrites the spool directory or `smart-titles.json` in bulk; old forms are
  read where they lie and replaced as sessions write again (3.8).

## 3. Design

### 3.1 Where the types live

`Package.swift:12-29`: `BellhopSupport` is a library; the app (`Bellhop`) and the hook
(`bellhop-hook`) are sibling executables that both depend on it and not on each other. The hook
writes `"agent"` into every envelope, picks the `await` alarm and names the spool file; the app
reads all three. So `AgentID`, `AgentDescriptor` and `SessionKey` live in `BellhopSupport`
(`AgentID.swift`, `SessionKey.swift`).

They hold **data and naming only**: no installers, launch builders, icon lookups or discovery.
Those stay in their owning target and switch on the identity (Codex review, finding 7).

### 3.2 `AgentID` and `AgentDescriptor`

```swift
public struct AgentID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String)                 // never fails: unknown names are kept as they came
    public static let claude = AgentID(rawValue: "claude")
    public static let codex  = AgentID(rawValue: "codex")
    public var descriptor: AgentDescriptor?       // nil: an agent Bellhop does not know
    public func support(_ f: AgentDescriptor.Feature) -> AgentDescriptor.Support   // unknown: .unsupported("unknown agent")
    public var description: String { rawValue }
}

public struct AgentDescriptor: Equatable, Sendable {
    public enum ProcessModel: Equatable, Sendable { case ownProcess, sharedHost }
    public enum Support: Equatable, Sendable {
        case native, emulated(String), unsupported(String)
        public var isAvailable: Bool               // native or emulated
    }
    public enum Feature: String, CaseIterable, Sendable {
        // hook scenarios: the conformance matrix (3.7)
        case sessionStart, prompt, shell, edit, permissionRequest, question, subagent, stop
        // app contracts
        case hookInstall, phoneAlerts, phoneApprovals, launch, resume, harnessSettings
        public static let hookScenarios: [Feature]  // the first eight, in this order
    }
    public let id: AgentID
    public let name: String            // "Claude Code", "Codex"
    public let shortName: String       // "Claude", "Codex"
    public let processModel: ProcessModel
    public let approvalTiming: DecisionWire.Timing?   // nil exactly when phoneApprovals is unsupported
    public let support: [Feature: Support]            // every Feature, no defaults

    public static let claude: AgentDescriptor
    public static let codex: AgentDescriptor
    public static let all: [AgentDescriptor]          // [.claude, .codex]
}
```

Reasoning for the non-obvious choices:

- **A struct, not an enum.** architect decided: envelopes, relay audit lines and sound buckets can
  carry names Bellhop does not know, and today's code keeps that string for display
  (`ModelNames.swift:44` capitalises it). A closed enum forces a lossy `unknown` case or a failable
  init at every boundary.
- **No `ExpressibleByStringLiteral`.** architect decided: a literal would let `"cladue"` compile
  into a silent unknown agent. Call sites use `.claude` and `.codex`.
- **Codable as a bare string.** The standard library's `RawRepresentable where RawValue == String`
  coding gives `"claude"`, not an object. A round-trip test pins it.
- **`support` is a dictionary checked by a test, not a switch with a default.** architect decided:
  a default is the silent fallback this PR removes.
- **`approvalTiming` optional and `phoneApprovals` declared.** architect decided: callers needing
  seconds read the timing, gates read the feature; a test ties them together.
- **Two names**, because today's strings are "Claude Code"/"Codex" (`SystemSettings.swift:13`,
  `ModelNames.swift:36`) and "Claude"/"Codex" (`PhoneSettingsModel.swift:9`, `TaskLaunch.swift:7`,
  `SoundSettings.swift:59`, `SystemSettings.swift:407`).
- **`processModel` has no consumer in this PR.** architect decided: owner-approved data for PR 3.
  The same-pid eviction at `SessionStore.swift:249` stays keyed on Claude because it models
  `/clear`, not "owns its process"; an `.ownProcess` agent such as `agy` must not inherit it.

Declared table (WP1 writes it; WP3 proves it):

| Feature | Claude | Codex |
|---|---|---|
| sessionStart, prompt, shell, edit, permissionRequest, stop | native | native |
| question | native | unsupported: "Codex sends no question event; Bellhop shows none" |
| subagent | native | emulated: "workers report the parent's session_id; Bellhop tells them apart by transcript path" |
| hookInstall, phoneAlerts, phoneApprovals, launch, resume, harnessSettings | native | native |
| processModel | ownProcess | sharedHost |
| approvalTiming | `DecisionWire.claude` | `DecisionWire.codex` |

### 3.3 Separate contracts share the identity, not the semantics

`HookAgent` (install targets), `PhoneAlertAgent` (phone rows), `TaskHarness` (launchable; Codable
inside `TaskLaunch`) and `BellhopSupport.Harness` (settings catalog; Codable in the harness-config
contract) stay closed `String` enums with unchanged raw values. Each is a deliberate opt-in list.
Where one carries a display name, it comes from the descriptor through an exhaustive switch
(`var descriptor: AgentDescriptor { switch self { case .claude: .claude; case .codex: .codex } }`),
so a new case cannot compile without choosing a descriptor and nothing is force-unwrapped.
`Harness` gets no new member; its tie is test-only.

`AgentContractTests` (WP2) asserts that each contract enum's raw values equal exactly the known
agents whose descriptor marks the matching feature available (`hookInstall`, `phoneAlerts`,
`launch`, `harnessSettings`), and that `approvalTiming != nil` iff `phoneApprovals` is available.
Adding a descriptor fails that test until each contract is decided on purpose. Adding a descriptor
alone enables nothing: phone alerts additionally need `PhoneAlertAgent` (whose absent buckets
default on, `RelayProtocol.swift:75`), approvals need the per-agent switch (default off,
`RelayProtocol.swift:78`), launch needs a `TaskHarness` case.

### 3.4 `AgentSession.agent` stays a `String`

architect decided: retyping it reaches about twelve String-taking call sites (`Marks`, `TitleLookup`,
`SmartText`, `SoundPlayer`, `PhoneNotifications`, the island views) for no behaviour gain. WP4
makes it a get-only `String` derived from the session's key (`key.agent.rawValue`), so it can no
longer change for a live row. The `"claude"` default for an envelope without `"agent"` stays: only
hooks older than Codex support omit it, and only Claude ran those
(`CodexStoreTests.missingAgentDefaultsToClaude` pins it).

### 3.5 Unknown agents, decided explicitly

An unknown agent is any `"agent"` value other than `claude` or `codex`. Every row is a test (6).

| Where | Today | After this PR | Behaviour change |
|---|---|---|---|
| Envelope without `agent` (`SessionStore.swift:223`) | `claude` | same | none |
| Session key | native id only | `(agent raw, native id)`; its own row | only when ids collide |
| Row label (`ModelNames.swift:44`) | capitalised raw name, `Agent` if empty | same | none |
| Icon (`Marks.swift:33-60`) | none, `terminal` symbol | same | none |
| Sound bucket (`SoundSettings.swift:53`) | `other` | same | none |
| Phone alert (`PhoneNotifications.swift:422`) | dropped | dropped, via `PhoneAlertAgent(rawValue:) == nil` | none |
| Phone approval switch and alert (`PhoneNotifications.swift:241, 386`) | refused | refused, via `support(.phoneApprovals)` | none |
| Approval request (`ApprovalCoordinator.swift:526`) | rejected | rejected, via `DecisionWire.timing(for:) == nil` | none |
| Approval timing (`DecisionWire.swift:32`) | Codex's | `nil` | API only; no caller passes an unknown agent today |
| Hook receipt and setup (`SessionStore.swift:316`) | ignored | same | none |
| `/clear` eviction, shell and dismiss pid checks (`SessionStore.swift:249, 536, 778`) | Claude only | same | none |
| Codex liveness and worker threads (`SessionStore.swift:910`, `Session.swift:976-993`) | Codex only | same | none |
| Launch (`TaskLaunch.swift:4`) | impossible (closed enum) | same | none |
| Resume (`Jumper.swift:464`) | runs `claude --resume <id>` | `JumpIssue.resumeUnsupported` | unreachable today: every `HistoryEntry` comes from Claude or Codex history |
| Smart Titles agent label (`SmartText.swift:133`) | sent if a short lowercase word | same | none |

### 3.6 Identity sites and their disposition

| Site | Disposition | Package |
|---|---|---|
| `BellhopSupport/HarnessSetting.swift:6` `Harness` | keep; tied by test | WP2 (test) |
| `BellhopSupport/TaskLaunch.swift:4-8` `TaskHarness` | keep raw values; `descriptor`; `name` from `shortName` | WP1 |
| `BellhopSupport/TaskLaunch.swift:84-88` flags by `harness == .claude ?` | exhaustive `switch harness`; same argv | WP1 |
| `BellhopSupport/DecisionWire.swift:31-32` `timing(agent:)` | replace with `timing(for: AgentID) -> Timing?` | WP1 |
| `BellhopHook/main.swift:19-22, 141` `agentName` | `var agent = AgentID.claude`; argv `codex` sets `.codex`; envelope writes `agent.rawValue` | WP1 |
| `BellhopHook/main.swift:37-38`, `Await.swift:27, 61-62, 82` | take `AgentID`; `run` exits 0 silently if `timing(for:)` is nil | WP1 |
| `BellhopHook/main.swift:154-163` spool name | `SessionKey` storage name (3.8) | WP4 |
| `BellhopHook/Installer.swift:417-420` `approve(agent:)` | keep: parses a CLI argument for install targets | none |
| `Bellhop/ApprovalCoordinator.swift:526` parse | accept iff `timing(for:)` non-nil; `Parsed` carries the timing | WP1 |
| `Bellhop/ApprovalCoordinator.swift:239` expiry | `parsed.timing.expiry` | WP1 |
| `Bellhop/ApprovalCoordinator.swift:491` `armed` | `AgentDescriptor.all.filter { $0.approvalTiming != nil }` | WP1 |
| `Bellhop/ApprovalCoordinator.swift:178`, `RelayPolicy.swift:138`, `RelayAudit.swift:102` `SoundAgent.bucket` | keep | none |
| `Bellhop/SystemSettings.swift:10-14` `HookAgent` | keep; `descriptor`; `name` from it | WP2 |
| `Bellhop/SystemSettings.swift:407` `== .claude ? "Claude" : "Codex"` | `agent.descriptor.shortName` | WP2 |
| `Bellhop/PhoneSettingsModel.swift:4-13` `PhoneAlertAgent` | keep; `descriptor`; `label` from `shortName` | WP2 |
| `Bellhop/PhoneNotifications.swift:241, 386` approval guards | `AgentID(rawValue:).support(.phoneApprovals).isAvailable` | WP2 |
| `Bellhop/PhoneNotifications.swift:422` alert guard | `PhoneAlertAgent(rawValue: bucket) != nil` | WP2 |
| `Bellhop/SoundSettings.swift:50-62` `SoundAgent` | `buckets` stays an explicit list from `.claude`, `.codex` raw values and `"other"`; labels from `shortName`, `"Other agents"` kept | WP2 |
| `Bellhop/SoundSettings.swift:205-215` defaults | keep (keys unchanged) | none |
| `Bellhop/Jumper.swift:143-168` `JumpIssue` | add `resumeUnsupported`: "Bellhop can’t resume this agent’s sessions." | WP2 |
| `Bellhop/Jumper.swift:462-466` resume `else` | `else if h.agent == AgentID.claude.rawValue` keeps today's branch; `else` completes `.resumeUnsupported` | WP2 |
| `Bellhop/NewTaskView.swift:167` `alternate` | exhaustive `switch`; same result | WP2 |
| `Bellhop/NewTaskView.swift:137` `TaskHarness.allCases` | keep: the launch contract is the list | none |
| `Bellhop/Session.swift:197` `var agent = "claude"` | get-only, from `key` (3.4) | WP4 |
| `Bellhop/Session.swift:296, 337, 976-993` | keep: reducer semantics | none |
| `Bellhop/SessionStore.swift:223, 236` agent assignment and agent-change reset | agent fixed by the key; the agent-change clause goes (a different agent is a different row) | WP4 |
| `Bellhop/SessionStore.swift:249-250, 316, 536, 778, 910` | keep the agent tests; keys change (3.8) | WP4 |
| `Bellhop/SessionStore.swift:651`, `Jumper.swift:264` `s.agent = CodexHistory.agent` | construct the session with the Codex key | WP4 |
| `Bellhop/ModelNames.swift:31-46`, `Marks.swift:33-60`, `TitleLookup.swift:14, 47`, `TaskUsage.swift:117-125`, `History.swift:7`, `CodexHistory.swift:27`, `SmartText.swift:129` | keep: agent-specific behaviour with explicit unknown branches | none |
| `Bellhop/Snapshot.swift:886` and demo envelopes | keep; only WP4's mechanical key edits | WP4 |

`IslandView.swift:28` offers "Try Again" for any issue but `.invalidSessionID`; the new
`resumeUnsupported` gets it too. architect decided: acceptable while the case is unreachable; PR 3
exempts it when it touches the island.

### 3.7 Characterization fixtures and the conformance test

Fixtures are Swift raw-string JSON payloads, one string per hook event, as the agent sends them
on stdin (with `hook_event_name`). architect decided: raw strings keep the bytes reviewable and
pasteable from a capture without adding test resources to `Package.swift`.

- `Tests/BellhopTests/ClaudeScenarioTests.swift`: Claude fixtures, one per hook scenario.
- `Tests/BellhopTests/CodexScenarioTests.swift`: Codex fixtures (AGENTS.md: Codex fixtures live in
  `Codex*Tests.swift`) for every scenario marked native or emulated. Shapes come from payloads
  already captured in the suite: `CodexSessionTests.swift:15-23`, `CodexStalePermissionTests.swift:10-31`
  (worker-thread paths, `codexTool`), `RelayPolicyTests.swift:101-106` (`apply_patch`).
- `Tests/BellhopTests/AgentConformanceTests.swift`: the matrix and the runner.

```swift
struct ScenarioFixture {
    let agent: AgentID
    let scenario: AgentDescriptor.Feature        // one of Feature.hookScenarios
    let events: [String]                         // raw payload JSON, in order, self-contained
    let expect: Expected                         // phase, attention kind, tool name, running subagents, lastMessage
}
enum ConformanceMatrix {
    /// Problems; empty when every (known agent, hook scenario) pair is covered as declared.
    static func problems(_ descriptors: [AgentDescriptor], _ fixtures: [ScenarioFixture]) -> [String]
}
```

`problems` enforces: an available pair (native or emulated) has exactly one fixture; an
unsupported pair has none (a stale gap); a fixture for an agent with no descriptor, or for a
non-scenario feature, is a problem. The runner wraps each payload in the hook's envelope
(`v`, `agent`, `ts`, `event`; no `pid`, so no process checks) and feeds a fresh
`SessionStore(metadataWork: { $0() }, metadataDelivery: { $0() })` through `ingest`, with
`titleLookup` and `detailsLookup` left nil so nothing reads `~/.claude` or `~/.codex`.

Sanitized: paths only under `/Users/tester/` or `/tmp/`, synthetic UUIDs, neutral prompts. A test
fails if a fixture contains `/Users/` followed by anything but `tester`, an `@`, or text that
`Redactor.scrub` flags.

### 3.8 Composite session keys

```swift
public struct SessionKey: Hashable, Sendable {
    public let agent: AgentID
    public let nativeID: String
    public init(agent: AgentID, nativeID: String)
    /// "<agent>.<nativeID>": the spool file stem and the smart-titles key. Nil unless both parts
    /// pass `isSafeComponent` (today's spool rule: letters, digits, `-`, `_`), so `.` is unambiguous.
    public var storageName: String?
    public init?(storageName: String)
    public static func isSafeComponent(_ s: String) -> Bool
}
```

No `CustomStringConvertible`, on purpose: interpolating a key into a command or a user-visible
string must read `\(key.nativeID)` explicitly.

**Routing (app).** The store derives the key from the envelope: `AgentID(rawValue: envelope["agent"]
as? String ?? "claude")` and `event["session_id"]`. Every per-session map and set in `SessionStore`
(`sessions`, `restored`, `shellMisses`, `dismissed`, `endedSessions`, `tui*`, `pidStarts`,
`runningDismissed`, `dismissedProcess`, `branchRequests`, `titleContexts`, `titleApplied`,
`modelRevision`, `originatorRevision`, `pendingDetails`; lines 43-109) is keyed by `SessionKey`, and
every store method that names a session takes one (`dismiss`, `remove`, `setSmartTitle`,
`setAttentionSummary`, `setTurnSummary`, `sessionForJump`, `deferJumpIfNeeded`, `onRemove`,
`jumpHints(forThread:)` takes a Codex key). Per-session state outside the store follows: the
phone notification queue and claims (`PhoneNotifications.swift:353-370`), the approval limiter and
title lookup (`ApprovalCoordinator.swift`), smart text (`SmartTextService.swift`), and the island's
row targets that act on a live row (`Targets.swift:10, 16`: `jump`, `dismiss` carry a `SessionKey`;
`resume` carries the history entry's `(agent, id)` as a key too, since Claude and Codex history can
share an id).

**`AgentSession`.** Keeps `id: String` as the **native** id, so every external use (resume and jump
commands, `JumpLog`, relay `sid`, approval requests, PR lookups, title and transcript lookups) is
untouched and compiles as before. It gains `let key: SessionKey`, set by its initialiser
(`AgentSession(id:agent:at:)`, `agent` defaulting to `.claude`), and drops `Identifiable` so that
every `ForEach` over sessions must name `id: \.key` and the compiler finds them. The island's own
per-row maps (`IslandView.swift:136-139, 188-240` and the controller's peek and frozen state) switch
from `s.id` to `s.key` by hand; the review checks each remaining `s.id` in those files is external.
architect decided: retyping `id` itself would let `"\(s.id)"` compile silently into a wrong command
string; keeping `id` native makes the failure direction "a row is misrouted only in a collision",
never "a wrong id leaves the Mac".

**Spool (hook and app). On-disk change.** The hook writes `sessions/<agent>.<nativeID>.json`
instead of `sessions/<nativeID>.json`. The file's content (the envelope) is unchanged.

- Replay (`SessionStore.loadSpool`, 438-449) reads both forms. A new-form file is used only when
  its name equals the key of its envelope; otherwise it is skipped. A legacy file's key is its
  envelope's agent (default `claude`) and session id. When both forms exist for one key, only the
  newer envelope (`ts`) is ingested and the legacy file is deleted. A legacy file alone is
  ingested and left; the session's next hook event writes the new form, and the next replay
  retires the legacy one.
- Removal (store `remove`, 867-886; the dismissed path, 184) deletes the new-form file, and the
  legacy file only if its envelope's key equals this key.
- The hook's `SessionEnd` does the same: removes `<agent>.<id>.json`, and `<id>.json` only if that
  file's envelope agent (default `claude`) is this hook's agent.
- Version skew. The hook runs from the app bundle, so a build mismatch lasts only until the
  installed app relaunches. A new hook beside a still-running old app: the old app reads every
  `*.json` and keys on the envelope, so it still replays new-form files, but its dismiss and remove
  delete only `<id>.json`; a stale new-form file can bring a dismissed or ended row back once at
  the next launch, where `prune` drops it if its process is gone. A hook entry pointing at an older
  bundle (a cask copy) keeps writing legacy names indefinitely; legacy reads are permanent, not
  time-boxed. architect decided: acceptable, and stated in the PR description.

**Smart titles (`smart-titles.json`). On-disk change.** New entries are keyed by
`key.storageName`. A lookup falls back to an entry under the bare native id (what today's build
wrote) and, on the next write for that session, the bare entry is removed. Bare entries also age
out by the existing 14-day expiry. An older build reading a new file finds no titles and makes new
ones; nothing breaks.

**Before WP4 starts**, `feat/project-groups` and `feat/session-prs` must be merged to `main` and
`main` merged into this branch, and the builder greps for any other per-session state those
branches persist or key by session id and treats it the same way.

## 4. Interfaces between packages

WP1 publishes, and WP2, WP3 and WP4 use, the 3.2 API plus `DecisionWire.timing(for: AgentID) ->
DecisionWire.Timing?` and `TaskHarness.descriptor`. WP4 adds the 3.8 API. A builder that needs
another member stops and reports; the architect changes `AgentID.swift` or `SessionKey.swift`.

## 5. Work packages

Schedule: WP1 alone; then WP2 and WP3 in parallel, each in its own worktree; then WP4 alone, after
the concurrent branches have merged. At most two `scripts/test.sh` runs at once on the Mac.

### WP1: identity core, hook, approval timing, `.gemini` (Sonnet)

Owns: `Sources/BellhopSupport/AgentID.swift` (new), `Sources/BellhopSupport/DecisionWire.swift`,
`Sources/BellhopSupport/TaskLaunch.swift`, `Sources/BellhopHook/main.swift`,
`Sources/BellhopHook/Await.swift`, `Sources/Bellhop/ApprovalCoordinator.swift`,
`Sources/Bellhop/RelayPolicy.swift` (`ProtectedPaths.directories`, 292-295, and `homeLocations`,
304, only), `ARCHITECTURE.md` (module-map line 176), `Tests/BellhopTests/AgentIdentityTests.swift`
(new), `Tests/BellhopTests/DecisionWireTests.swift`, `Tests/BellhopTests/TaskLaunchTests.swift`,
`Tests/BellhopTests/ApprovalCoordinatorTests.swift`, `Tests/BellhopTests/RelayPolicyTests.swift`,
`Tests/BellhopTests/SmartTextTests.swift`.

Spec: 3.2 types and table; the WP1 rows of 3.6; add `".gemini"` to both protected lists.
`DecisionWireTests.anyOtherNameGetsTheShorterCodexTiming` becomes "an unknown agent gets no
timing". Add `"gemini"` and `"agy"` rows to the damaged-line table at
`ApprovalCoordinatorTests.swift:678`. Hook help text and argv unchanged.

Acceptance:
`scripts/test.sh unit --filter 'AgentIdentityTests|DecisionWireTests|TaskLaunchTests|ApprovalCoordinatorTests|ApprovalGateTests|ApprovalPathTests|SmartPrivacyTests'`,
then `scripts/test.sh hook`, then `swift build -c release` with zero `warning:` lines.
Depends on: nothing.

### WP2: app contracts and explicit per-agent behaviour (Sonnet)

Owns: `Sources/Bellhop/SystemSettings.swift`, `Sources/Bellhop/PhoneSettingsModel.swift`,
`Sources/Bellhop/PhoneNotifications.swift`, `Sources/Bellhop/SoundSettings.swift`,
`Sources/Bellhop/Jumper.swift` (the two hunks in 3.6 only), `Sources/Bellhop/NewTaskView.swift`,
`Tests/BellhopTests/AgentContractTests.swift` (new), `Tests/BellhopTests/JumperTests.swift`,
`Tests/BellhopTests/SoundSettingsTests.swift`, `Tests/BellhopTests/PhoneNotificationsTests.swift`.

Spec: the WP2 rows of 3.6 and the contract test of 3.3. Every user-visible string stays
byte-identical; `TurnOffPromptTests`, `HookRowTests` and `PhoneSettingsModelTests` must pass
unedited. In test files that `@testable import Bellhop`, name the settings enum `AgentHarness`
(`HarnessSettingsStore.swift:7`), never `Harness` (ambiguous; `HarnessContractTests.swift:5-6`).

Acceptance:
`scripts/test.sh unit --filter 'AgentContractTests|JumperResumeTests|SoundSettingsModelTests|SoundSettingsStoreTests|PhoneNotificationsTests|PhoneNotificationsApprovalTests|PhoneSettingsModelTests|HookRowTests|TurnOffPromptTests|NewTaskPickerTests|HookReceiptTests'`,
then `swift build -c release` with zero warnings.
Depends on: WP1.

### WP3: characterization fixtures and conformance (Sonnet)

Owns: `Tests/BellhopTests/ClaudeScenarioTests.swift`, `Tests/BellhopTests/CodexScenarioTests.swift`,
`Tests/BellhopTests/AgentConformanceTests.swift` (all new). No `Sources/` edits.

Spec: 3.7. If a fixture's resulting state contradicts the declared table (a Codex `edit` the
reducer does not show, say), stop and report; do not edit `AgentID.swift` or weaken `expect`.

Acceptance: `scripts/test.sh unit --filter 'AgentConformanceTests|ClaudeScenarioTests|CodexScenarioTests'`.
Depends on: WP1.

### WP4: composite session keys (Sonnet; escalate to Opus on a second failure)

Owns, after WP1-WP3 are staged and the concurrent branches merged:
`Sources/BellhopSupport/SessionKey.swift` (new), `Sources/BellhopHook/main.swift` (spool block,
154-163), `Sources/Bellhop/SessionStore.swift`, `Sources/Bellhop/Session.swift`,
`Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/IslandView.swift`,
`Sources/Bellhop/Targets.swift`, `Sources/Bellhop/App.swift`, `Sources/Bellhop/Jumper.swift`,
`Sources/Bellhop/PhoneNotifications.swift`, `Sources/Bellhop/ApprovalCoordinator.swift`,
`Sources/Bellhop/SmartTextService.swift`, `Sources/Bellhop/SessionFinder.swift`,
`Sources/Bellhop/PullRequests.swift`, `Sources/Bellhop/History.swift`, `Sources/Bellhop/Snapshot.swift`
(mechanical key edits only), and any file the compiler names once those types change;
`scripts/test-hook.sh`; `Tests/BellhopTests/Support.swift`; `Tests/BellhopTests/SessionKeyTests.swift`
(new); and the mechanical edits to existing tests that the type change forces.

Spec: 3.8. Test churn rule: no test-only literal conversion to `SessionKey`, because a Codex test
asserting `sessions["t1"] == nil` would then pass vacuously against the Claude key. Instead,
`Support.swift` gets `SessionStore.session(_ nativeID: String) -> AgentSession?` (the one session
with that native id; records an issue if more than one) and `SessionStore.nativeIDs: Set<String>`,
and existing tests switch to them mechanically (`store.sessions["x"]` to `store.session("x")`,
`Set(store.sessions.keys)` to `store.nativeIDs`). Both are at least as strict as today's checks.
Tests that set `s.agent = ...` (about 30 sites) construct the session with `agent:` instead.

Hunks in concurrently edited files (after their branches merge): `SessionStore.swift` is
pervasive (every per-session map, `ingest`, `loadSpool`, `remove`, `dismiss`, the Codex sweep
bookkeeping); `IslandController.swift` (store calls with ids, `sessionRemoved`, jump and dismiss
routing, peek and frozen state); `IslandView.swift` (`ForEach` ids, the per-row layout maps at
136-240, the target at 21); `Targets.swift` (three cases); `Jumper.swift` (the stand-in session at
264); `SessionFinder.swift` and `PullRequests.swift` (store lookups only; PR lookups keep native
ids and cwd). Not local, which is why this package runs last and alone.

Acceptance:
`scripts/test.sh unit --filter 'SessionKeyTests|StoreTests|CodexStoreTests|SessionHygieneTests|CodexLivenessPinningTests|StatusNoticeTests|SmartTextServiceTests|ApprovalCoordinatorTests|PhoneNotificationsTests|JumperJumpTests|JumperResumeTests|AgentConformanceTests'`,
then `scripts/test.sh hook`, then the full `scripts/test.sh`, then `swift build -c release` with
zero warnings, then the snapshot comparison below.
Depends on: WP1, WP2, WP3; `feat/project-groups` and `feat/session-prs` merged to `main`.

### After the last package

One session runs `scripts/gate.sh`, renders snapshots into a scratch directory and compares every
PNG with `docs/screens/` (`cmp`); any difference fails, it is not re-rendered. Then the independent
Opus review against this plan, which also lists every `s.id` left in `IslandView.swift` and
`IslandController.swift` and confirms each is an external use.

## 6. Test plan

### 6.1 Identity and persistence (WP1, `AgentIdentityTests`)
- Positive: `.claude.rawValue == "claude"`, `.codex == "codex"`; `JSONEncoder` gives `"claude"`;
  `"codex"` decodes to `.codex`; `"agy"` decodes and keeps `"agy"`.
- Round trips of persisted raw values: `TaskLaunch` JSON keeps `"harness":"claude"`; raw values of
  `TaskHarness`, `HookAgent`, `PhoneAlertAgent`, `Harness` unchanged (last three in WP2).
  `TaskChoiceMemoryTests`, `SoundSettingsStoreTests`, `RelayProtocolTests` stay green unedited;
  WP2 adds a `SoundSettings` decode of `claude`, `codex` and `other` buckets that re-encodes the
  same keys.
- Descriptors: each declares every `Feature`; `approvalTiming != nil` iff `phoneApprovals`
  available; names as in 3.2; Claude `ownProcess`, Codex `sharedHost`.
- Negative: `"Claude"`, `""`, `"claude "`, `"gemini"`, `"agy"`, `"other"` have no descriptor and
  every `support(_:)` is unsupported.
- `TaskLaunch.arguments` for both harnesses, with and without model and effort: today's argv.

### 6.2 Unknown-agent defaults (one test per 3.5 row)
- WP1: `timing(for:)` nil for unknown; a waiter line with `"agent":"agy"` registers and answers
  nothing; Codex requests still expire at 120 s and Claude's at 300 s.
- WP2: `allowsAlert`, `setApprovalEnabled` and `sendApprovalAlert` refuse `"agy"` and keep
  accepting `claude`/`codex`; `SoundAgent.bucket("agy") == "other"`; resuming a `HistoryEntry`
  with agent `"agy"` runs nothing (`rec.runs` empty) and completes `.resumeUnsupported`.
- Existing: `CodexStoreTests.missingAgentDefaultsToClaude`, `HarnessLabelTests`, `MarkTests`.

### 6.3 Contracts (WP2, `AgentContractTests`)
- Each contract enum's raw values equal the known agents with the matching feature available.
- Negative: the check is a pure function over descriptors and case lists; a synthetic list with an
  extra agent declaring `phoneAlerts` available reports `PhoneAlertAgent` as out of step.

### 6.4 `.gemini` (WP1)
- Refused as `protectedPath`: `.gemini/settings.json`, `.GEMINI/config/hooks.json`, `sub/.gemini/x`;
  a project inside `/Users/tester/.gemini/antigravity-cli/x`.
- `outsideProject`: absolute `/Users/tester/.gemini/config/hooks.json`; a project symlink pointing at
  `~/.gemini`. A project symlink `cfg` pointing at `<project>/.gemini` is refused for `cfg/hooks.json`.
- Grep globs refused: `.gemini/**`, `**/.gemini/*`, `**/{.gemini,x}/*`, `.GEMINI/*`; Grep path
  `.gemini` and `~/.gemini`; Glob pattern `.gemini/*`; Glob path `.gemini`.
- Negative (still eligible): `gemini/notes.md`, `src/x.gemini`.
- Smart Titles: `~/.gemini/config/hooks.json`, `${HOME}/.gemini/x`, `/Users/someone/.gemini/x`
  become `[path]`; `gemini/notes.md` stays.

### 6.5 Conformance (WP3)
- Positive: every fixture reaches its `expect`; the real matrix has no problems.
- Gap detection, negative: `problems` reports a missing pair when one fixture is dropped from a
  copy of the table, a stale gap when a fixture exists for Codex `question`, and a fixture whose
  agent has no descriptor.
- The sanitization check over every fixture.

### 6.6 Composite keys (WP4, `SessionKeyTests` and store tests)
- `SessionKey`: storage name round trip; `nil` for unsafe parts (`.`, `/`, space, empty); the
  same native id under two agents gives two keys and two storage names.
- Same native id `"x"` from Claude and Codex, live: create (both `SessionStart`) gives two rows;
  update (`UserPromptSubmit` to Codex) moves only Codex; stop (`Stop` to Claude) moves only Claude;
  teardown: Claude `SessionEnd` leaves Codex, Codex dismiss leaves Claude, `prune` of one leaves
  the other; a late Codex event after Claude's `SessionEnd` still creates the Codex row
  (`endedSessions` is per key); Claude `/clear` with the same pid and id evicts no Codex row.
- Replay: two new-form spool files for `"x"` give two rows; a new-form file whose name disagrees
  with its envelope is skipped.
- Legacy: a legacy `<id>.json` without `agent` replays as Claude, with `"agent":"codex"` as Codex;
  legacy plus a newer new-form file gives one row at the newer state and deletes the legacy file;
  legacy plus an older new-form file keeps the legacy state; removing a Codex row leaves a legacy
  file whose envelope is Claude's. The existing `StoreTests` and `StatusNoticeTests` spool tests,
  which write legacy names, pass unedited apart from the 6.6 helpers.
- Hook (`scripts/test-hook.sh`): Claude and Codex spool to `claude.<id>.json` and `codex.<id>.json`;
  `SessionEnd` removes its own new-form file and a matching legacy file, and leaves a legacy file
  whose envelope names the other agent.
- Smart titles: a bare native-id entry still applies, then is replaced by the keyed entry; two
  agents with the same id keep separate titles.
- External ids stay native: `JumperResumeTests` unchanged; the approval title lookup uses
  `(agent, sid)`; relay `sid` and `RelayAudit` `sid` prefixes are native.
- No single-agent change: the full suite passes with only the mechanical helper edits; snapshots
  identical.

### 6.7 Every output path
- Hook envelope: `scripts/test.sh hook` passes; only the spool-name checks change, in WP4.
- Decision wire: approval end-to-end tests and the hook's await tests pass unedited.
- UI: snapshot PNGs identical.
- Persisted state: 6.1 and 6.6 round trips and legacy reads.

## 7. Final gates

`swift build -c release` (zero warnings), `scripts/test.sh` (non-zero test count, all green),
`scripts/gate.sh`, the snapshot comparison, an Opus review with no open high finding.

## 8. Flags

- **Persisted schema.** Unchanged: raw values in `sound-settings.json`, the relay pairing record
  (`alerts`, `approval`), task-choice memory, `TaskLaunch` files, envelopes and relay audit lines.
  **Changed (WP4):** spool file names (`<agent>.<id>.json`, legacy `<id>.json` still read) and the
  key format of `smart-titles.json` entries (`<agent>.<id>`, bare ids still read).
- **Hook to app interface.** Envelope bytes unchanged. The spool name is a hook-to-app contract and
  changes (3.8, version skew). `DecisionWire` changes as a library API: `timing(agent: String) ->
  Timing` becomes `timing(for: AgentID) -> Timing?`; wire lines, reply bytes and timings unchanged.
  `TaskLaunch` JSON unchanged.
- **CLI flags.** None change.

## 9. Risks and open decisions

1. **`.gemini` also changes Smart Titles redaction** (`SmartText.swift:223, 235` read
   `ProtectedPaths`). architect decided: intended, covered by 6.4.
2. **Protect `.agents/` and `GEMINI.md` too?** The agy spike found workspace hooks in
   `.agents/hooks.json`; an approved remote edit there installs a hook. `GEMINI.md` is Gemini's
   `CLAUDE.md`. Outside the approved scope, and `.agents/` is a common folder name (this repo has
   `.agents/skills`). Owner decided: see section 0, item 3.
3. **Fixtures are reconstructed, not freshly recorded**, from payload shapes already captured in
   the suite. Fresh recording needs real `claude` and `codex` runs with hooks, which touches the
   owner's homes or credentials. Owner decided: see section 0, item 3.
4. **WP4 waits on the concurrent branches.** Owner decided (section 0, item 3): it ships as a
   separate PR after `feat/project-groups` and `feat/session-prs` merge.
5. **WP4 is broad** (every per-session map, the island's row identity, about 540 test lookups
   rewritten mechanically). Mitigations: compiler-driven (`SessionKey` has no string conversion,
   `AgentSession` drops `Identifiable`), helpers that are at least as strict as today's checks, the
   full suite and the snapshot comparison, and a review of every remaining `s.id` in the island
   files. architect decided.
6. **Spool version skew** can bring a dismissed or ended row back once after an install (3.8).
   architect decided: acceptable; `prune` drops it if its process is gone.
7. **Codex `edit` and `subagent` may not reduce as declared.** WP3 stops rather than edits the
   table. architect decided: only the architect changes a declaration.
8. **Name confusion:** `AgentID` (which agent) beside existing `agentID` members meaning a
   subagent's id (`Session.swift:83, 164, 174`, `AgentSession.agentID(_:)`). architect decided:
   keep the approved name; the type's doc comment says so.
9. **`Harness` ambiguity** in tests importing both modules. architect decided: use `AgentHarness`.
10. **`processModel` unused until PR 3.** architect decided: owner-approved; tested as data.
