# Bellhop: usage and limits in the island, and delegating a task to a harness

Plan for up to four parallel Sonnet builders. It builds **after** the last package of
`docs/plans/bellhop-sound-settings.md` (the "sound plan": SP7 and SP8) is staged and that plan's
section 7 gates are green. It uses that plan's settings surface, its `SearchField` (SP4) and its
view and wiring split (SP7, SP8). The playbook (`~/.claude/skills/playbook/SKILL.md`) binds every
builder: stage only, never commit, no files outside the package, tests for the positive and the
negative case.

There are no open questions in this plan. Section 9 lists the two physical one-time steps.

## 0. Summary

1. **Usage.** A usage strip at the bottom of the open island shows, per harness, each limit
   window Codex or Claude reports (5-hour, weekly, or whatever the plan has): a bar, the percent
   used and the time to reset. Orange from 80 %, coral when the limit is reached.
2. **Where the numbers come from.** Bellhop never reads a credential and never calls a vendor
   API. Codex: the rate limits Codex writes into its own session files, plus Codex's own
   `account/rateLimits/read` asked through a short-lived `codex app-server`. Claude: the
   `rate_limits` object Claude Code hands to status line commands, captured by a status line shim
   in `bellhop-hook`.
3. **Delegation.** A "+" beside the gear opens "New task": pick Claude or Codex (each tile shows
   its usage and a headroom hint), pick a folder, type a prompt, Launch. The task starts as an
   ordinary interactive CLI session in a new terminal window, which Bellhop then tracks through
   its hooks like any other.
4. **Safety.** The prompt never passes through a shell or AppleScript: the terminal is asked to
   run only `'<bellhop-hook>' launch <uuid>`, and the launcher `execv`s the CLI with the prompt
   as one argument. No permission, sandbox or approval flag is ever passed.

## 1. Facts this design rests on

Evidence tags: **[V]** verified here on 2026-12-05, with the source; **[U]** unverified, with the
fallback and the spike in WP-U0 that settles it.

### 1.1 Codex (CLI `codex-cli 0.174.0` at `/opt/homebrew/bin/codex`; VS Code extension 26.1201.41126 bundles `0.174.0-alpha.17`)

- **[V]** The request is `account/rateLimits/read`; params are optional
  (`excludeResetCreditDetails: bool` "Skip the separate reset-credit detail lookup for background
  usage polls"). Schema generated from the CLI with
  `codex app-server generate-json-schema` (temp `CODEX_HOME`):
  `v2/GetAccountRateLimitsResponse.json`, `v2/NullableGetAccountRateLimitsParams.json`; identical
  to the extension's copy in `ws-codex/schema/v2/`.
- **[V]** Response: `rateLimits: RateLimitSnapshot` (required), `rateLimitsByLimitId` (map, e.g.
  key `codex`), `ordinaryUsageAllowed`, `accountId`. `RateLimitSnapshot` has `primary` and
  `secondary` (`RateLimitWindow | null`), `planType` (`free`, `go`, `plus`, `pro`, `prolite`,
  `promax`, `team`, `business`, `enterprise`, `edu`, ... `unknown`), `rateLimitReachedType`,
  `credits`, `limitId`. `RateLimitWindow` = `usedPercent: int32` (required),
  `windowDurationMins: int64 | null`, `resetsAt: int64 | null` (Unix seconds).
- **[V]** `primary` is not always the 5-hour window. This account's live data is
  `primary: {window_minutes: 10080}`, `secondary: null`, `plan_type: "prolite"`
  (`~/.codex/sessions/2026/12/05/rollout-...jsonl`, the `token_count` lines). The UI must label a
  window by its duration, never by its slot.
- **[V]** `account/rateLimits/updated` is "emitted whenever a user's ChatGPT rate limits change"
  (https://learn.chatgpt.com/docs/app-server, where developers.openai.com/codex/app-server
  redirects). In source it is sent from `handle_token_count_event` when a core
  `EventMsg::TokenCount` carries `rate_limits`
  (`codex-rs/app-server/src/bespoke_event_handling.rs` on `main`), through the thread-scoped
  sender. The schema calls it a "Sparse rolling rate-limit update" to merge into the last read.
  So it reaches only a client attached to the thread that is running; a short-lived client of
  Bellhop's never sees one. Bellhop does not use it.
- **[V]** Rollout files record rate limits locally. Every `event_msg` with
  `payload.type == "token_count"` has `payload.rate_limits` with `primary`/`secondary`
  (`used_percent`, `window_minutes`, `resets_at`), `plan_type`, `rate_limit_reached_type`,
  `credits` (3 of 3 such lines in the rollout above). `state_5.sqlite` does **not**: `threads`
  has `tokens_used` only, and no table mentions rate limits (`.schema` read with `-readonly`).
- **[V]** Codex's `Stop` hook payload carries `transcript_path` (the rollout file):
  `ws-codex/hook.d/*-Stop.json`.
- **[V]** A `codex app-server` over stdio starts in 0.11 s and answers `account/read` and
  `account/rateLimits/read` in under 10 ms each when signed out (temp `CODEX_HOME`): the read
  fails with `-32600 "codex account authentication required to read rate limits"`. Transport is
  "newline-delimited JSON (JSONL)", the default (app-server docs above). `Sources/BellhopHook/
  CodexRPC.swift` already speaks it against the real home for `hooks/list`.
- **[U]** That the same read succeeds when the server runs on the real `~/.codex`, without
  Bellhop touching `auth.json`, and without disturbing other Codex processes. Expected: managed
  auth means "Codex owns the ChatGPT OAuth flow, persists tokens, and refreshes them
  automatically" (docs). Not run here because this task may not point a server at the real home.
  Spike U1. Fallback: no active read; the rollout source alone, labelled with its age.
- **[V]** The CLI runs a shared daemon: `codex app-server --listen unix:// --managed-daemon`
  (pid 12726). Its control socket is `~/.codex/app-server-control/app-server-control.sock`, a
  symlink into `/private/tmp/codex-daemon-501/` (directory `drwx------`, socket `srw-------`,
  owner the user). `--listen unix://` means "WebSocket connections over Codex's default
  app-server control socket" (docs). `codex app-server proxy` is the shipped way in: "Proxy stdio
  bytes to the running app-server control socket" (`--help`).
- **[U]** Whether the proxy carries plain JSONL or raw WebSocket bytes. Spike U2.
- **[V]** The VS Code extension's app-server is a private stdio child of the extension host
  (`codex ... app-server --analytics-default-enabled`, pid 79713, no `--listen`). No external
  client can reach it.

### 1.2 Claude Code (2.1.337, `~/.local/share/claude/versions/2.1.337`)

- **[V]** The status line command's stdin JSON has `rate_limits.five_hour` and
  `rate_limits.seven_day`, each with `used_percentage` (0-100) and `resets_at` (Unix seconds)
  (https://code.claude.com/docs/en/statusline, "Available data"). The binary builds exactly that:
  `five_hour:{used_percentage:...,resets_at:...}`, `seven_day:{...}` (strings).
- **[V]** Limits of that source, verbatim from the docs: "`rate_limits`: appears only for
  claude.ai Pro, Max, and Ultra subscribers, or behind a Claude apps gateway that sets a spend
  limit for you. Even then, it appears only after the first API response in the session. Each
  window ... may be independently absent, and Claude Code drops a window once its `resets_at`
  time passes."
- **[V]** The script runs on events, debounced: "Claude Code debounces updates at 300ms"; "If a
  new update triggers while your script is still running, Claude Code cancels the in-flight
  script"; it also re-runs when a rate-limit window "reaches its `resets_at` time". Configured as
  `statusLine: {type: "command", command: ...}` in settings. The user's
  `~/.claude/settings.json` has no `statusLine` today.
- **[V]** No hook payload carries limits. The common fields are `session_id`, `transcript_path`,
  `cwd`, `permission_mode`, `hook_event_name`, ...; `StopFailure` adds `error`, whose values
  include `rate_limit` (https://code.claude.com/docs/en/hooks, "StopFailure input"). Bellhop
  already receives `StopFailure` (`Sources/Bellhop/Session.swift:311`).
- **[V]** Transcripts carry no limits: no `rate_limit` key in the three newest
  `~/.claude/projects/*/*.jsonl`. `rate_limit_event` exists only in the SDK's stream output.
- **[V]** The per-model weekly windows (`seven_day_opus`, `seven_day_sonnet`) and the plan name
  exist only behind `/api/oauth/usage` and an internal usage request (binary strings). Both need
  the OAuth token. **Forbidden; not used.**
- **[V]** `claude "query"` is "Start interactive session with initial prompt"
  (https://code.claude.com/docs/en/cli-reference). `--dangerously-skip-permissions`,
  `--permission-mode` and `--allow-dangerously-skip-permissions` exist and are never passed.
- **[U]** That 2.1.337 delivers the fields on this account, and what an empty status line prints.
  Spike U3. Fallback: section 3.2's "limit reached only" level.

### 1.3 Launch paths

- **[V]** `codex [OPTIONS] [PROMPT]`: "Optional user prompt to start the session"; `-C, --cd
  <DIR>`. Approval and sandbox flags (`-a`, `-s`, `--approve-for-me`,
  `--dangerously-bypass-approvals-and-sandbox`, `--dangerously-bypass-hook-trust`, `--trust`)
  exist and are never passed (`codex --help`, `codex exec --help`).
- **[V]** Terminal launch without Accessibility already works for resume: `osascript` and
  `do script` (`Sources/Bellhop/Jumper.swift:187-222`), with `shellQuote` and
  `appleScriptEscape` (`Jumper.swift:179-185`).
- **[V]** The Codex extension handles `vscode://openai.chatgpt/<route>` by navigating its webview
  to the route (`handleUri` in `out/extension.js`); `/local/<id>` opens a thread. Its commands
  are `chatgpt.newChat`, `chatgpt.newCodexPanel`, ...; none takes a prompt
  (`package.json`). There is no documented URL that starts a thread with a prompt.
- **[V]** Starting a turn through the daemon (`thread/start`, `turn/start`) is possible on the
  wire but makes the caller the thread's client: approval requests
  (`CommandExecutionRequestApproval`, `FileChangeRequestApproval`, schema root) are sent to it
  and wait for its answer. Not used (3.6).
- **[U]** A prompt whose first character is `-`; iTerm2's script; the bare
  `vscode://openai.chatgpt/` route. Spikes U4-U6, each with a built-in fallback.

## 2. Goal and non-goals

Goal: see each harness's limit windows in the island, be warned near a limit, and start a task in
Claude Code or Codex from the island with usage informing the choice.

Non-goals, deliberately:

- **No credential access.** No Keychain, no `~/.codex/auth.json`, no `~/.claude` credential file,
  no call to `api/oauth/usage` or any vendor endpoint. A test greps the sources for those names.
- **No token or cost estimates presented as limits.** Vendors do not publish limits as token
  counts; a local tally would look like a limit and be wrong.
- **No headless delegation** (`claude -p`, `codex exec`). architect decided: every delegated task
  is a visible interactive session, because approvals then happen in the CLI's own UI, which is
  the only approval surface this plan trusts.
- **No hand-off of an existing session to the other harness** ("Continue in Codex").
  architect decided: out of scope, because it needs either a model call to summarise or a copy of
  one vendor's transcript into the other's prompt, and both move conversation content the user
  did not explicitly choose to send. The New task form lists the current project first, which
  covers the simple case.
- **No driving of the Codex daemon or the VS Code extension's server** (3.6).
- No auto-switching of harness, no queueing, no scheduling.

## 3. Design

### 3.1 Data model (`Usage.swift`, pure)

```swift
enum Harness: String, Codable, CaseIterable { case claude, codex }   // raw value = AgentSession.agent
struct UsageWindow: Codable, Equatable {
    var minutes: Int?          // 300, 10080, ...; nil when the source does not say
    var usedPercent: Double    // 0...; may exceed 100
    var resetsAt: Date?
}
enum UsageSource: String, Codable { case statusline, rollout, appServer, stopFailure }
struct HarnessUsage: Codable, Equatable {
    var harness: Harness
    var windows: [UsageWindow]          // shortest window first; at most 2 shown
    var plan: String?                   // Codex planType; nil for Claude
    var reached: Bool                   // the vendor said the limit is reached
    var seenAt: Date; var source: UsageSource
}
enum UsageLevel: Comparable { case normal, near, reached }
enum UsageRules {
    static let nearPercent = 80.0
    static let staleAfter: TimeInterval = 15 * 60
    static func live(_ u: HarnessUsage, now: Date) -> HarnessUsage     // drops windows whose resetsAt has passed
    static func level(_ w: UsageWindow) -> UsageLevel                  // >= 100 reached, >= 80 near
    static func level(_ u: HarnessUsage, now: Date) -> UsageLevel      // worst live window; reached flag wins
    static func headroom(_ u: HarnessUsage?, now: Date) -> Double?     // 100 - worst live percent; nil if unknown
    static func isStale(_ u: HarnessUsage, now: Date) -> Bool
    static func merge(_ old: HarnessUsage?, _ new: HarnessUsage) -> HarnessUsage  // newer seenAt wins
}
enum UsageText {
    static func windowLabel(_ minutes: Int?) -> String   // 300 "5h", 1440 "day", 10080 "week", else "3d", nil "limit"
    static func percent(_ p: Double) -> String           // "23%", "100%"
    static func countdown(to: Date?, now: Date) -> String // "42m", "2h 10m", "1d 6h", "3d"; "" when nil or past
    static func age(_ seenAt: Date, now: Date) -> String  // "12m ago", "3h ago", "yesterday"
    static func plan(_ raw: String?) -> String?           // table: free, go, plus, pro, team, business,
}                                                         // enterprise, edu -> capitalised; anything else nil
```

- architect decided: **windows are a list keyed by duration**, because Codex's `primary` is the
  weekly window on this account (1.1) and Claude's windows can each be absent (1.2).
- architect decided: **a window whose reset time has passed is dropped**, as Claude Code itself
  does, and the row then says "reset" until a new reading arrives. Bellhop does not invent 0 %.
- architect decided: **unknown plan strings are not shown** (`prolite` has no public name here).

### 3.2 Sources

| Harness | Source | When it runs | Cost | Status |
|---|---|---|---|---|
| Codex | Rollout tail: last 64 KB of the session's rollout, newest `token_count.rate_limits` | 0.5 s after a Codex `Stop` hook arrives, for that event's `transcript_path` | one file read per turn | [V] data; timing spike U7 |
| Codex | `bellhop-hook codex-usage`: stdio `codex app-server`, `initialize`, `account/rateLimits/read {"excludeResetCreditDetails": true}`, exit | on island open or New task open when the Codex reading is older than 10 min; once 30 s after launch; never more than once per 10 min; never while collapsed | one child, about 0.2 s plus one request Codex makes to its own backend; 20 s hard deadline | method [V]; signed-in result spike U1 |
| Claude | Status line shim: `bellhop-hook statusline` keeps `rate_limits` from stdin | whenever Claude Code runs the status line (interactive sessions only) | one short process per status line update, which Claude spawns anyway | [V] docs and binary; spike U3 |
| Claude | `StopFailure` with `error == "rate_limit"` | on that hook | none | [V] |

**Codex, active read.** The app runs `bellhop-hook codex-usage` through `Run.detached` and parses
its one line of stdout. The RPC client stays in the hook target (`CodexRPC`), so the app never
holds an app-server connection and no client code is duplicated.

```
bellhop-hook codex-usage      stdout: {"v":1,"plan":"prolite","reached":false,
                                       "windows":[{"minutes":10080,"usedPercent":0,"resetsAt":1797099634}]}
exit 0 ok · 1 codex not found · 2 not signed in (-32600) · 3 timeout or any other error
```

- It calls `initialize`, `initialized`, `account/rateLimits/read` and nothing else. It never
  sends `account/read` with `refreshToken`, never logs in or out, and prints only the fields
  above (no account id, email or credits).
- `CODEX_HOME` is resolved exactly as `CodexInstaller` does. The server reads its own auth;
  Bellhop's code opens no file under that home for this feature.
- architect decided: **own stdio server by default, the daemon only if spike U2 passes.** stdio
  JSONL is the documented default transport and already proven in `CodexRPC`; the daemon's socket
  is WebSocket framed, exists only for CLI users who run the daemon, and carries every live
  thread. If U2 shows `codex app-server proxy` speaks JSONL on stdio, `codex-usage` uses the
  proxy when the control socket exists (no second server, no chance of a second token refresh)
  and the stdio server otherwise. The request and output are the same either way.
- architect decided: **the rollout is the primary source and the read is a top-up.** Usage moves
  when Codex runs a turn, and every turn writes the new numbers to the rollout for free. The
  read only covers "opened the island after hours away" and use on other devices.

**Claude, status line shim.** `bellhop-hook statusline`:

1. reads stdin (alarm 1 s, exit 0 on anything unexpected, as in hook mode);
2. takes only `rate_limits.five_hour` and `.seven_day` (`used_percentage`, `resets_at`). If they
   differ from `<support>/usage/claude.json`, writes that file atomically (0600) and sends the
   one-line poke `{"kind":"usage","agent":"claude"}` to Bellhop's socket. Nothing else from the
   payload (session id, cwd, cost, model) is stored or sent;
3. prints the status line: if the user had a status line command before, runs it with the same
   stdin through `/bin/sh -c` and passes its stdout through; otherwise prints one line,
   `5h 23% · week 41%` (or nothing when there are no limits).

`bellhop-hook statusline-install | statusline-uninstall | statusline-status` edit
`~/.claude/settings.json` the way `Installer` does (backup first, `BELLHOP_HOME` honoured). An
existing `statusLine` object is saved verbatim to `<support>/statusline-previous.json` and
restored on uninstall; `padding` and `refreshInterval` are kept.

- architect decided: **opt in, one click** ("Turn on" in the strip or in Settings). It changes
  what the user sees at the bottom of Claude Code, so it is not installed with the hooks.
- architect decided: **print a small usage line rather than nothing** when there was no status
  line, because a configured status line takes a row and hides some footer hints (docs); the row
  should earn its place. U3 records what empty output does; no code depends on it.

**What Claude users get, by case.**

| Case | Shown |
|---|---|
| Shim on, Pro/Max/Ultra, an interactive session has answered once | 5-hour and weekly bars with resets |
| Shim on, but only `claude -p`, IDE-extension or SDK sessions run | last reading with its age; no updates (no status line there) |
| Shim off | "Limit reached" after a `StopFailure rate_limit`, cleared after 5 h or by any later successful `Stop`; otherwise the "Turn on" row |
| API key, Bedrock, Vertex | "No plan limits on this login" |
| Any case | never: per-model weekly limits (Opus, Sonnet), the plan name, extra-usage credits, or use from claude.ai and other devices until the next local reply |

### 3.3 Store, caching and alerts (`UsageStore.swift`)

```swift
@Observable final class UsageStore {
    init(dir: URL = Paths.support.appendingPathComponent("usage"), now: @escaping () -> Date = Date.init,
         readCodex: @escaping (@escaping (Int32, String) -> Void) -> Void,   // runs bellhop-hook codex-usage
         alert: @escaping (Harness) -> Void)
    private(set) var usage: [Harness: HarnessUsage]
    private(set) var codexState: CodexReadState      // .idle, .reading, .notFound, .signedOut, .failed
    var shown: Bool                                   // "Show usage in the island", default true
    func reloadClaude()                               // on the poke and at launch
    func ingestRollout(path: String)                  // Codex Stop
    func noteStopFailure(agent: String, error: String?)
    func islandOpened()                               // may start a Codex read (rate gate inside)
}
struct UsageAlertGate {   // pure
    mutating func shouldAlert(_ u: HarnessUsage, now: Date) -> Bool
}
```

- Files: `<support>/usage/claude.json` (written by the shim), `codex.json` and `state.json`
  (written by the app: last Codex reading, last read attempt, alert keys, `shown`). All 0600. A
  bad file is ignored and rewritten; nothing here is precious.
- Rollout parsing reads at most the last 64 KB, takes the last complete line containing
  `"token_count"`, and accepts it only if it decodes to the shape in 1.1. The path must be inside
  `$CODEX_HOME/sessions` after symlink resolution, end in `.jsonl`, and be a regular file.
- `UsageAlertGate` fires once when a window first reaches `near`, and once when the harness
  first reaches `reached`, per window per reset period (key: harness, window minutes, `resetsAt`
  rounded to the hour, level). It never fires for a reading older than `staleAfter`, nor for the
  first reading after launch if that reading was already at that level in `state.json`.
- Failure states are quiet: `codex-usage` exit 1 hides Codex from the strip until Codex appears;
  exit 2 shows "Codex: sign in to see limits"; exit 3 keeps the last reading with its age and
  backs off to one attempt per 30 min until one succeeds.

**Process lifetime and budget.**

| Thing | Budget |
|---|---|
| Collapsed island | no timers, no reads, no child processes for usage |
| Open island | countdown text refreshes on the existing 30 s timeline; at most one Codex read per 10 min |
| `codex app-server` child | spawned on demand, never kept alive; `CodexRPC` deadlines 10 s per call, 20 s overall; always terminated, SIGKILL after 2 s |
| Status line shim | no network, one small file write only when the numbers change; target under 20 ms |
| Rollout tail | one 64 KB read per Codex turn, off the main thread |

architect decided: **spawn on demand, never keep alive.** A kept-alive server would hold a live
authenticated connection for the app's lifetime to save 0.2 s a few times an hour.

### 3.4 Usage UI

**The strip** (`UsageStripView.swift`), under the session list, above the island's bottom edge:

- One 26 pt row per harness that has anything to say, Claude first; 6 pt padding above. Height 0
  when `shown` is off. `Metrics.usageHeight(_:)` is added to the expanded body and to
  `Metrics.panelSize`; the geometry test gains the case.
- Row, left to right: harness name (SF 11 semibold, 0.42, 56 pt column; plan after it at 0.25
  when known: "Codex · Plus"); then up to two meters; then, right-aligned, the age ("12m ago",
  SF 10 at 0.3) only when the reading is stale.
- Meter: window label in mono 10 at 0.38 ("5h", "week"); a 96 x 4 pt bar, radius 2, track white
  0.10; percent in mono 10.5 at 0.75; countdown in mono 10 at 0.38 ("2h 10m").
- Colour, from the existing palette only: fill `cream` at 0.55 below 80 %; `orange` from 80 %
  (the "needs you" tint: it wants attention); `coral` at 100 % or when the vendor says reached
  (the error tint). The percent text takes the same tint. Colour is never the only signal: the
  number is always there, and a reached row reads "Limit reached · resets 14:00".
- Other row texts: "reset · waiting for a new reading" (all windows expired); "Claude limits
  · Turn on" (a target: `.usage(.connectClaude)`); "No plan limits on this login"; "Codex: sign
  in to see limits".
- The strip is inert like the header, except "Turn on". VoiceOver: one element per row, "Claude,
  5 hour limit 23 percent, resets in 2 hours 10 minutes; weekly 41 percent".
- architect decided: **a strip in the open island, nothing in the collapsed wings.** The wings
  show session state and the hardening plan ruled out bars there (decision 7); a limit is not a
  session. Near a limit, the sound and the orange bar on next open carry it, and the harness's
  own UI warns in the session.

**Sound** (hooks into the sound plan):

- `SoundMoment` gains `case limit` (label "Near limit", gain 0.6, cooldown 60 s, lowest
  priority). `init?(phase:from:)` never returns it. `SoundMoment.sessionMoments` =
  `[.attention, .finished, .error]` is added and the settings main page iterates that, so its
  rows and its "fits without scrolling" test do not change. Defaults: claude `Purr`, codex
  `Morse`, other none. `choices` is sparse and keyed by raw value, so no migration.
- The store's `alert` closure calls `sounds.play(agent: harness.rawValue, moment: .limit)`.
- Settings main gains one 30 pt row, "Usage and limits ›" (main stays inside 480 pt), opening
  `SettingsRoute.usage`: "Show usage in the island" On/Off; "Claude limits" with Turn on / Turn
  off and one line of explanation ("Adds a status line command to Claude Code that passes
  Bellhop the limits Claude already shows. Bellhop never reads your login."); "Codex limits"
  with its state; "Near-limit sound" rows for Claude and Codex that open the existing picker
  with `SoundSlot(bucket:, moment: .limit)`.

### 3.5 Delegation UI ("New task")

**Entry.** A `plus` glyph (11 pt, 0.45, 0.9 on hover) left of the gear, target
`.compose(.open)`. Like settings: `ui.composeOpen: Bool` on `IslandUI` (mode stays `.expanded`),
one fixed body of `Metrics.expandedWidth` by `notch.height + ComposeLayout.height` (332), opening
re-opens a hover-opened island as click-opened so the field can take keys, and
`ComposeModel.holdsOpen` (text focused or folder chooser up) joins the settings holds. Opening
one closes the other. Closing the island keeps the draft in memory; nothing survives a relaunch.

**Form**, top to bottom (header band: "‹ New task" is Back):

1. **Run with** (72 pt): two tiles, Claude and Codex. Each shows the name, a compact usage line
   ("5h 23% · week 41%", tinted by level, or "no usage data"), and at most one hint. Selection
   is tinted text and a checkmark. A harness that is not installed is dimmed with "Not found".
   When Codex is selected and something handles `vscode://`, a second line offers
   "Terminal | VS Code"; Terminal is the default.
2. **In** (30 pt + up to five 30 pt rows): the chosen folder in mono with `~` abbreviation and a
   "Choose…" target; below it recent folders, most recent first: the cwd of live sessions, then
   of history entries, de-duplicated, existing directories only.
3. **Prompt** (30 pt): the sound plan's `SearchField` (single line, borderless), placeholder
   "What should it do?". Return launches. At most 8 000 characters. Empty is allowed and opens
   a session with no prompt.
4. **Launch** target ("Launch in Claude" / "Launch in Codex" / "Open in VS Code and copy
   prompt"), then the 28 pt status line (errors in coral).

- architect decided: **the single-line `SearchField`, not a new multi-line editor.** It exists,
  it already handles focus, holds and Cmd-V on this panel, and a delegation prompt is a
  sentence or two; long briefs belong in the session itself.
- "Choose…" uses `SettingsServices.chooseFile`'s pattern with a directory-only `NSOpenPanel`
  (`canChooseDirectories`, no files, one item).

**Routing hint** (`ComposeRules.hint`, pure). With `h(x)` = `UsageRules.headroom`:

1. A harness that is `reached` gets "At limit until 14:00" (coral) and the other gets
   "Available" if it is not reached.
2. Otherwise, when both headrooms are known, neither reading is older than 6 h, and they differ
   by 15 points or more, the higher one gets "More headroom".
3. Otherwise no hint.

Preselection: the harness used last time, unless it is reached and the other is not. The hint
never changes a selection the user made, and nothing launches without the Launch click.

### 3.6 Launching

**Terminal path (default for both harnesses).**

1. The app writes `<support>/launch/<uuid>.json` (directory 0700, file 0600):
   `{"v":1,"harness":"claude"|"codex","cwd":"/abs/path","prompt":"...","created":<unix>}`.
2. It asks the terminal to run exactly `'<path to bellhop-hook>' launch <uuid>`: the hook path
   through `Jumper.shellQuote`, the uuid checked by `Jumper.validID`, the string through
   `Jumper.appleScriptEscape` into the existing `resumeScript` (Terminal) or the new
   `itermLaunchScript` (iTerm2: `create window with default profile`, then `write text`).
3. `bellhop-hook launch <uuid>` validates the id, reads the spec, **deletes it**, rejects one
   older than 120 s, checks `cwd` is an existing directory and `chdir`s to it, finds the binary,
   prints one line (`Bellhop: starting claude in ~/Projects/x`), and `execv`s it with
   `argv = [name]` or `[name, prompt]`. On any failure it prints why and exits non-zero, leaving
   the shell open.

- architect decided: **a spec file and a launcher, not a quoted command line.** The only text
  that crosses AppleScript and the shell is a path Bellhop built and a hex id. The prompt and
  the folder reach the CLI through `chdir` and one `argv` entry, so no quoting rule, newline or
  control character in a prompt can become a command. This is stronger than escaping and is
  testable without a terminal.
- **Argument injection.** A prompt starting with `-` could be read as a flag. The launcher puts
  one space before such a prompt, so the argument never begins with `-`. Spike U4 confirms both
  CLIs take it as the prompt; if either does not, the form refuses prompts that start with `-`
  ("Start the prompt with a word").
- **Fixed argv.** `harness` is an enum, not a path; the launcher adds no option, ever. A unit
  test asserts the argv builder's output contains no element other than the name and the
  prompt, for prompts including `--dangerously-skip-permissions`,
  `--dangerously-bypass-approvals-and-sandbox`, `-a never`, `$(...)`, backticks, quotes,
  newlines and `;`.
- **Finding the binary.** `claude`: the `PATH` the terminal's shell gave the launcher, then
  `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`. `codex`: `PATH`, then the
  `CodexInstaller` copy of the locator order (so the VS Code bundle works with no CLI).
- **Which terminal.** The terminal of the most recently active live session that has a tty, if
  it is Terminal or iTerm2; otherwise Terminal. A new window, as for resume (no Accessibility,
  so no new-tab path: hardening decision 5).
- **Folders.** Only a folder the user picked in the form: a listed recent or the open panel.
  Each CLI's own workspace-trust prompt is left to appear.
- After Launch the terminal comes forward, the island closes as for any click outside, and the
  session shows up through the normal `SessionStart` hook. Bellhop keeps no record of the
  prompt. The form remembers only the last harness, host and folder
  (`<support>/compose.json`).

**Codex in VS Code (secondary).** architect decided: **open the folder, open the Codex panel,
copy the prompt, and say so**; never start the turn. Bellhop opens `vscode://file<cwd>`, then
(if spike U6 passes) `vscode://openai.chatgpt/`, puts the prompt on the general pasteboard, and
the status line reads "Prompt copied. Paste it into Codex." There is no supported way to hand
the extension a prompt (1.3), and its server is private.

**Why not the daemon.** architect decided: **Bellhop does not call `thread/start` or
`turn/start` on any app-server.** A client that starts a turn receives that thread's approval
requests and must answer them; Bellhop would become an approval UI for commands and file writes,
with a hung or auto-answered approval as the failure mode. `codex "<prompt>"` in a terminal gives
the user Codex's own approval UI, and with the daemon running that session is an ordinary one
they can find in `codex resume` and `codex agents`.

### 3.7 Hook points in existing files

| File | Change | Package |
|---|---|---|
| `Sources/BellhopHook/main.swift` | subcommands `statusline`, `statusline-install`, `-uninstall`, `-status`, `codex-usage`, `launch`; help text | UD2 |
| `SoundSettings.swift` | `SoundMoment.limit`, `sessionMoments`, defaults | UD6 |
| `SettingsTypes.swift` | `SettingsRoute.usage`; `SettingsAction.openUsage`, `.usage(UsageAction)` | UD6 |
| `SettingsModel.swift` | the usage route and its actions; iterate `sessionMoments` on main | UD6 |
| `SettingsView.swift` | the "Usage and limits ›" row; show `SettingsUsageView` for `.usage` | UD7 |
| `Snapshot.swift` | shots: strip (normal, near, reached, stale, off), New task, settings usage page | UD7 |
| `Targets.swift` | `case usage(UsageAction)`, `case compose(ComposeAction)`; `inList` for folder rows | UD8 |
| `InteractionPolicy.swift` | `.usage` and `.compose` follow the `.settings` click rule | UD8 |
| `IslandView.swift` | `ui.composeOpen`; `Metrics.usageHeight` in `bodySize` and `panelSize`; the "+"; the strip; `ComposeView` when `ui.composeOpen` | UD8 |
| `IslandController.swift` | create `UsageStore` and `ComposeModel`; route the socket poke (`kind == "usage"`) before `SessionStore.ingest`; call `ingestRollout` on Codex `Stop` and `noteStopFailure`; `islandOpened()`; perform the new targets; holds; folder chooser | UD8 |
| `README.md` | "Usage and limits" and "New task" sections (below) | UD8 |

README must state: what each source is and that Bellhop reads no login; that the Codex read
makes Codex contact OpenAI as its own UI does, identified as client `bellhop`; that turning on
Claude limits edits `statusLine` and how to undo it; what Claude cannot show (3.2); that New
task runs the CLI with no extra flags in a folder you picked; the Automation prompt.

## 4. Threat model and privacy

Assets: the vendors' credentials (never touched), the user's prompt, the user's folders, and the
integrity of what a launched agent is allowed to do. Actors: another local process as the same
user (already able to do everything Bellhop can; no boundary is claimed against it), another
local user, content inside files and transcripts, and a mistaken click.

| | Threat | Mitigation |
|---|---|---|
| S | Another user's process pokes the socket or plants a launch spec or usage file | Support directory and socket are 0700/0600 (existing). The poke carries no data: the app re-reads its own file. The launcher accepts only a hex id naming a file in its own 0700 directory |
| T | A prompt, folder name or rollout line becomes a command | Prompt and folder never enter a shell or AppleScript (3.6). Rollout and status line input are parsed as JSON into numbers and dates only; no string from them is displayed except a plan name mapped through a fixed table |
| T | A forged rollout or usage file shows false numbers | Worst case is a wrong bar or a wrong hint. Hints never launch or switch anything. Rollout path is confined to `$CODEX_HOME/sessions` |
| R | "Bellhop started that session" | The terminal shows the `bellhop-hook launch` line and the launcher's one-line banner; the session is in the CLI's own history |
| I | Credentials | None read, stored, logged or passed. `codex-usage` prints windows only. The shim keeps two percentages and two timestamps |
| I | The prompt | On disk for at most the moment between Launch and exec (0600, deleted before exec, swept at app start if older than 120 s); then in the CLI's argv exactly as if typed. The VS Code path puts it on the pasteboard, and the button says so |
| D | A hung `codex app-server`, a slow status line, a spec flood | Hard deadlines and kill (3.3); shim alarm 1 s and exit 0; one read per 10 min; a broken previous status line command cannot hang the shim past Claude's own cancellation |
| E | A launch that grants the agent more than the user would have | No flags, ever, with a test; visible sessions only; the CLI's own trust and approval prompts are untouched; no `thread/start` on any server |

Privacy: nothing leaves the machine because of Bellhop except the one request Codex itself makes
when asked for its rate limits (to OpenAI, with Codex's credentials, naming the client
`bellhop`). A launched agent sends what it would send if started by hand. No analytics.

## 5. Interfaces between packages

| Provider | Contract | Consumer |
|---|---|---|
| sound plan | `SearchField`, `NativeRegion` (SP4); `SettingsModel`, `SettingsRoute`, `SettingsAction`, `SoundSlot` (SP1, SP6); `SettingsView` (SP7); `ui.settingsOpen`, holds, `SettingsServices.chooseFile` (SP5, SP8) | UD5-UD8 |
| UD1 | everything in 3.1 and 3.3; `UsageAction` (`connectClaude`, `disconnectClaude`, `toggleShown`); `UsageStore.demo(_:)` | UD3, UD5-UD8 |
| UD2 | the CLI: `statusline*`, `codex-usage` (output and exit codes in 3.2), `launch <uuid>` (spec format in 3.6) | UD3, UD4 (runtime only) |
| UD3 | `UsageSources.readCodex`, `.claudeLimits` (`status`, `install`, `uninstall` via the hook binary), `RolloutUsage.parse(tail:)` | UD8 |
| UD4 | `LaunchSpec`, `LaunchPlan`, `Launcher.launch(_:io:)`, `ComposeRules` (`hint`, `preselect`, `recentFolders`, `terminal`), `ComposeLayout.height`, `ComposeAction` | UD5, UD7, UD8 |
| UD5 | `ComposeModel` (`perform`, `setPrompt`, `setTextFocused`, `folderChosen`, `holdsOpen`, `islandClosed`), `ComposeEffect`, `ComposeModel.demo` | UD7, UD8 |
| UD6 | `SoundMoment.limit`, `sessionMoments`; `SettingsRoute.usage` and its model actions | UD7, UD8 |

## 6. Work packages

Execution notes (architect decided), as in the earlier plans: a private copy of the tree per
builder (`wt <branch>`); Swift Testing; suites that touch `Paths.support` start with
`init() { _ = TestEnv.support }`. **No test may start `claude` or `codex`, open a terminal, run
`osascript`, present a panel, open a URL, touch the pasteboard, read the real `~/.claude` or
`~/.codex`, or write outside the test support directory and the system temp directory.**

Every package's acceptance is `scripts/test.sh unit` green and
`swift package clean && swift build -c release 2>&1 | grep -c "warning:"` printing `0`. Extra
acceptance is listed per package. Builders report line coverage of the pure files they own
(target 85 %).

| Wave | Packages | Starts when |
|---|---|---|
| 0 | UD-R0 (spikes) | any time; a human runs U3, U4 and U7 |
| U1 | UD1, UD2, UD4 (three builders) | sound plan gates green |
| U2 | UD3, UD5, UD6 (three builders) | U1 staged |
| U3 | UD7, UD8 (two builders) | U2 staged |

R0 gates only what it names: U1 gates the active Codex read (UD3 ships it switched by one
constant); U2 only chooses the transport inside `codex-usage`; U3 gates nothing in code. U1-U3
waves may start before R0 finishes.

### UD-R0 - Spikes (no production code; scratchpad only; results in the handoff)

Nothing is installed into the real `~/.claude/settings.json`. U3, U4 and U7 each send one
trivial prompt ("say hi") and so are run by a human, in a scratch project directory.

| # | Question | Procedure | Pass | If it fails |
|---|---|---|---|---|
| U1 | Does a stdio `codex app-server` on the real home answer the rate-limit read, without disturbing anything? | Note `stat -f %m ~/.codex/auth.json` (stat only; never open the file) and the line count of `~/.codex/app-server-daemon/daemon.stderr.log`. Run the `ws-codex/rpc4.py` pattern with the default home: `initialize`, `initialized`, `account/rateLimits/read {"excludeResetCreditDetails": true}`, terminate. Repeat 3 times, 1 minute apart, with a CLI session open. | A result with `rateLimits` inside 10 s each time; `auth.json` mtime unchanged or changed only by Codex itself with the CLI session still working; no new 401 lines in the daemon log within 2 minutes. | The active read ships off (`UsageSources.activeCodexRead = false`); Codex shows the rollout reading with its age. |
| U2 | Does `codex app-server proxy` speak JSONL on stdio? | With the daemon running, pipe one `initialize` line into `codex app-server proxy` and read stdout for 2 s. Do not send any other method. | One JSON-RPC result line. | `codex-usage` always uses its own stdio server (the default). |
| U3 | Does Claude Code 2.1.337 hand `rate_limits` to a status line here? | Scratch project with `.claude/settings.local.json` whose `statusLine` command appends stdin to a scratch file and prints nothing. Start `claude` there, send "say hi", quit. | A captured line has `rate_limits.five_hour.used_percentage` and `.resets_at` (or `seven_day`). Record what the empty status line looked like. | Claude ships at the "limit reached only" level; the strip row reads "Claude does not report limits on this login"; the Turn on row is hidden. |
| U4 | Is a prompt that starts with a space and a dash taken as a prompt? | In a scratch folder run `claude " --version say hi"` and `codex " --version say hi"`. | Each opens a session with that text as the first message and does not print a version. | The form refuses prompts starting with `-`. |
| U5 | Does the iTerm2 script open a window and run the line? | `osascript` the `itermLaunchScript` with the command `echo ok`. | A new iTerm2 window prints `ok`; no Accessibility prompt. | iTerm2 users get Terminal; README says so. |
| U6 | Does `vscode://openai.chatgpt/` open the Codex panel on a new thread in the folder's window? | Open `vscode://file<scratch>` then that URL. | The Codex panel is showing in that window, ready for input. | The VS Code path opens the folder and copies the prompt only. |
| U7 | Is the turn's last `token_count` in the rollout 0.5 s after the `Stop` hook? | With Bellhop's Codex hooks installed, run one "say hi" turn; compare the hook's arrival time with the timestamp of the last `token_count` line and the file's mtime. | The line is present at hook time plus 0.5 s. | The delay becomes 2 s, and `islandOpened()` also re-reads the newest rollout of each live Codex session. |

### Wave U1 (new files only, except `main.swift`)

#### UD1 - Usage core and store
- **Owns:** `Sources/Bellhop/Usage.swift`, `UsageStore.swift`;
  `Tests/BellhopTests/UsageTests.swift`, `UsageStoreTests.swift`.
- **Spec:** 3.1, 3.3. `readCodex`, `now` and `alert` are injected; no process is started here.
- **Tests:** `windowLabel`, `countdown`, `age`, `plan` tables; `level` at 79.9, 80, 99.9, 100
  and with the reached flag; expired windows dropped; `headroom` nil cases; merge order; alert
  gate fires once per window per period, not for stale or already-seen readings, again after a
  reset; rate gate (10 min, 30 min back-off); bad and missing cache files; `StopFailure` with
  and without `rate_limit`, and its clearing.
- **Depends on:** nothing.

#### UD2 - Hook binary: status line shim, Codex read, launcher
- **Owns:** `Sources/BellhopHook/Statusline.swift`, `CodexUsage.swift`, `Launch.swift`,
  `main.swift`; `scripts/test-hook.sh`.
- **Spec:** 3.2 (shim, installer, `codex-usage`), 3.6 (launcher). Pure builders
  (`Statusline.extract`, `Statusline.line`, `Launch.argv`, `Launch.resolve`) are separated from
  I/O. `Launch` takes an injectable `exec` so the script can print argv instead of running it
  (`BELLHOP_LAUNCH_DRYRUN=1` prints one argv element per line, NUL-safe, and exits 0).
- **Acceptance (extra):** `scripts/test.sh hook` green with these hermetic cases under
  `BELLHOP_HOME`: shim stores only the two windows and prints the fallback line; shim with a
  saved previous command prints that command's output; malformed stdin exits 0 with no file;
  install, status, uninstall round-trip restores a pre-existing `statusLine` byte for byte;
  `codex-usage` against a fake `codex` script (via `BELLHOP_CODEX`) for exits 0, 2 and 3 and
  with no codex for exit 1; `launch` dry-run for each prompt in 3.6's list gives exactly
  `[name, prompt]` with the leading-space guard; a bad id, a missing spec, a stale spec and a
  missing folder each exit non-zero and run nothing; the spec file is gone after a launch.
  `grep -n "dangerously\|bypass\|permission-mode\|ask-for-approval\|approve-for-me\|sandbox" Sources/BellhopHook/Launch.swift`
  prints nothing.
- **Depends on:** nothing.

#### UD4 - Compose core and launcher (app side)
- **Owns:** `Sources/Bellhop/Compose.swift`, `Launcher.swift`;
  `Tests/BellhopTests/ComposeRulesTests.swift`, `LauncherTests.swift`.
- **Spec:** 3.5 (rules), 3.6 (spec file, terminal choice, scripts, VS Code path). `Launcher`
  takes a `LaunchIO` (write file, run, open URL, set pasteboard, hook path, log) in the style of
  `JumpIO`, so tests record calls. It reuses `Jumper.shellQuote`, `appleScriptEscape`,
  `validID`, `resumeScript`, `resumePlan`, `codexURLs` and does not edit `Jumper.swift`.
- **Tests:** the hint table (reached, 15-point rule, stale, unknown); preselection; recent
  folders order, de-duplication and missing directories; terminal choice; the osascript source
  contains the hook path and id and **not** the prompt or the folder, for hostile prompts and
  folder names; the spec JSON round-trips; the VS Code plan's ordered effects; a relative or
  missing folder is refused; an 8 001 character prompt is refused.
- **Depends on:** nothing (takes headrooms as plain values; `UsageRules` is applied in UD5).

### Wave U2

#### UD3 - Usage sources (app side)
- **Owns:** `Sources/Bellhop/UsageSources.swift`; `Tests/BellhopTests/UsageSourcesTests.swift`.
- **Spec:** 3.2, 3.3: `RolloutUsage.parse(tail:)` and the path confinement; decoding
  `claude.json` and the `codex-usage` line into `HarnessUsage`; running the hook binary through
  `Run.detached`; `activeCodexRead` constant (set from spike U1's result).
- **Tests:** the real line shape from 1.1 (weekly-only `primary`, null `secondary`); two
  windows; truncated first line in the tail; no `token_count`; a path outside the sessions
  directory and a symlink out of it refused; each exit code mapped to its `CodexReadState`;
  unknown extra fields ignored; percent above 100 kept.
- **Depends on:** UD1; UD2 at runtime only.

#### UD5 - Compose model
- **Owns:** `Sources/Bellhop/ComposeModel.swift`; `Tests/BellhopTests/ComposeModelTests.swift`.
- **Spec:** 3.5. `@Observable`, effects out through a closure (`setOpen`, `chooseFolder`,
  `holdChanged`, `launched`), `Launcher` and `UsageStore` injected, `compose.json` for the last
  harness, host and folder.
- **Tests:** every action; launch with and without a prompt; errors land in the status line;
  the draft survives `islandClosed()`; no prompt text in `compose.json`; the hint never changes
  a user selection.
- **Depends on:** UD1, UD4.

#### UD6 - Sound moment and settings route
- **Owns:** `Sources/Bellhop/SoundSettings.swift`, `SettingsTypes.swift`, `SettingsModel.swift`;
  `Tests/BellhopTests/UsageSettingsTests.swift`.
- **Spec:** 3.4 "Sound" and 3.7.
- **Tests:** an old `sound-settings.json` loads unchanged; `.limit` defaults per bucket; the
  main page still lists three moments per agent; the usage route's actions; `init?(phase:from:)`
  never yields `.limit`. The sound plan's suites stay green.
- **Depends on:** UD1 (`UsageAction`), sound plan SP1 and SP6.

### Wave U3

#### UD7 - Views and snapshots
- **Owns:** `Sources/Bellhop/UsageStripView.swift`, `ComposeView.swift`,
  `SettingsUsageView.swift`, `SettingsView.swift`, `Snapshot.swift`;
  `Tests/BellhopTests/UsageViewTests.swift`.
- **Spec:** 3.4, 3.5. Demo data fixed in code. Layout numbers from pure functions with tests
  (meter widths fit two meters plus the age at 580 pt; the compose body fits 332 pt with five
  recent folders).
- **Acceptance (extra):** the snapshot run writes the shots listed in 3.7.
- **Depends on:** UD1, UD4, UD5, UD6.

#### UD8 - Wiring and README
- **Owns:** `Sources/Bellhop/Targets.swift`, `InteractionPolicy.swift`, `IslandView.swift`,
  `IslandController.swift`, `README.md`; `Tests/BellhopTests/UsageWiringTests.swift`; the
  geometry test file.
- **Spec:** 3.7's rows for those files. Runs beside UD7 on disjoint files (UD7's views are
  referenced by name; UD8 builds against the stubs UD7's brief fixes: `UsageStripView(store:)`,
  `ComposeView(model:)`).
- **Tests:** the panel contains the body with the strip at two rows and with compose open; a
  poke envelope reaches the store and never `SessionStore`; a Codex `Stop` with a
  `transcript_path` schedules a rollout read and a Claude `Stop` does not; `.usage` and
  `.compose` click rules; compose and settings never both open; holds.
- **Acceptance (extra):**
  `grep -rn "auth.json\|oauth/usage\|SecItem\|Keychain" Sources/` prints nothing.
- **Depends on:** UD1, UD3, UD4, UD5, UD6.

### After the last package

One checker runs section 7; one Opus reviewer gets the diff, this plan and the playbook, with
the launcher and the shim named as the security-critical files.

## 7. Final gates

1. `scripts/test.sh` (unit and hook) green; zero warnings after `swift package clean`.
2. The two greps in UD2 and UD8 print nothing.
3. Snapshots regenerated; the strip and New task shots match 3.4 and 3.5.
4. By hand, once: Turn on Claude limits, run one Claude turn, see bars; open the island after a
   Codex turn, see Codex's bar; launch one task into each harness with the prompt
   `"; touch /tmp/pwned; echo $(whoami) --dangerously-skip-permissions` and confirm the session
   receives it as text, no file appears, and the CLI shows its normal permission mode.
5. Activity Monitor with the island collapsed for 10 minutes: no `codex` child of Bellhop.

## 8. Risks and decisions

- **Token refresh by a second Codex process.** The daemon log already shows expired-token 401s
  from normal use. If Bellhop's short-lived server refreshes the token, another Codex process
  holds a stale one until it reloads. Mitigations: the rollout is the primary source; reads are
  rare and never forced to refresh; spike U1 checks for it; the daemon proxy (U2) removes it.
- **Vendor drift.** Both sources are vendor formats. Every parser accepts missing fields and
  hides what it cannot read; nothing crashes or guesses.
- **The status line row.** Turning on Claude limits adds a row to Claude Code. It is opt in,
  shows useful text, and wraps an existing status line rather than replacing it.
- **Claude coverage is partial** (3.2). The strip always shows the age of a reading, so an old
  number is not mistaken for a live one.
- **Automation consent.** New task needs the same Terminal automation permission as resume.
- architect decided: thresholds are fixed at 80 % and reached, not configurable, because one
  more setting buys little; the constant lives in `UsageRules`.

## 9. One-time human setup (physical actions, not questions)

1. Click "Turn on" beside "Claude limits" (or run `bellhop-hook statusline-install`). Sessions
   started afterwards report limits.
2. The first Launch asks macOS for permission to control Terminal (or iTerm2). Allow it.

## 10. What you'll see

- Open the island and there is a thin strip at the bottom: "Claude" and "Codex", each with a
  small bar per limit ("5h 23% · 2h 10m", "week 41% · 3d"). Bars turn orange at 80 % and red
  when you hit the limit, with the time it resets. Near a limit you hear a quiet sound once,
  which you can change or silence in Settings under "Usage and limits".
- Codex's numbers appear by themselves. On your current plan Codex reports one weekly limit, so
  you see one bar.
- Claude's numbers appear after you click "Turn on" once and then use Claude in a terminal.
  You will see the 5-hour and weekly limits. You will not see the separate Opus or Sonnet
  weekly limits, your plan's name, or usage from the Claude apps until your next reply in a
  terminal session, because Claude only shares those with tools that read your login, and
  Bellhop does not.
- If a number is old, it says how old ("3h ago").
- A "+" next to the gear opens "New task". Pick Claude or Codex (each shows how much room it
  has, and Bellhop marks the one with more), pick a recent project folder or choose another,
  type what you want, press Return. A terminal window opens in that folder with the agent
  already working on it, and it shows up in the island like any other session.
- Bellhop starts the agent exactly as if you had typed the command yourself: no skipped
  permissions, no hidden sessions. For Codex in VS Code it opens the folder and copies your
  prompt for you to paste.
- Nothing about your account or prompts leaves your Mac through Bellhop.
