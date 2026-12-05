# Bellhop: interaction hardening, test suite, Codex support, subagents

Plan for up to four parallel Sonnet builders. Baseline: `main` at `4aa12e0`. Line numbers below
refer to `4aa12e0`. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds every builder: stage
only, never commit, no files outside the package, tests for the positive and the negative case.

**Status at this revision.** WP0 is done and staged. WP2, WP3 and WP4 were briefed from the
previous revision and their specs here are frozen; changes to their files go through the
follow-up package WP7. WP1, WP5 and WP6 are re-cut below, and WP7, WP8 and WP9 are new.

## 0. Decisions on record

The UX evaluation (Opus) is adopted. Its report is extracted at
`/private/tmp/claude-501/s/244453768034/scratchpad/planedit/ux-report.md`; prototype code is in
`.../scratchpad/ux-proto/Sources/Bellhop/` (`IslandView.swift`, `Session.swift`,
`Snapshot.swift`) and renders are in `.../scratchpad/out-before/` and `.../out-after/`. Those are
scratch files and can vanish; everything a builder needs is restated in section 3.

1. lead decided: the UX click model replaces the 0.6 s guard. Only the collapsed island is a
   click target (open on mouse-down). The header and empty areas of an open island are inert. Row
   clicks are ignored for 250 ms after an open and when `clickCount > 1`. The island closes on a
   click outside, Esc, or 300 ms after the pointer leaves.
2. lead decided: the UX motion and interaction table is adopted verbatim (3.1). All constants
   live in `Motion`.
3. lead decided: hover-open defaults to **on** once the click model ships. The menu toggle stays.
   Hunter's machine has `hoverOpen = false` written in defaults; nothing touches that.
4. lead decided: the window strategy is the architect's call. architect decided: a fixed-size
   panel (3.1.1). A test must prove the panel contains the island body plus shadow in every mode.
5. lead decided: no Accessibility permission anywhere. A click-opened (or hotkey-opened) island
   may become key while it is open; a hover-opened one never does. Esc, arrows, Return and 1-9
   come from the key panel. The global hot key Option-Command-B is in (P1). New-Terminal-tab
   resume is dropped.
6. lead decided: the UX row and title spec (3.8) is adopted, and jumps never block the close
   animation: the close spring starts first, the jump runs off the main thread one runloop turn
   later. The same applies to `Hooks.run`.
7. lead decided: UX P1-5 to P1-11 and P2-13 to P2-16 are adopted: 44 pt wings with dot pips, a
   count and the quiet rule; no wordmark, no legend; sentence-case headers; option hints; frozen
   row order under the pointer; textures only on live tiles and the peek; the 480 pt peek; feel
   details; displays; the icon at small sizes; the empty state.
8. lead decided: the UX subagent and shell display is adopted: one child line per row, nothing in
   the collapsed wings or the peek, shells never count as working, and shell liveness is checked
   against the session's descendant processes on the 4 s prune timer.
9. lead decided: UX P2-12 (chime only for needs-you) is rejected. `Chime` is untouched here;
   `docs/plans/bellhop-sound-settings.md` replaces it.
10. lead decided: where the UX report disagrees with an earlier revision of this plan, the report
    wins, unless the architect sees a correctness problem (those are in section 8).

## 1. Goal

One change set that makes the island feel instant and behave correctly, proves it with tests, and
adds a second agent:

- **A. Interaction.** Fix review findings 1-10, 12, 13 and meet the responsiveness targets in 3.1.
  **P0 (field report: "the UI no longer opens"): a click always opens the island and can never
  close it by accident.** See 3.2.
- **B. Tests.** Port the Swift Testing suite and the hook end-to-end script, and extend both to
  cover all new code.
- **C. Codex.** Live sessions, history, jump/resume, hook install with trust, and menu status for
  Codex (VS Code extension, bundled codex 0.174).
- **D. Subagents and background shells.** Track them per session and show them as one child line
  under the row.
- **E. Session titles.** A live row leads with the session's title, not its folder name, and two
  rows never read the same.
- **F. UX evaluation.** The adopted motion table, click model, keyboard, row and chrome redesign
  (section 0).

Acceptance for the whole run (section 7 has the exact commands):

1. `swift build -c release` from a clean build prints zero warnings.
2. `scripts/test.sh` is green: unit tests plus hook end-to-end, including the Codex cases.
3. `.build/release/Bellhop --snapshot <dir>` renders every shot, including a Codex live row, a
   Codex history entry, a session with a subagent/shell child line and several sessions in one folder.

## 2. Non-goals

- Installing anything into the real `~/.claude` or `~/.codex`. Tests use `BELLHOP_HOME` and
  `CODEX_HOME` pointing at temp dirs. The real install is Hunter's action after handoff.
- Network calls. (The one process we spawn that could make them, `codex app-server`, runs under a
  no-network sandbox in tests; see 3.6.)
- Sound. `Chime` and the sound preference are untouched (decision 9).
- Palette and texture artwork. The redesign in 3.8 changes layout, type and chrome, not colours.
- Accessibility (TCC) permission, a configurable hot key, new-Terminal-tab resume.
- Committing, pushing, changing `scripts/build.sh` or `scripts/demo.sh`.
- Other editors' Codex extensions (Cursor, Insiders), Codex CLI-specific polish, a shared library
  target between the two executables.

## 3. Design

### 3.1 Motion and interaction table (hard requirements; decision 2)

Every value below is a named constant in `Sources/Bellhop/Motion.swift` (`enum Motion`). No other
file may contain a literal duration, spring, delay or slop.

| Item | Value |
|---|---|
| Click open | on mouse-down, collapsed only; first commit <= 16 ms after the event, first open and warm (measured, 3.1.3) |
| Hover acknowledgement | 0 ms: wing content opacity 0.8 -> 1.0 and the shape drawn 4 pt wider each side, **without** changing the hit rect; exit hysteresis 4 pt |
| Hover dwell | 120 ms with the pointer settled; slop 6 pt; a pointer within 2 pt of the screen top counts as settled |
| Open spring (size, ear 6 -> 12, radius 9 -> 22) | response 0.30, damping 0.80 |
| Content in | opacity 0 -> 1 over 0.14 s easeOut, **no delay**; scale 0.97 -> 1 anchored at the top; y -4 -> 0 |
| Row stagger | 18 ms per row for rows 0-5, each a 0.16 s fade; rows 6+ arrive with row 5; row 0 has no delay |
| Close spring | response 0.24, damping 1.0 (no overshoot: it would undershoot the hardware notch) |
| Content out | 0.08 s easeIn, no offset, no stagger |
| Collapse after the pointer leaves | 300 ms if expanded, 1.5 s if peeking; re-entry cancels |
| Click outside, Esc | close immediately |
| Header or empty-area click while open | nothing |
| Row click | ignored < 250 ms after an open (including a peek appearing), or when `clickCount > 1` |
| Peek | needs-you 6 s, error 6 s, done 3 s; hover pauses; leaving resumes with max(remaining, 1.5 s); transitions within 1 s coalesce into one peek |
| Re-arm | hover-open is armed once the pointer has been outside the collapsed body for >= 150 ms; re-entry within 1 s of a leave-close opens with 0 dwell |
| After the right-click menu | `refreshPointer()`; if the pointer is outside, collapse in 300 ms |
| Jump | close spring starts in the same frame; the jump runs off main one runloop turn later |
| Row hover fill | 0.12 s fade |
| Row reorder after a freeze | 0.25 s spring |
| Finished subagent | fades out over 0.3 s |
| Working dot breathing | 0.5 -> 1.0 opacity over 1.6 s, 0.2 s phase offset per dot |
| Quiet rule | wings hide when nothing is working or needs you and every your-turn row is older than 15 min |

#### 3.1.1 Fixed-size panel (decision 4; replaces synchronous resizing; resolves findings 3 and 9)

architect decided: the panel no longer resizes. It is created once at
`Metrics.panelSize(notch:)`, centred on the notch with its top at the top of the screen, and is
only re-laid-out when screens change.

```
Metrics.panelSize(notch) =
    width:  expandedWidth + 2 * ear(.expanded) + 2 * shadowSide
    height: notch.height + the tallest expanded body + shadowBelow
```

Derived from `Metrics`, not hard-coded, so it cannot drift from the layout (with the UX values
this is about 664 x 760 pt).

Why: the reported bug "the notification popups are cutting off the left and right edges" is the
peek being clipped by a window frame that lagged the content. A window that never changes size
cannot clip, and it also deletes the resize lag, the shrink timer and the enter/exit re-fire at a
moving edge.

Because the panel now covers the menu bar either side of the notch, it must be click-through
everywhere except the island itself:

- `panel.ignoresMouseEvents = !inHitRegion`, where the hit region is the island body for the
  current mode (plus the 4 pt exit hysteresis once inside).
- While the panel ignores the mouse, a **global** `mouseMoved` monitor (no permission needed for
  mouse events) calls `refreshPointer()`. While it does not, the hosting view's existing
  `.activeAlways` tracking area does. Both paths do the same thing: read
  `NSEvent.mouseLocation`, run the hover policy, set `ignoresMouseEvents`. architect decided:
  keep the tracking area instead of the local monitor the report mentions, because it is the
  mechanism that already delivers mouse-moved events to this never-active app.
- Clicks outside the body therefore reach other apps and the existing global click monitor,
  which closes the island. The panel only ever receives clicks inside the body.

The controller still needs the body rect. It computes it from `Metrics` (it holds `store`,
`history`, `ui`) synchronously in `set(_:)` before flipping the mode, and the view's `onFrame`
report keeps it current for content changes while open. That report is applied after a
`DispatchQueue.main.async` hop so nothing mutates observable state inside a SwiftUI update
(finding 3), and `ui.onFrame` is assigned before the hosting view exists (finding 9).

```
set(mode, opener):                 // opener: .click, .hover, .hotKey, .peek
  1. (size, effective) = Metrics frame for `mode`       // pure
  2. record frameSize / shown                           // hit region is correct at once
  3. withAnimation(mode == .collapsed ? Motion.close : Motion.open) { ui.mode = mode }
  4. refreshPointer()
```

**Geometry invariant (acceptance, decision 4).** For every mode, including a peek on an
attention row, and for every notch size (and the no-notch pill), the island body plus its shadow
margins fits inside `Metrics.panelSize`: `Metrics.windowSize(for: frameSize, mode) <= panelSize`
in both dimensions. This is a unit test that WP1 writes and WP6 must keep green after changing
sizes.

#### 3.1.2 First-open cost

architect decided: **warm once at launch, do not keep expanded content resident.** After `show()`,
on the next main-queue turn, render the expanded content once off screen (separate `IslandUI` with
`mode = .expanded`, same store and history; `ImageRenderer` or an unattached hosting view) and
discard it. This pays the one-time costs (generic metadata, font and text caches, texture
drawing) without touching the visible panel. Keeping the expanded tree mounted but hidden was
rejected: its per-second `TimelineView`s and animated swatches would keep running while collapsed,
and hidden rows would publish click targets that then need gating.

#### 3.1.3 Measurement

Permanent, cheap instrumentation, not debug output: `Logger(subsystem: "dev.bellhop.app",
category: "motion")` at `.debug`. On each open, log the opener (click, hover, hot key, peek) and milliseconds from the triggering
event (`NSEvent.timestamp` for clicks and keys, timer fire for hover) to the first main-queue turn after the mode
flip (i.e. after SwiftUI built, laid out and committed the first frame), plus `first=true|false`.
Read with:

```
log stream --level debug --predicate 'subsystem == "dev.bellhop.app" AND category == "motion"'
```

If the first-open number is still above 16 ms after the warm-up, the builder reports it under
OPEN; the fallback (resident content) is an architect decision, not a builder one.

### 3.2 Click, hover, peek and keyboard policy (P0; findings 1, 2, 4, 5, 12; decisions 1, 3, 5)

All decisions are pure types in `Sources/Bellhop/InteractionPolicy.swift`. The controller gathers
inputs and executes outputs.

**Click (P0).** Opening is idempotent and nothing inside the island closes it.

```swift
enum ClickAction: Equatable { case none, expand, perform(IslandTarget) }

struct ClickInput {
    var shown: IslandMode          // effective mode
    var target: IslandTarget?      // smallest target under the point; nil when collapsed
    var clickCount: Int
    var sinceOpen: TimeInterval?   // event.timestamp - openedAt (peek appearance counts as open)
}
enum InteractionPolicy {
    static func click(_ i: ClickInput) -> ClickAction
    static func isMenuClick(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool
    static func inHitRegion(_ p: CGPoint, body: CGRect, wasInside: Bool) -> Bool   // 4 pt hysteresis
}
```

| # | Condition | Action |
|---|---|---|
| 1 | `shown == .collapsed` | `.expand`, whatever the click count |
| 2 | `target == .open` (the peek outside its row) | `.expand` |
| 3 | row target, `clickCount > 1` | `.none` |
| 4 | row target, `sinceOpen < Motion.rowClickGuard` (0.25 s) | `.none` |
| 5 | row target | `.perform(target)` |
| 6 | no target (header, gaps, empty area) | `.none` |

`IslandTarget` changes: `.toggle` is removed; `.open` is registered by the collapsed view (for
accessibility) and by the peek body; `.showMore` is new (3.8). Row targets are `.jump`,
`.resume`, `.installHooks`, `.showMore`. There is no `.collapse` click action at all: closing by
click is the global monitor seeing a click that the click-through panel did not take.

Non-obvious choices:

- A double-click on the notch ends open (rule 1 then rule 6). A double-click on a row acts once:
  the first click performs and closes, the second falls outside the now-small hit region and goes
  to whatever is behind.
- The row guard also runs from the moment a peek appears, so a click aimed at the notch is not
  hijacked by a peek that pops under the pointer (architect decided; the report says "after any
  open").
- `sinceOpen` uses `NSEvent.timestamp` against `ProcessInfo.systemUptime` recorded at open.
- On collapse the controller clears `ui.targets`, `ui.listRegion`, `ui.hovered` and
  `ui.historyExpanded`.
- Ctrl-click (finding 12): `sendEvent` asks `isMenuClick` first and routes to `showMenu`.

**Hover.**

```swift
struct HoverPolicy {
    enum Timer: Equatable { case cancel, schedule(TimeInterval), keep }
    private(set) var armed = true
    mutating func collapsed(byLeave: Bool, at t: TimeInterval)
    mutating func sample(at t: TimeInterval, point: CGPoint?, inside: Bool,
                         eligible: Bool, pinnedTop: Bool) -> Timer
    mutating func shouldOpen(at t: TimeInterval) -> Bool
}
```

- `inside` comes from `inHitRegion` on the collapsed body. `eligible` is
  `ui.mode == .collapsed && Prefs.hoverOpen`. `pinnedTop` is "within `Motion.topPin` (2 pt) of
  the screen top".
- Outside sample: remember `outsideSince` (first outside time), drop the anchor, `.cancel`.
- Inside while disarmed: arm if `t - outsideSince >= Motion.rearmOutside` (0.15 s); otherwise
  stay disarmed, clear `outsideSince`, `.cancel`.
- Inside, armed, eligible: if the last close was a leave-close less than
  `Motion.quickReentry` (1 s) ago, `.schedule(0)`. Otherwise, with no anchor, or moved more than
  `Motion.dwellSlop` (6 pt) from it while not `pinnedTop`, set the anchor and dwell start and
  `.schedule(Motion.dwell)`; else `.keep`.
- `shouldOpen`: armed, anchored and the dwell (or zero dwell) has elapsed.
- The controller calls `collapsed(byLeave:at:)` then `refreshPointer()` on every transition to
  collapsed, so the 150 ms clock starts at once for a pointer that is already outside. This is
  the fix for "re-hover takes a moment".
- Hover acknowledgement is drawn by the view from `ui.hovering` and never changes the hit
  region. The old "+10 pt while hovering" in `Metrics.bodySize` (`IslandView.swift:112-114`) is
  deleted.

**Peek clock.** `struct PeekClock` (pure): `start(duration:at:)`, `pause(at:)`,
`resume(at:) -> TimeInterval` (returns max(remaining, `Motion.peekResumeMin`)),
`coalesces(at:) -> Bool` (true within `Motion.peekCoalesce` of the start). Durations are 6 s for
needs-you and error, 3 s for done. A coalesced transition increments `ui.peekCount` instead of
restarting the peek.

**Pointer plumbing (finding 4).** `mouseExited` calls `refreshPointer()`, never `pointer(nil)`.
`mouseEntered`/`mouseExited` are ignored unless `event.trackingArea === tracking`. Do **not**
read `event.trackingArea` in `mouseMoved`: AppKit raises `NSInternalInconsistencyException` for
non-tracking events. After `popUpContextMenu` returns: `refreshPointer()`, and if the pointer is
outside an open island, collapse after `Motion.menuExitCollapse`.

**Keyboard (decision 5; built in WP5).** No Accessibility permission is involved.

- `IslandPanel.canBecomeKey` returns a stored flag that is true only while the island is open
  **and** was opened by a click or the hot key. On such an open the controller calls
  `panel.makeKey()`; the panel stays `.nonactivatingPanel`, so the terminal remains the active
  app. A hover-opened or peeking island never becomes key.
- Keys while key: Esc closes; Up/Down move the highlight (no wrap); Return performs the
  highlighted row; 1-9 perform the nth live row. Other keys are swallowed silently.
- Row order for the keyboard is read from `ui.targets` sorted by `rect.minY` (what is actually
  laid out), so it needs nothing from the view package. The highlight is `ui.hovered`, which
  rows already style; a pointer move takes it back.
- Pure part: `enum KeyAction { case none, close, move(Int), activate, jumpIndex(Int) }`,
  `KeyPolicy.action(keyCode:characters:)`, `KeyPolicy.next(current:order:delta:)`. Keyboard
  performs skip the row click guard.
- On close, if the panel is key: clear the flag, `orderOut(nil)`, then `orderFrontRegardless()`,
  which hands key back to the active app's window. To be verified on device (section 6).
- Hot key: Option-Command-B through Carbon `RegisterEventHotKey` (new `HotKey.swift`). It opens
  the island as a click would (key), and closes it when expanded. A hot-key open with the
  pointer elsewhere stays open: the leave timer only starts on an inside-to-outside transition.

### 3.3 Accessibility (finding 13)

`islandTarget(_:)` (`Targets.swift:41`) becomes a `ViewModifier` that adds
`.accessibilityElement(children: .combine)`, `.accessibilityAddTraits(.isButton)` and
`.accessibilityAction { perform?(target) }`, where `perform` comes from a new environment value
`\.islandPerform: ((IslandTarget) -> Void)?` defined in `Targets.swift`. The controller injects it
by hosting `AnyView(IslandView(...).environment(\.islandPerform, ...))` (`IslandHostingView`
becomes `NSHostingView<AnyView>`), so snapshots, which set no value, get a no-op. Accessibility
presses are deliberate: they skip the click-count and guard rules. The collapsed island is one
element (`.open`); an open island exposes its rows.

### 3.4 History (findings 6, 7, 8) and Codex history

`HistoryEntry` gains `var agent = "claude"` declared directly after `id`, with a default so every
existing memberwise call site keeps compiling.

- **No mmap (6).** `HistoryStore.parse` reads with `FileHandle`: a 64 KB head chunk for `cwd` and
  the first non-meta user prompt, and a 256 KB tail chunk scanned backwards for the last
  `"type":"ai-title"` line. Lines that fail to parse (the cut line at a chunk edge) are skipped.
  Files smaller than the head chunk are read once. Sizes are architect decided from a sample of
  local transcripts: first prompt ends within 3 KB, last ai-title within 20 KB of EOF, titles are
  rewritten dozens of times per session.
- **Rescan flag (7).** A tiny pure `ScanGate { mutating func request() -> Bool; mutating func
  finish() -> Bool }` (`request` returns true when a scan should start now, `finish` returns true
  when one was requested meanwhile). `refresh()` uses it. Pure so the drop bug is testable without
  timing.
- **No timer (8).** Delete the 30 s timer. Scans happen at `start()`, on expand (the controller
  already calls `history.refresh()` in `set`) and from `store.onRemove`.
- **Skip unchanged directories (8).** Per project directory, cache `(dir mtime, [(file, mtime)])`.
  A directory whose mtime is unchanged is not re-listed. A directory's mtime does not change when
  a transcript is appended, so `refresh(touched: String?)` takes the id of the session that just
  ended; a directory containing `<touched>.jsonl` is always re-listed. architect decided: accept
  that a session Bellhop does not track (no hooks) can show a stale title/time until its directory
  gains or loses a file or Bellhop restarts.
- The chunk readers live in a new `Sources/Bellhop/Transcript.swift` so live rows can reuse them
  (3.5): `Transcript.head(_ url:) -> (cwd: String, firstPrompt: String?)` and
  `Transcript.lastAITitle(_ url:) -> String?`. Both tolerate a file that is being appended to: a
  final line without its newline is ignored.
- Roots are injectable: `init(claudeRoot: URL = HistoryStore.root, codexDB: URL? =
  CodexHistory.defaultDB)`; scanning is a static, synchronous function of
  `(root, cache, touched)` so tests call it directly on temp dirs.

**Codex history** is a new `Sources/Bellhop/CodexHistory.swift` using `import SQLite3` (the SDK
module autolinks; WP0 also adds `.linkedLibrary("sqlite3")` to the `Bellhop` target to make the
dependency explicit).

- DB: `($CODEX_HOME or ~/.codex)/state_5.sqlite`, table `threads`.
- Open `SQLITE_OPEN_READONLY`, `sqlite3_busy_timeout` 250 ms. If open **or the first
  prepare/step** returns `SQLITE_CANTOPEN` and `<db>-wal` does not exist, reopen with
  `URL(fileURLWithPath:).absoluteString + "?immutable=1"` and `SQLITE_OPEN_URI`. (On a WAL
  database the failure surfaces at the first statement, not at open.) Never issue a write.
- Query: `SELECT id, name, title, first_user_message, cwd, COALESCE(updated_at_ms, updated_at *
  1000) FROM threads WHERE archived = 0 ORDER BY 6 DESC LIMIT ?`.
- Title is the first non-empty of `name`, `title`, `first_user_message`; rows with none are
  skipped. Any failure (missing file, not a database, missing column) returns `[]`.
- `CodexHistory.title(forThread id: String, db: URL = defaultDB) -> String?` returns the first
  non-empty of `name`, `title` for one thread (same open rules), for live Codex rows (3.5).
- `HistoryStore` merges Claude and Codex entries, sorts by `lastActive`, applies the limit. Live
  ids are already excluded by `Metrics.historyShown`.

### 3.5 Sessions: agent-specific liveness, subagents, background shells

**Liveness.** Claude's pid is the session's own process; Codex's pid is a host (`codex
app-server`) shared by many threads. The rule is one pure function next to `prune()`:

```swift
enum Liveness {
    static let idleExpiry: TimeInterval = 6 * 3600
    static func isGone(_ s: AgentSession, restored: Bool, now: Date,
                       alive: (Int32) -> Bool) -> Bool
}
```

| Case | Gone when |
|---|---|
| `pid > 0`, process dead (either agent) | immediately. For Codex this drops every thread of a dead host in one prune pass |
| `pid <= 0` (either agent) | idle longer than `idleExpiry` (existing rule) |
| Codex, `restored`, host alive | idle longer than `idleExpiry` |
| anything else | never (SessionEnd removes it) |

`restored` means "replayed from the spool and not yet confirmed by a live event"; the store keeps
it as a private `Set<String>` (insert on `ingest(replay: true)`, remove on live ingest and on
`remove`). `prune(now:alive:)` gets defaulted parameters so tests inject both.

architect decided: the restored-idle rule is Codex-only. A live host cannot vouch for one of its
threads, so a missed SessionEnd would otherwise leave a zombie for the host's lifetime (42 days
observed). Claude keeps "pid alive means alive": applying idle expiry there would drop a real
overnight session every time Bellhop restarts.

The `/clear` dedupe (`SessionStore.swift:66-73`) applies only when the incoming session and the
other session are both `agent == "claude"`.

No reducer change is needed for Codex's eight base events; observed payloads (in
`ws-codex/hook.d/`) already reduce correctly. Tests lock that in.

**Subagents and background shells (D).** Verified in the Claude Code 2.1.337 binary:

- Every hook payload carries `agent_id` and `agent_type` when it fires inside a subagent, and
  `agent_id` is absent on the main thread. (This comes from the base hook-input builder; the
  helper `aSe` the brief pointed at only adds `mcp_server`.)
- `SubagentStart` = base + `agent_id`, `agent_type` (of the new subagent).
- `SubagentStop` = base + `agent_id`, `agent_type`, `agent_transcript_path`,
  `last_assistant_message`, `background_tasks`, `session_crons`.
- `Stop` = base + `last_assistant_message`, `background_tasks`, `session_crons`.
- `background_tasks` is an array of `{id, type, status, description}` plus `command` for shells
  and `agent_type` for subagents. `type` is a display name: `"shell"`, `"subagent"`, `"monitor"`,
  `"workflow"`, `"MCP task"`, `"teammate"`, ... . It lists **only** tasks that are `running` or
  `pending` **and backgrounded**; finished tasks and foreground (awaited) subagents are absent.
- There is no hook event for a background task finishing.

Model (in `Session.swift`):

```swift
struct Subagent: Identifiable, Equatable {
    let id: String            // agent_id, or the task id when it came from a Stop snapshot
    var type: String          // agent_type
    var description: String?  // from the launching Agent/Task call or the snapshot
    var tool: ToolActivity?   // last tool it ran, when hooks attribute it
}
struct BackgroundShell: Identifiable, Equatable {
    let id: String            // tool_use_id, or the task id from a snapshot
    var command: String       // first line
}
// AgentSession: var subagents: [Subagent] = [], var shells: [BackgroundShell] = []
```

Reducer rules (`agentID` = non-empty `ev["agent_id"]`):

| Event | Effect |
|---|---|
| `PreToolUse`, main thread, tool `Agent`/`Task` | remember `(subagent_type, description)` in a small pending queue (cap 8); then existing behaviour |
| `SubagentStart` | append `Subagent(agent_id, agent_type)` if new; take the first pending entry of the same type as its description. Phase unchanged. Ignored without `agent_id` |
| `PreToolUse`/`PostToolUse`/`PostToolUseFailure` with `agentID` | update that subagent's `tool` (create the subagent if its start was missed). Do **not** touch the session's `tool`, `phase` or `attention`, except: clear the attention and return to `.working` if this same `agentID` raised it |
| `PermissionRequest` or a blocking tool with `agentID` | session attention as today, and record `attentionFrom = agentID` |
| `PreToolUse` `Bash` with `tool_input.run_in_background == true` (any thread) | append `BackgroundShell(tool_use_id, first line of command)` |
| `SubagentStop` | remove the subagent with that `agent_id`. Phase, `lastMessage` unchanged |
| `Stop` with a `background_tasks` array | replace `shells` with the `"shell"` entries and `subagents` with the `"subagent"` entries (keep an existing `tool` when ids match). Classify by `type`, falling back to "has `command`" / "has `agent_type`" |
| `Stop` without `background_tasks` | clear `shells`; leave `subagents` (Start/Stop pairs maintain them) |
| `SessionStart` (not `compact`) | clear both and the pending queue |
| `SessionEnd` | session removed (existing) |

Non-obvious choices:

- Today a subagent's tool events overwrite the session's tool line and can clear the main
  thread's attention. Attribution by `agent_id` fixes both, which is why subagent events stop
  driving the session phase.
- The snapshot is applied only on the main `Stop`, not on `SubagentStop`: foreground siblings are
  absent from `background_tasks`, so applying it there would drop subagents that are still
  running, and the registry's scope inside a subagent is unverified.
- architect decided: shells are "listed while running", with no "done" state. The snapshot omits
  finished tasks and its ids cannot be correlated with `tool_use_id`, so "done" is only observable
  as absence. Replacing the list wholesale on each `Stop` avoids duplicates.

**Session titles (E).** Root cause of "the titles aren't clear": the row's primary label is the
cwd's last component (`AgentSession.project`), and many sessions share one folder.

Model additions in `Session.swift`: `firstPrompt: String?` (set by the first `UserPromptSubmit`)
and `foundTitle: String?` (a title looked up outside the hook stream). Pure helpers:

```swift
extension AgentSession {
    /// session_title -> foundTitle -> first prompt (80 chars) -> last prompt -> location
    var displayTitle: String
    /// "atlas", or "~/Projects" when cwd is the home directory or a direct child of it
    func location(home: String = NSHomeDirectory()) -> String
}
enum SessionLabels {
    /// id -> title; sessions whose titles collide get " · <tty>" or " · <first 4 of id>"
    static func titles(_ sessions: [AgentSession]) -> [String: String]
}
```

Resolution order, per the requirement: (1) Claude's `session_title` from `SessionStart`;
(2) the latest `ai-title` in the session's transcript; (3) the first user prompt, truncated;
for Codex, `threads.name`/`title` by session id takes the place of (2).

`foundTitle` is filled by the store, not the reducer, so the reducer stays pure:
`SessionStore` gets `@ObservationIgnored var titleLookup: ((_ agent: String, _ id: String,
_ transcriptPath: String?) -> String?)?` and calls it on `SessionStart`, on `Stop` (Claude
retitles as a session goes on) and on every replayed event; a non-nil result replaces
`foundTitle`. Reasoning: the lookup needs the transcript reader and the Codex database, which
belong to the history package built in parallel; injecting it keeps wave 1 packages compiling on
their own, and tests pass a closure. The wiring is `Sources/Bellhop/TitleLookup.swift` (WP8, installed by WP5):
Claude -> `Transcript.lastAITitle` on `transcript_path` (only if it ends in `.jsonl`), Codex ->
`CodexHistory.title(forThread:)`. The read is a 256 KB tail on the main thread at turn end, the
same cost class as the existing `Git.branch` read.

Disambiguation runs over the live list at render time: every member of a group with the same
`displayTitle` gets the suffix, tty if known, else the first four characters of the id.

"Generic parent" is defined as the home directory or a direct child of it (architect decided):
those show as `~` or `~/Projects`; everything else shows its last component.

**Follow-up to the above (WP7, after WP3; decisions 6 and 8).** WP3 was built from the text
above. These deltas are a separate package so WP3's brief did not change under it.

- *Title.* `displayTitle` becomes `String?`: `session_title` -> `foundTitle` ->
  `Headline.make(firstPrompt)` -> `nil`. The view renders `nil` as "New session" at 0.6. The
  last-prompt and location fallbacks are removed (the folder never leads). `Headline.make` strips
  a leading "please", "can you", "could you" (case-insensitive, with trailing comma or space),
  collapses whitespace, cuts at a word boundary to at most 60 characters with an ellipsis, and
  capitalises the first letter. `titleLookup` is also called on `UserPromptSubmit`.
  `SessionLabels.titles` keeps the collision suffix and also applies it to rows with no title.
- *Meta rule.* A meta field appears only when it varies. `SessionLabels.meta(_:home:)` returns,
  per live session, the pieces to show: the folder (`location`) only when it differs from the
  folder most rows share (a folder counts as shared when at least two rows have it and it has
  strictly the most rows); the branch only when it is not `main` or `master`; the agent only when
  the list contains more than one agent. `SessionLabels.commonFolder(_:)` is exposed for history
  rows.
- *Child timing.* `Subagent` and `BackgroundShell` gain `startedAt` (event time; entries created
  from a `Stop` snapshot keep an earlier time when ids match, else use the snapshot time).
- *Shell liveness.* There is no hook when a background shell exits, so on the existing 4 s prune
  tick, for each Claude session with `pid > 0` and shells, list the command lines of the pid's
  descendant processes (new `Sources/Bellhop/ProcessTree.swift`, `sysctl` `KERN_PROC` for the
  tree and `KERN_PROCARGS2` for argv) and drop a shell whose probe has been absent for two
  consecutive ticks. The probe is the longest prefix of the command's first line that contains
  none of `' " \ $` or a backtick; shells whose probe is shorter than four characters are never
  dropped this way. Pure and injectable: `ShellLiveness.probe(_:)`,
  `ShellLiveness.step(shells:misses:commands:)`, and `prune(now:alive:descendants:)` with a
  defaulted third parameter. The builder must first confirm how Claude Code wraps background
  commands by inspecting the process tree under its own session (the builder is running inside
  one); if the command text is not in any descendant's argv, stop and report rather than guess.
- Shells and subagents never change a session's phase (already true), so a dev server cannot
  make the island look busy.

### 3.6 Codex hooks: argv, installer, trust, status

**argv flow** (`Sources/BellhopHook/main.swift:18-38`):

```
bellhop-hook                    hook mode, agent "claude"          (unchanged)
bellhop-hook codex              hook mode, agent "codex"
bellhop-hook codex-install      write hooks, trust them, print status, exit with status code
bellhop-hook codex-uninstall    remove our hooks; 0 on success, 5 on error
bellhop-hook codex-status       print one line; exit code below
bellhop-hook install|uninstall|status|help                         (Claude, unchanged)
```

`codex` is a `case` in the existing switch that only sets `agentName = "codex"` and falls through
to hook mode; it must not `exit`. The envelope's `"agent"` becomes `agentName`. Everything else in
hook mode is shared: exit 0, empty stdout, 3 s alarm, spool, trimming. The hook's parent is the
app-server, so `pid` is the host pid and `tty` is empty with no extra code. `VSCODE_PID` is not
forwarded: nothing consumes it (architect decided).

**Where the RPC client lives.** In the hook target (`Sources/BellhopHook/CodexRPC.swift`,
`CodexInstaller.swift`), so the CLI works standalone and the app shells out exactly as it does for
the Claude installer. The two executables share no module; the app-side consumer is a thin
`CodexHooks` type that runs the subcommands and maps exit codes.

**Paths.** `codexHome` = `$CODEX_HOME` if non-empty, else `Installer.home/.codex`. The codex
binary is the newest `Installer.home/.vscode/extensions/openai.chatgpt-*/bin/*/codex` that is
executable, "newest" by numeric comparison of the directory name. Because both hang off
`Installer.home`, `BELLHOP_HOME` makes the whole flow hermetic, including "codex not found".

**hooks.json.** Same shape as Claude's. Events and timeouts:
`SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SubagentStart,
SubagentStop` at 5 s; `Interrupt, SessionEnd` at 3 s. Ten events. Command:
`'<abs path to bellhop-hook>' codex` (same single-quote quoting as Claude). Strip-then-append
reuses the Claude logic, factored out of `Installer.run` into shared static helpers; Claude's
output must stay byte-identical. The Claude event list gains `SubagentStart` and `SubagentStop`
(13 events).

Idempotence and backups: compute the new document; if it equals the existing one, write nothing
and make no backup (this also keeps the file's mtime stable, which the stale-host check relies
on). Otherwise back up to `hooks.json.bellhop-backup-<stamp>` and write atomically. An empty
result is written as `{"hooks":{}}`, never by deleting the file. An unparseable file is refused
(exit 5, untouched).

**Trust** (`CodexRPC`): spawn `<codex> app-server` with `CODEX_HOME=<codexHome>`, cwd
`codexHome`, stdin/stdout pipes, stderr discarded. Newline-delimited JSON, no `jsonrpc` field.

1. `{"id":0,"method":"initialize","params":{"clientInfo":{"name":"bellhop","version":"1"}}}`;
   read until the reply with `id` 0.
2. `{"method":"initialized"}`.
3. `hooks/list {"cwds":[codexHome]}` -> `result.data[0].hooks[]`.
4. Ours = `source == "user"` and `command` contains `bellhop-hook`. If any has
   `trustStatus != "trusted"`: back up `config.toml` (if it exists), then one `config/batchWrite`
   with an edit per hook `{keyPath:"hooks.state", mergeStrategy:"upsert",
   value:{"<key>":{"trusted_hash":"<currentHash>"}}}` and `reloadUserConfig:true`.
5. `hooks/list` again; all of ours must be `trusted`.

Replies are matched by `id`; notifications and server requests in between are skipped. Every read
has a deadline (10 s per call, 20 s overall); the child is always terminated. `config.toml` is
never edited by hand. Uninstall leaves old `hooks.state` entries behind: they are bound to a hash
and inert once the hook is gone (architect decided; removing them needs an unverified RPC).

**Status codes** (shared by `codex-status` and `codex-install`; first match wins):

| Exit | Meaning | Printed |
|---|---|---|
| 5 | hooks.json unparseable or unwritable | `Could not parse ...` |
| 1 | fewer than 10 of our events present | `Codex hooks: N/10 events installed` |
| 4 | installed, codex binary not found or RPC failed | `... installed; trust unknown (codex not found)` |
| 2 | installed, at least one of ours `untrusted` or `modified` | `... installed, untrusted` |
| 3 | installed, trusted, a stale host is running | `... trusted; reload VS Code` |
| 0 | installed, trusted, no stale host | `... trusted` |

**"Needs VS Code reload"** = a same-user process named `codex` whose effective `CODEX_HOME`
equals ours and whose start time is earlier than `hooks.json`'s mtime. Start time and name come
from `sysctl(KERN_PROC)`; the other process's environment from `sysctl(KERN_PROCARGS2)`
(its `CODEX_HOME`, defaulting to the real user home's `.codex`; compare with symlinks resolved).
architect decided over "no Codex event seen since install": the process check is true to what the
user must do, and scoping by `CODEX_HOME` keeps it testable on a machine where the real, 42-day
app-server is running.

**App side** (`Sources/Bellhop/CodexHooks.swift`): `enum CodexHookState { unknown, notInstalled,
active, untrusted, needsReload, trustUnknown, error }` with `init(exitCode:)` and `menuStatus`;
`final class CodexHooks` with `state`, `refresh()`, `install()`, `uninstall()`. All three run the
hook binary off the main thread and publish on main. `refresh()` first checks whether
`codexHome/hooks.json` mentions `bellhop-hook` and reports `.notInstalled` without spawning
anything if not. Refresh happens at launch, when the menu opens (the menu shows the cached state)
and after install/uninstall.

Menu (between the Claude block and the preferences):

```
Codex hooks: <not installed | active | untrusted - reinstall | reload VS Code | trust unknown | checking...>   (disabled)
Install Codex Hooks / Reinstall Codex Hooks
Remove Codex Hooks                                             (disabled when not installed)
```

### 3.7 Jump and resume (finding 10; decisions 5 and 6)

- **Never block the close (P0-4).** Today `Jumper.jump` runs `NSAppleScript` and
  `Process.waitUntilExit` on the main thread right after `set(.collapsed)`, which stalls the
  close spring for 100-500 ms. New rule: every external action in `Jumper` runs through one
  helper, `Run.detached(_ executable: String, _ args: [String], completion: ((Int32, String) ->
  Void)?)` (a `Process` with a `terminationHandler`, output captured, completion on main).
  AppleScript goes through `/usr/bin/osascript -e`. Nothing in `Jumper`, `CodexHooks` or `Hooks`
  calls `waitUntilExit` or `NSAppleScript`. Fallbacks that used a script's boolean result
  (Terminal/iTerm tab found or not) move into the completion. The controller starts the close
  spring and calls `Jumper` on the next main-queue turn.
- **Live Codex session** (`s.agent == "codex"` and no tty): open `vscode://file<cwd>`, and in its
  completion handler `vscode://openai.chatgpt/local/<session id>`. A Codex session with a tty
  (CLI) takes the existing terminal path.
- **Codex history**: the same two URLs when something handles `vscode://`; otherwise run
  `'<bundled codex>' resume <id>` in Terminal at `cwd`. No handler and no binary: log and return.
- **Claude resume (finding 10)**: a pure `resumePlan(terminalRunning:)` picks `.firstWindow`
  (Terminal not running: `activate`, wait up to 3 s for a window, `do script ... in window 1` if
  its selected tab is not busy, so launch does not leave a second window) or `.newWindow`
  (today's behaviour). lead decided: no new-tab path.
- `Jumper.resume(_ h: HistoryEntry)` dispatches on `h.agent`, so the controller's
  `perform(.resume)` does not change. Id validation (hex and `-`) applies to both agents.
- The app needs the bundled codex path only here; a ten-line locator is duplicated in `Jumper`
  (parameterised by extensions directory for tests) rather than adding a shared target.

### 3.8 Rows, chrome and collapsed wings (decisions 6, 7, 8; built in WP6)

Port from the UX prototype where it helps; the rules below are the contract. Row text comes from
pure functions in a new `Sources/Bellhop/RowText.swift` so it is testable.

**Live row** (58 pt; 80 pt with option hints; 78 pt with a child line):

- Line 1: title in SF 13 semibold at 0.95 (from `SessionLabels.titles`; "New session" at 0.6 when
  there is none), then meta in mono 10.5 at 0.38 on the same line, from `SessionLabels.meta`
  (folder, branch, agent, each only when it varies).
- Line 2, SF 12 at 0.6, what it is doing:
  - working: a verb in lavender plus the target in mono 11 ("Editing IslandController.swift").
    Verbs: Edit/Write/MultiEdit/NotebookEdit "Editing", Read "Reading", Bash "Running",
    Grep/Glob "Searching", WebFetch "Fetching", WebSearch "Searching the web", Agent/Task
    "Waiting on N agents" when subagents are running (else "Delegating"), TodoWrite "Planning",
    anything else the tool label; no tool: "Thinking";
  - your turn: the first sentence of the last message;
  - needs you: the question at 0.95; when a subagent raised it, "<agent type> asks: ...";
  - ready: "Waiting for your first prompt" at 0.4;
  - error: the message, coral.
- Line 3, optional: option hints when the row needs you and has options, otherwise the child
  line. Hints replace the capsules: `1 Global   2 This project   3 Ask each time`, digit in mono
  10.5 orange at 0.8, label SF 12 at 0.75, 14 pt apart, 16 pt line.
- Right column, 64 pt: the state word in SF 11 medium, tinted, then elapsed in mono. On hover
  the elapsed time swaps to "Jump".
- Tile: the 20 x 36 textured tile stays on live rows only. Only working (hatching) and needs-you
  (digits, at most 2 Hz) animate. Every `Canvas`/`TimelineView` pauses while collapsed and under
  Reduce Motion.
- Hover fill white 0.07, radius 10. Arrow cursor.

**Child line (decision 8).** One line per row, 16 pt plus a 4 pt gap. At most three items, 14 pt
apart, then "+n" at 0.38. Agents first, newest first, then shells. Agent item: SF Symbol
`arrow.triangle.branch` 9 pt lavender at 0.8, description in SF 11 at 0.55 (fallback: the agent
type), elapsed in mono 10 at 0.3. Shell item: `apple.terminal` 9 pt at 0.45, first line of the
command in mono 10.5 at 0.55, at most 28 characters, middle-truncated, elapsed. A finished agent
fades out. Subagent tool calls never touch line 2. Nothing about children appears in the
collapsed wings or the peek.

**Sections.** "Needs you", "Your turn", "Working", "Recent": SF 11 semibold, sentence case, 0.42,
plain count at 0.25, no hairline, no leading zeros. Mono is for machine strings only (files,
commands, branches, elapsed times).

**Row order freeze (P1-8).** While the pointer is inside the island, rows do not move: grouping
and order are frozen at the moment `ui.hovering` became true (a row keeps its slot and section
while its tile and state word update; new sessions append; removed ones disappear). The frozen
order is released, with the 0.25 s spring, when the pointer leaves or on the next open. The
frozen snapshot lives in `IslandUI` and `Metrics.groups` reads it, so the controller's sizing and
the view agree.

**Recent (history).** Five rows, 30 pt, no swatch, text aligned with live titles at x = 42.
Title in SF 12 at 0.75; right side `[agent · ][folder · ]3h ago` with the same "only when it
varies" rule (`SessionLabels.commonFolder`). Hover shows "Resume". A "Show more" row
(`.showMore`) expands the section in place to 20, scrolling; `ui.historyExpanded` resets on
close. Live sessions are excluded.

**Header.** No wordmark, no legend footer. Beside the camera: left "5 sessions" (SF 12 semibold,
0.9); right "2 need you" in orange, else "1 working" in lavender. The header is not a target.

**Empty state.** "Nothing running. Start `claude` in a terminal and it appears here." with
`claude` in mono, then Recent. The "hooks: not installed · Install" line stays when hooks are
missing.

**Peek (P1-10).** 480 pt wide, no right column. The band beside the camera shows the state word
("Question") left and elapsed right, or "2 need you" when `ui.peekCount > 1`; below it the row
with title, question and hints. No child line. The row is a `.jump` target; the rest of the peek
is `.open`.

**Collapsed wings (P1-5).** 44 pt each. Left: one 5 pt flat dot per live session, at most four,
4 pt apart, in rank order, 14 pt inset; tinted per phase, ready at 45 % opacity; working dots
breathe. Right: a 6 pt dot and one number, SF 12 semibold with monospaced digits, for the most
urgent class: needs-you or error in orange with the pulse ring, else your turn in cream, else
working in lavender. No leading zeros, no bars, no textures. Quiet rule: when nothing is working
or needs you and every your-turn row is older than 15 minutes, hide the wings and show the bare
notch; any transition brings them back. The rule is a pure function of the sessions and `now`.

**Shape.** Corner radii: collapsed bottom 9, expanded 22; ear 6 collapsed, 12 open.

**Displays (P2-14).** Unchanged behaviour, to be kept: the built-in notch screen only; with no
notch screen, a pill on the main screen; never mirrored.

**Icon (P2-15, WP9).** At 16-32 px the icon is gradient, notch and orange dot only; the digit
texture and state tiles appear from 64 px up.

**Snapshot.** Demo data follows the prototype: five sessions, four in `~/Projects`, one Codex
row, one row with two subagents and a shell, one Codex history entry. Shots: idle notch,
collapsed, collapsed-quiet, peek, expanded, empty, empty without hooks. `docs/screens/*.png` are
regenerated from it, since the README shows them.

## 4. Interfaces between packages

A package may rely only on packages listed in its "Depends on". These are the contracts.

| Provider | Contract | Consumer |
|---|---|---|
| WP0 (done) | `Paths.support` is a `static var`; `Installer.home` honours `BELLHOP_HOME`; `BellhopTests` target; `scripts/test.sh [unit|hook]` | all |
| WP1 | `Motion` (complete table from 3.1); `InteractionPolicy`, `HoverPolicy`, `PeekClock`; `IslandTarget` cases `.open`, `.jump`, `.resume`, `.installHooks`, `.showMore`; `\.islandPerform`; `IslandUI.peekCount`, `IslandUI.historyExpanded`; `Metrics.panelSize(notch:)`; `set(_:opener:)`; the geometry test | WP5, WP6 |
| WP2 | `HistoryEntry.agent`; `HistoryStore.refresh(touched:)` (defaulted); `HistoryStore(preview:)`; `Transcript.lastAITitle(_:)`; `CodexHistory.title(forThread:db:)` | WP5, WP6, WP8 |
| WP3 | `AgentSession.subagents`, `.shells`, `.attentionFrom`, `.foundTitle`, `.firstPrompt`, `location(home:)`; `SessionStore.titleLookup` | WP7 |
| WP4 | CLI and exit-code table in 3.6 | WP8 (runtime only) |
| WP7 | `displayTitle: String?`; `Headline.make`; `SessionLabels.titles`, `.meta`, `.commonFolder`; `startedAt` on children; `prune(now:alive:descendants:)` | WP6 |
| WP8 | `Run.detached`; non-blocking `Jumper.jump(to:)` / `Jumper.resume(_:)`; `CodexHooks`, `CodexHookState`; `TitleLookup.resolve(agent:id:transcriptPath:)` | WP5 |
| WP6 (while WP5 runs beside it) | keeps the signatures of `Metrics.frameSize(_:_:_:_:)`, `Metrics.windowSize(for:_:)`, `Metrics.historyShown(_:_:)`, `Metrics.panelSize(notch:)` and the `IslandUI` fields the controller uses (`mode`, `hovering`, `hovered`, `targets`, `listRegion`, `peekID`, `peekCount`, `historyExpanded`, `notch`, `hasNotch`, `hooksInstalled`, `onFrame`) | WP5 |

## 5. Work packages

Execution notes for the orchestrator (architect decided):

- Run each wave's builders in private copies of the tree (`rsync -a --exclude .build` into the
  session scratchpad), then copy each package's owned files back. A shared tree makes every
  builder's `swift build` compile the others' half-written files and contend on `.build`.
- The scratchpad sources (`ws-tests`, `ws-codex`) can vanish on reboot. If they are missing, WP0
  and WP4 stop and report.
- Swift equivalents of the playbook's test rules: `@Test(arguments:)` for tables, `#require` for
  preconditions, `#expect` for the claim. Any suite that touches `SessionStore` starts with
  `init() { _ = TestEnv.support }`. No test may execute AppleScript, open a URL, post a CGEvent or
  read the real `~/.claude` / `~/.codex`.
- "Zero warnings" is only meaningful on a clean build: run `swift package clean` first.

### Schedule

At most four builders at once. Files are disjoint among packages that can run together.

| Package | Status | Can start when |
|---|---|---|
| WP0 | done | - |
| WP2, WP3, WP4 | briefed from the previous revision | - |
| WP1 | not started | now |
| WP9 (icon) | not started | any free slot; no dependencies |
| WP7 (session follow-up) | not started | WP3 is staged |
| WP8 (jump, Codex app side, title lookup) | not started | WP2 is staged |
| WP5 (controller wiring, keyboard) | not started | WP1, WP4, WP7, WP8 are staged |
| WP6 (views) | not started | WP1, WP2, WP7 are staged |

WP5 and WP6 run side by side on disjoint files.

### Preconditions

The `IslandPanel` hotfix (set `isFloatingPanel` before `level`, so the panel stays above the
menu bar) is staged in `IslandController.swift`. WP1 and WP5 must preserve it.

### Wave 0

#### WP0 - Test harness port and seams

- **Owns:** `Package.swift`, `scripts/test.sh`, `scripts/test-hook.sh`,
  `Tests/BellhopTests/Support.swift`, `Tests/BellhopTests/SessionTests.swift`,
  `Tests/BellhopTests/StoreTests.swift`, and one-line seams in
  `Sources/Bellhop/SessionStore.swift`, `Sources/BellhopHook/Installer.swift`,
  `Sources/BellhopHook/main.swift`.
- **Spec:** copy the three test files and two scripts unchanged from
  `/private/tmp/claude-501/s/244453768034/scratchpad/ws-tests` (keep them executable). Add the
  `BellhopTests` test target exactly as in that workspace's `Package.swift` and
  `linkerSettings: [.linkedLibrary("sqlite3")]` on the `Bellhop` target. Seams, nothing more:
  `Paths.support` `let` -> `var`; add `Installer.home` (reads `BELLHOP_HOME`) and use it for
  `settingsURL`; `main.swift`'s `supportDir` uses `Installer.home`. Do not copy any other source
  from `ws-tests`: it is an older baseline.
- **Acceptance:** `scripts/test.sh` prints 45 passing unit tests and `62 passed, 0 failed`;
  `swift package clean && swift build -c release 2>&1 | grep -c "warning:"` prints `0`.
- **Depends on:** hotfix staged.

### Wave 1 (after WP0)

#### WP1 - Interaction core: click model, fixed panel, hover, peek clock, motion  (P0 + A: 1-5, 9, 12, 13)

- **Owns:** `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/IslandView.swift`,
  `Sources/Bellhop/Targets.swift`, `Sources/Bellhop/InteractionPolicy.swift` (new),
  `Sources/Bellhop/Motion.swift` (new), `Tests/BellhopTests/InteractionPolicyTests.swift` (new),
  `Tests/BellhopTests/PanelGeometryTests.swift` (new).
- **Spec:** sections 3.1, 3.2 (everything except "Keyboard"), 3.3. Priority order: (1) the click
  table and the fixed click-through panel; (2) motion constants; (3) hover policy and
  acknowledgement; (4) peek clock; (5) accessibility, warm-up (3.1.2), timing log (3.1.3).
  - `Motion.swift` holds the whole table in 3.1, including the constants only WP6 will use.
  - `IslandController.swift`: fixed panel and `ignoresMouseEvents` toggling; global
    `mouseMoved` monitor; `set(_:opener:)` recording `openedAt`; click path through
    `InteractionPolicy.click`; `HoverPolicy`; `PeekClock` with hover pause and coalescing;
    tracking-area filtering; ctrl-click; `refreshPointer()` and the 300 ms collapse after the
    menu; state cleared on collapse; `.showMore` toggling `ui.historyExpanded`; async `onFrame`
    assigned before the host exists; `\.islandPerform` injection. Remove `setWindow` resizing
    and the shrink timer. Keep the staged `IslandPanel` hotfix, the menu contents, `Hooks` and
    `Chime` as they are.
  - `IslandView.swift`, mechanical changes only (WP6 does the redesign): `Metrics.panelSize`,
    a `Metrics` helper for the effective mode of a mode about to be shown, animation literals
    replaced by `Motion` (springs, content in/out with scale and offset, stagger rule), hover
    growth removed from `bodySize` and the hover acknowledgement drawn instead, `.toggle` call
    sites removed, `.open` on the collapsed view and the peek body, `IslandUI.peekCount` and
    `IslandUI.historyExpanded`.
- **Tests (pure):**
  - Click: collapsed -> `.expand` for click counts 1, 2, 3; `.open` target -> `.expand`; header
    or empty area (no target) while expanded or peeking -> `.none` at any time; row at 0.24 s
    since open -> `.none`, at 0.26 s -> `.perform`; row with `clickCount == 2` -> `.none`; a
    hover-open followed by a header click at +0.05 s and +2 s leaves the island open.
  - `isMenuClick`: right-click, ctrl-left-click, plain left-click.
  - Hit region: inside the body; 3 pt outside while already inside stays in, 5 pt outside leaves;
    3 pt outside when not inside is out.
  - Dwell: fires only after 120 ms of stillness; a 6 pt move keeps, a 6.1 pt move restarts; the
    same move with `pinnedTop` keeps; `eligible == false` cancels.
  - Re-arm: after 0.15 s outside and not after 0.14 s; early re-entry resets the outside clock;
    disarmed while the pointer never left; re-entry 0.9 s after a leave-close schedules 0, 1.1 s
    after schedules the full dwell, and a non-leave close never gets the zero dwell.
  - Peek clock: durations per phase; pause then resume with 4 s left gives 4 s, with 0.5 s left
    gives 1.5 s; coalesces at 0.9 s and not at 1.1 s.
  - Geometry invariant (3.1.1) over all modes, an attention peek, 0, 1 and 12 sessions with full
    history, three notch sizes and the no-notch pill.
  - `Motion` sanity: every constant equals the value in 3.1.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings. Report
  the measured first-open and warm-open milliseconds from the `motion` log if the app could be
  run (it exits if another Bellhop instance is running: do not kill the user's copy; list it
  under COULD NOT RUN instead).
- **Depends on:** WP0.

#### WP2 - History hardening, transcript reader, Codex history  (A: 6, 7, 8 + C history + E reader)

- **Owns:** `Sources/Bellhop/History.swift`, `Sources/Bellhop/Transcript.swift` (new),
  `Sources/Bellhop/CodexHistory.swift` (new), `Tests/BellhopTests/HistoryTests.swift` (new),
  `Tests/BellhopTests/TranscriptTests.swift` (new), `Tests/BellhopTests/CodexHistoryTests.swift`
  (new).
- **Spec:** section 3.4. `refresh(touched:)` has a defaulted parameter; do not edit `App.swift`.
- **Tests:**
  - Transcript: title from the last ai-title; fallback pieces (`cwd`, first prompt) from the
    head; meta and `<`-prefixed prompts skipped; ai-title beyond the head chunk but inside the
    tail; file larger than head + tail with garbage in the middle; cut line at a chunk edge
    ignored; empty file and promptless file -> `nil`; missing file -> `nil`.
  - Live-growing file: read a title, append more lines including a newer ai-title, read again
    and get the newer one; append half a line with no newline and still get the last complete
    title; truncate the file between two reads without a crash.
  - `ScanGate`: request while idle starts, request while scanning defers, finish reports the
    deferred request exactly once.
  - Directory cache: a new file is picked up; an appended file in an unchanged directory is
    stale without `touched` and fresh with it.
  - Codex: order, title precedence, ms timestamps, `agent == "codex"`; archived and title-less
    rows excluded; missing file, non-database file, missing column -> `[]`; WAL database with an
    open writer reads uncheckpointed rows; WAL-mode database in a read-only directory with no
    `-wal` reads through the immutable fallback; database bytes unchanged after a load;
    `title(forThread:)` prefers `name`, falls back to `title`, returns `nil` for an unknown id.
  - Merge: mixed agents sorted by time and capped.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings.
- **Depends on:** WP0.

#### WP3 - Session model: liveness, subagents, shells, titles  (C liveness + D reducer + E model)

- **Owns:** `Sources/Bellhop/SessionStore.swift`, `Sources/Bellhop/Session.swift`,
  `Tests/BellhopTests/CodexSessionTests.swift` (new),
  `Tests/BellhopTests/SubagentTests.swift` (new), `Tests/BellhopTests/TitleTests.swift` (new).
- **Spec:** section 3.5. Keep `AgentSession.project` compiling (the views still use it until
  WP6).
- **Tests:**
  - Codex reducer with the observed payloads (SessionStart -> UserPromptSubmit -> PreToolUse
    Bash -> PermissionRequest -> PostToolUse -> Stop; Interrupt -> your turn; SessionEnd
    removes).
  - `Liveness.isGone` as a table over agent x pid x restored x idle x alive, including: two
    Codex sessions on one dead pid both go (with `onRemove` and spool files deleted) while a
    Claude session survives; restored Codex idle 7 h goes, the same session after a live event
    stays, restored Claude idle 7 h stays.
  - Dedupe: Claude `/clear` still evicts; Codex SessionStart on a shared pid evicts nothing.
  - Subagents: start/stop pair; description taken from the pending Agent call; tool attribution
    leaves the session tool alone; a subagent PreToolUse does not clear a main-thread attention;
    a permission raised by a subagent is cleared by that subagent's PostToolUse and not by
    another's; SubagentStop keeps `lastMessage`; start without `agent_id` ignored.
  - Shells: `run_in_background` true adds, false or absent does not; a Stop snapshot replaces
    both lists (shell + subagent + ignored `monitor` entry); an empty snapshot clears; Stop
    without the key clears shells and keeps subagents; SessionStart clears, `compact` does not.
  - Titles: each step of the order wins over the ones below it and is skipped when empty
    (session_title, found title, first prompt truncated to 80, last prompt, location); the
    store calls `titleLookup` on SessionStart, Stop and replay and not on other events; a `nil`
    lookup result keeps the previous found title; `firstPrompt` is not overwritten by later
    prompts.
  - Location: home -> `~`; a direct child of home -> `~/Projects`; deeper -> last component;
    empty cwd -> `session`.
  - Disambiguation: unique titles untouched; two equal titles both get a suffix, tty when
    present, else the first four characters of the id; three-way collision; suffixes differ.
  - The existing 45 tests pass unchanged.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings.
- **Depends on:** WP0.

#### WP4 - Hook binary: Codex argv, installer, trust, status  (C hooks + D event lists)

- **Owns:** `Sources/BellhopHook/main.swift`, `Sources/BellhopHook/Installer.swift`,
  `Sources/BellhopHook/CodexInstaller.swift` (new), `Sources/BellhopHook/CodexRPC.swift` (new),
  `scripts/test-hook.sh`.
- **Spec:** section 3.6. Reference scripts: `ws-codex/rpc4.py` (trust), `rpc.py`, `rpc2.py`;
  schemas in `ws-codex/schema/v2/` (`HooksListResponse.json`, `ConfigBatchWriteParams.json`).
  Update the help text and the Claude counts in `test-hook.sh` (11 -> 13).
- **Tests (in `scripts/test-hook.sh`, all under a temp `BELLHOP_HOME`):**
  - Hook mode: `bellhop-hook codex` sets `agent == "codex"`, no argument still gives `claude`;
    exit 0, silent, on valid and on garbage stdin; spool written and removed on SessionEnd.
  - Install without a codex binary: exit 4 and a "not found" message; 10 events; Interrupt and
    SessionEnd timeouts <= 3; command is the quoted absolute path followed by ` codex`; a seeded
    user hooks.json (a matcher group, a second hook inside one of our events' groups, an
    unrelated event) is preserved exactly; backup is byte-identical; second install changes no
    bytes and adds no backup; uninstall restores the seed content; uninstall when absent is a
    no-op with exit 0; corrupt hooks.json -> exit 5, file untouched; missing hooks.json is
    created; `CODEX_HOME` overrides the location; status before install exits 1.
  - Gated on a real bundled codex existing under the user's `~/.vscode/extensions`. If absent,
    print `SKIP codex trust checks: bundled codex binary not found` and include the skip count in
    the summary line. If present, place an executable wrapper at
    `$BELLHOP_HOME/.vscode/extensions/openai.chatgpt-99.0.0-test/bin/test/codex` that execs the
    real binary under `sandbox-exec -p '(version 1)(allow default)(deny network*)'`, then: status
    exits 2 (installed, untrusted); install exits 0; `config.toml` holds ten `trusted_hash`
    entries; every line of a seeded `config.toml` survives and its backup is byte-identical;
    status exits 0; reinstall changes no bytes in either file and adds no backup; editing our
    entry's timeout makes status exit 2 and reinstall returns it to 0; with a fake process named
    `codex` (a symlink or copy of `/bin/sleep`, `CODEX_HOME` set to the temp home) started before
    hooks.json is touched, status exits 3, and 0 again once it is killed; uninstall then status
    exits 1. If the sandbox wrapper prevents app-server from starting, fall back to a plain
    symlink and say so under DEVIATIONS.
- **Acceptance:** `scripts/test.sh hook` green with the summary line showing zero failures;
  clean release build with zero warnings.
- **Depends on:** WP0.

### Follow-ups and final packages

#### WP7 - Session follow-up: headline titles, meta rule, child timing, shell liveness  (decisions 6, 8)

- **Owns:** `Sources/Bellhop/Session.swift`, `Sources/Bellhop/SessionStore.swift`,
  `Sources/Bellhop/ProcessTree.swift` (new), `Tests/BellhopTests/TitleTests.swift` (update for
  the new order), `Tests/BellhopTests/SessionFollowupTests.swift` (new).
- **Spec:** the "Follow-up" block at the end of 3.5. Do not change the reducer rules WP3 built.
- **Tests:** title order (session title, found title, headline, none) with each step skipped
  when empty; `Headline.make`: strips "please", "Can you", "could you,", keeps a prompt that
  merely contains "please" later, cuts a 200-character prompt at a word boundary at or under 60
  with an ellipsis, leaves a short prompt whole, capitalises, returns `nil` for empty or
  whitespace; lookup is called on SessionStart, UserPromptSubmit, Stop and replay and not on
  tool events; collision suffix for titled and untitled rows. Meta: one row shows its folder;
  three rows in one folder hide it and a fourth elsewhere shows its own; a 2-2 tie shows all;
  `main` and `master` hidden, other branches shown; agent shown only with mixed agents.
  `startedAt` set from the event, preserved across a snapshot with a matching id. Shell
  liveness: probe of `npm run dev`, of `echo "a" && b` (stops at the quote), of a 3-character
  command (`nil`); a shell present in the descendant list stays; absent once stays; absent twice
  goes; a `nil`-probe shell never goes; Codex sessions and pid 0 are skipped; no phase change.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings.
- **Depends on:** WP3.

#### WP8 - Jump and resume off the main thread, Codex app side, title lookup  (P0-4, A: 10, C)

- **Owns:** `Sources/Bellhop/Jumper.swift`, `Sources/Bellhop/Run.swift` (new),
  `Sources/Bellhop/CodexHooks.swift` (new), `Sources/Bellhop/TitleLookup.swift` (new),
  `Tests/BellhopTests/JumperTests.swift` (new), `Tests/BellhopTests/CodexHooksTests.swift` (new),
  `Tests/BellhopTests/TitleLookupTests.swift` (new).
- **Spec:** section 3.7; the app side of 3.6 (`CodexHooks`, `CodexHookState`, using
  `Run.detached`); `TitleLookup.resolve` as described in 3.5 (Claude: `Transcript.lastAITitle`
  on a `.jsonl` path; Codex: `CodexHistory.title(forThread:)`).
- **Tests:** `Run.detached` with `/bin/echo` and `/usr/bin/false` delivers exit code and output
  on completion and returns before the process ends (a `/bin/sleep 1` call returns in well under
  a second); a missing executable completes with a failure code. `resumePlan` for both inputs;
  Claude and Codex Terminal commands quote a cwd containing a space and a single quote; ids with
  characters outside hex and `-` are rejected for both agents; Codex URLs for a cwd with spaces;
  the codex locator picks the numerically newest of three fake extension dirs, ignores a
  non-executable file, returns nil for an empty dir. A source-level check that `Jumper.swift`,
  `CodexHooks.swift` and `Run.swift` contain neither `waitUntilExit` nor `NSAppleScript`. Exit
  code -> state for 0-5 and an unknown code; `menuStatus` and "installed" for every state; the
  cheap pre-check reports `.notInstalled` for a missing file and for a hooks.json without
  `bellhop-hook`. Title lookup: Claude reads the ai-title from a temp transcript; a non-`.jsonl`
  path, a missing file and a `nil` path give `nil`; Codex reads a temp database and gives `nil`
  for an unknown thread.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings.
- **Depends on:** WP2 (and WP4's CLI contract at run time).

#### WP9 - Icon at small sizes  (P2-15)

- **Owns:** `scripts/make-icon.swift`, `Resources/AppIcon.icns`, `docs/icon-preview.png`.
- **Spec:** 16 px and 32 px representations (and their @2x where they are 32 and 64 px wide:
  apply the rule by pixel size, <= 32 px) draw gradient, notch and orange dot only. Larger sizes
  are unchanged.
- **Acceptance:** `swift scripts/make-icon.swift` exits 0 and rewrites both files;
  `iconutil -c iconset Resources/AppIcon.icns -o <scratch>/icon.iconset` lists all sizes; the
  builder views the 16 px and 32 px PNGs and confirms no texture or tiles. No Swift package code
  changes, so no test target applies; say so in the handoff.
- **Depends on:** nothing.

#### WP5 - Controller wiring: keyboard, hot key, Codex menu, deferred jumps  (decisions 5, 6 + C)

- **Owns:** `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/App.swift`,
  `Sources/Bellhop/HotKey.swift` (new), `Tests/BellhopTests/KeyboardTests.swift` (new).
- **Spec:** "Keyboard" in 3.2; the Codex menu in 3.6 using WP8's `CodexHooks`; 3.7's controller
  half (close first, call `Jumper` on the next main-queue turn); `Hooks.run` made non-blocking
  through `Run.detached` with `ui.hooksInstalled` refreshed in the completion. `KeyPolicy` is
  added to `IslandController.swift` or `HotKey.swift`, not to WP1's policy file. In `App.swift`:
  set `store.titleLookup = TitleLookup.resolve` before `store.loadSpool()`, pass the removed id
  to `history.refresh(touched:)`, register the hot key. `hoverOpen` stays registered as `true`
  (decision 3). Do not change what WP1 built in the click, hover, peek or panel paths except to
  add the key flag and the `.hotKey`/`.click` opener handling.
- **Tests:** `KeyPolicy.action` for Esc, Up, Down, Return, digits 1-9, digit 0 and a letter
  (`.none`); `next` moves within bounds, does not wrap at either end, starts at the first row
  from no highlight, and returns `nil` for an empty order; `jumpIndex` beyond the row count is
  ignored. Key eligibility as a pure function of (opener, mode): click and hot key while
  expanded -> true; hover, peek, collapsed -> false. Hot-key toggle: collapsed or peek ->
  expand, expanded -> close.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings.
- **Depends on:** WP1, WP4, WP7, WP8.

#### WP6 - Views: title-first rows, chrome, wings, peek, child line, snapshot  (decisions 6, 7, 8 + C UI)

- **Owns:** `Sources/Bellhop/IslandView.swift`, `Sources/Bellhop/Theme.swift`,
  `Sources/Bellhop/RowText.swift` (new), `Sources/Bellhop/Motion.swift` (may add constants; WP5
  only reads it), `Sources/Bellhop/Snapshot.swift`, `README.md`, `docs/screens/*.png`,
  `Tests/BellhopTests/ViewModelTests.swift` (new),
  `Tests/BellhopTests/PanelGeometryTests.swift` (extend).
- **Spec:** section 3.8, on top of WP1's motion and targets, which stay. Keep every signature in
  the last row of the section 4 table. README: Codex install/status/uninstall and the VS Code
  reload, the 13 Claude events and the need to reinstall hooks, keyboard and the hot key,
  `scripts/test.sh`.
- **Tests:** activity line for each phase and each verb, "Waiting on 2 agents", "Explore asks:";
  first-sentence extraction; option hints text and the 80 pt row; child line: order (agents
  newest first, then shells), cap of three with "+n", 28-character middle truncation, absent
  when empty and in the peek; row heights 58 / 80 / 78 and hints winning over the child line;
  section names and counts without leading zeros; header text for needs-you, working and
  neither. Row freeze: with a frozen snapshot a phase change keeps the row's slot and section, a
  new session appends, a removed one disappears, and releasing re-sorts; `Metrics.contentHeight`
  equals the laid-out height in both states. Wings: dot count capped at four in rank order;
  number and colour for each urgency class; quiet rule true at 16 min and false at 14 min, false
  with any working or needs-you row. Recent: five rows, 20 after show-more, folder and agent
  only when they vary. Geometry invariant still green with the new sizes (peek 480, radii, no
  footer). Snapshot data: a `codex` session, four sessions in one folder with different rendered
  titles, a session with two subagents and one shell, a `codex` history entry; expanded content
  height <= `Metrics.maxList`.
- **Acceptance:** `scripts/test.sh unit` green; clean release build with zero warnings;
  `.build/release/Bellhop --snapshot <scratch dir>` writes every shot non-empty, and the builder
  views collapsed, collapsed-quiet, peek, expanded and empty to confirm: nothing clipped at the
  left or right edge of the peek, title-first rows, meta only where it varies, the child line,
  no wordmark or legend, 44 pt wings clear of the menu titles.
- **Depends on:** WP1, WP2, WP7.

### After the last package

Checker runs section 7. A fresh verifier confirms the claims in section 6 that cannot be
automated. The reviewer gets the diff, this plan and the playbook.

## 6. Test plan

| Path | Positive | Negative | Where |
|---|---|---|---|
| Claude live session | existing 45 tests | malformed, stale, unknown events (existing) | `SessionTests`, `StoreTests` |
| Codex live session | observed payload sequence reduces to the right phases; keyed by session id | missing fields; Codex SessionStart never evicts by pid | `CodexSessionTests` |
| Liveness | dead host drops all its threads; restored Codex expires | live host keeps; Claude restored never expires by idle | `CodexSessionTests` |
| Subagents / shells | start, attribute, stop, snapshot, start times | missing `agent_id`, missing snapshot, foreign `type` entries | `SubagentTests`, `SessionFollowupTests` |
| Shell liveness | present in descendants stays; absent twice goes | absent once stays; short probe never goes; Codex and pid 0 skipped | `SessionFollowupTests` |
| Title rules | order, headline, lookup timing, collision suffix, meta "only when it varies" | empty steps skipped, `nil` lookup, ties show all, unique titles untouched | `TitleTests`, `SessionFollowupTests`, `TitleLookupTests` |
| Transcript reader | head and tail, growing file | empty, cut line, truncated, missing | `TranscriptTests` |
| Claude history | head/tail parse, dir cache, rescan gate | empty, promptless, truncated, garbage | `HistoryTests` |
| Codex history | rows, order, WAL, immutable fallback | archived, missing/corrupt DB, missing column, no writes | `CodexHistoryTests` |
| Click policy (P0) | collapsed always opens; peek body opens; row performs after 0.25 s | header and empty area inert; row inside the ignore window; double-click | `InteractionPolicyTests` |
| Hover policy | dwell 120 ms; re-arm 150 ms; zero-dwell re-entry; top pin | slop exceeded; early re-entry; never left; not eligible | `InteractionPolicyTests` |
| Peek clock | durations, pause/resume, coalesce | resume floor; outside the coalesce window | `InteractionPolicyTests` |
| Frame contains body | every mode incl. attention peek, every notch size, before and after the redesign | - (an invariant: any counter-example fails) | `PanelGeometryTests` |
| Keyboard | Esc, arrows, Return, 1-9, key eligibility, hot-key toggle | no wrap, out-of-range digit, hover-opened never key | `KeyboardTests` |
| Rows and chrome | activity verbs, hints, child line, headers, wings, Recent | absent pieces, caps, quiet rule boundaries | `ViewModelTests` |
| Row freeze | slot and section kept under the pointer; release re-sorts | new and removed sessions while frozen; height agrees with `Metrics` | `ViewModelTests` |
| Hook, Claude | envelope, spool, install (13 events) | garbage stdin, corrupt settings | `scripts/test-hook.sh` |
| Hook, Codex | `codex` argv, install, trust, status 0/3 | no binary (4), untrusted/modified (2), corrupt (5), not installed (1) | `scripts/test-hook.sh` |
| App-side Codex state | each exit code | unknown code, missing file | `CodexHooksTests` |
| Jump / resume | plans, commands, URLs, locator, detached run | bad ids, no binary, missing executable, no blocking calls in source | `JumperTests` |
| Snapshot render | every shot, with Codex row, Codex history, child line, same-folder rows | content never exceeds `maxList` | `ViewModelTests` + snapshot run |
| Live render | manual checklist below | | verifier / Hunter |

Coverage: the builder for each package reports line coverage of the pure files it owns
(`swift test --enable-code-coverage` with the CLT flags from `scripts/test.sh`, then
`llvm-cov report`) if `llvm-cov` is present in the Command Line Tools. architect decided: the
playbook's 85% target applies to the pure-logic files (`InteractionPolicy`, `Motion`, `Session`,
`SessionStore`, `History`, `Transcript`, `CodexHistory`, `CodexHooks`, `TitleLookup`, `RowText`,
`Run`, the pure parts of `Jumper` and `ProcessTree`); AppKit and SwiftUI view code is verified by
snapshot and the manual list.

Manual checklist on a locally built app (no hooks installed into real homes). Items 1-5 are the
P0 check and are run with "Open on Hover" both off and on:

1. Click the notch repeatedly at different speeds: it opens on the first click and stays open on
   every further click; there is no flash.
2. With hover-open on: rest on the notch until it opens, click the header at once and again two
   seconds later: it stays open both times.
3. It closes on a click outside, 300 ms after the pointer leaves, and on Esc when click-opened.
4. With the island collapsed, menu-bar items and windows under the (invisible) panel still take
   clicks, including right next to the wings.
5. A peek is fully visible: nothing is cut off at its left or right edge, shadow included.
6. `motion` log shows <= 16 ms for the first and later opens.
7. Hover-open on: resting opens after about 0.12 s; sweeping across does not open; leaving and
   coming straight back re-opens at once.
8. Click-open, then Up/Down/Return and 1-9 work; after it closes, typing goes to the terminal
   again without clicking it (key was handed back). A hover-opened island takes no keys.
9. Option-Command-B opens and closes the island from any app.
10. Clicking a row: the island closes smoothly while Terminal comes forward; no stall.
11. Double-click a history row: one Terminal action. Resume with Terminal closed leaves one
    window.
12. Right-click and ctrl-click both open the menu; the island collapses 300 ms after the menu
    closes if the pointer is elsewhere.
13. Rows do not move while the pointer is inside; they re-sort when it leaves.
14. Four sessions in one folder show four different titles; a retitled session updates after its
    next prompt or turn end. A background `sleep 60` shell disappears from its row within about
    10 s of ending.
15. VoiceOver or an AX client can press a row (the client needs Accessibility, Bellhop does not).

## 7. Final gates

```
cd /Users/hunter/Projects/bellhop
swift package clean
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! grep -q "warning:" "$SCRATCH/build.log"
scripts/test.sh
.build/release/Bellhop --snapshot "$SCRATCH/snaps-final" && ls -l "$SCRATCH/snaps-final"
```

`$SCRATCH` is the session scratchpad. Nothing from these commands enters the tree.

## 8. Risks and open decisions

| # | Item | Status |
|---|---|---|
| 1 | The first real `codex-install` (and each status check at launch or menu open) starts the bundled codex 0.174 `app-server` against the live `~/.codex` while VS Code's 0.162 app-server (up 42 days) may still be running. A newer binary may migrate shared state under the old one. Recommended order: reload VS Code, then install. | **needs Hunter**: confirm this order, and that status checks may spawn app-server |
| 2 | `vscode://openai.chatgpt/local/<thread-id>` is inferred, not verified. If it is wrong the first URL still focuses the workspace window. | **needs Hunter**: one manual check in VS Code before relying on it |
| 3 | The global hot key Option-Command-B is registered with `RegisterEventHotKey`, which takes the combination away from every other app. Chrome and Safari both use it for bookmarks. The UX report itself asks for the choice to be checked on device. | **needs Hunter**: confirm Option-Command-B or name another combination before WP5 starts |
| 4 | Existing Claude hook installs have 11 events; SubagentStart/SubagentStop arrive only after "Reinstall Claude Code Hooks". The run does not touch `~/.claude`. | **needs Hunter**: reinstall after handoff |
| 5 | `background_tasks` lists only running, backgrounded tasks, and no hook fires when one finishes. A shell that ends mid-turn stays listed until the next `Stop`; one that ends after the turn stays listed until the next turn ends. | architect decided: accept; no polling. Could not be improved from hook data |
| 6 | Not verified: whether a snapshot task `id` equals the hook `agent_id`; the scope of the task registry inside a subagent; the truncation length of `description`/`command`. | architect decided: replace lists wholesale on main `Stop` only, never correlate ids |
| 7 | Codex `SubagentStart`/`SubagentStop` exist in the 0.174 binary, but their payload fields were not verified, and Codex subagents may be separate threads with their own session ids (they would then show as their own rows and history entries). | architect decided: register the events, reducer ignores payloads without `agent_id`; revisit with real payloads |
| 8 | Shell "done" state from the brief is not derivable (see 5, 6). | architect decided: list running shells only |
| 9 | Child items are one line per row with at most three items; there is no way to see the rest. | lead decided (decision 8) |
| 10 | A global `mouseMoved` monitor runs for the life of the app (it is what makes the fixed panel click-through). It fires on every pointer move system-wide. | architect decided: the handler is a rect test and an early return; no permission is needed for mouse events; report CPU if it shows in Activity Monitor |
| 11 | Restored-idle expiry is Codex-only; idle Codex threads on a live host are removed only by SessionEnd or host death. If the VS Code extension does not unsubscribe closed threads, "your turn" rows can accumulate. | architect decided per the brief; revisit with real use |
| 12 | The fixed panel sits above the menu bar across about 664 pt. If `ignoresMouseEvents` is ever left false, menu items beside the notch stop taking clicks. | architect decided: one function sets it from the hit region on every pointer sample and every mode change; manual item 4 |
| 13 | Warm-up may not remove all first-open cost. | architect decided: measure; resident content is the fallback and needs an architect pass |
| 14 | Directory-mtime skipping can show stale titles for sessions Bellhop does not track. | architect decided: bounded, self-heals on restart or directory change |
| 15 | A read-only SQLite connection to a WAL database may create a `-shm` sidecar next to it. | architect decided: SQLite's own sidecar, no statement of ours writes; immutable mode is used when no `-wal` exists and open fails |
| 16 | `state_5.sqlite` and the `threads` columns are tied to the current codex version. | architect decided: any query failure yields an empty Codex history, never an error |
| 17 | `codex app-server` may make its own network requests at startup. | architect decided: tests run it under a deny-network sandbox; the real install runs the same binary VS Code already runs |
| 18 | Stale-host detection reads other processes' environments via `KERN_PROCARGS2`; unreadable processes are treated as not stale. | architect decided |
| 19 | Uninstall leaves `hooks.state` trust entries in `config.toml`. | architect decided: hash-bound and inert |
| 20 | Handing key back after a click-opened island closes (`orderOut` + `orderFrontRegardless`) is unverified, as is accessibility pressing on this panel. | architect decided: manual items 8 and 15; if key does not return, fall back to re-activating the app that was frontmost at open |
| 21 | `Bellhop` exits when another instance is running, so builders may be unable to measure timing. | architect decided: report under COULD NOT RUN; Hunter or the lead measures |
| 22 | The field reports ("no longer opens", "screen flashes", "popups cut off left and right") are diagnosed as the header-toggle race and a window frame lagging the peek. | architect decided: the click model removes the first, the fixed panel and the geometry test remove the second; manual items 1-5 confirm |
| 23 | Hover-open default. | lead decided: on (decision 3); Hunter's local `hoverOpen = false` is left alone, so Hunter will not see hover-open until it is switched on in the menu |
| 24 | Shell liveness matches a shell to a descendant process by a prefix of its command text. How Claude Code wraps background commands is not verified; a mismatch would drop running shells after 8 s. | architect decided: the WP7 builder verifies the wrapping on its own session first and stops if the text is not in argv; short or quote-leading commands are never dropped |
| 25 | `session_title` outranks the transcript's `ai-title` (the earlier requirement); the UX report names only the ai-title. If Claude sends a generated title at start, a row can show an older title. | architect decided: keep the stated order; swap the first two steps if stale titles show in use |
| 26 | The title lookup reads a path supplied by the hook payload on the main thread at turn end. | architect decided: tail-only read, `.jsonl` paths only, same cost class as the existing branch read |
| 27 | AppleScript now runs through `/usr/bin/osascript` as a child process. The Automation prompt should still name Bellhop as the responsible app, but an existing grant made for in-process AppleScript may be asked again. | architect decided: required by decision 6; one re-prompt at most |
| 28 | A click-opened island holds key while open, so typing goes nowhere until it closes (the comment in `IslandPanel` says it never takes focus). | lead decided (decision 5); unhandled keys are swallowed silently, and leaving the island returns key within 300 ms |
| 29 | The quiet rule hides the wings while sessions are still waiting on Hunter (older than 15 min). | lead decided (decision 7); a click on the bare notch still opens |
| 30 | With a single live row, or a 2-2 split, there is no "folder most rows share", so every row shows its folder. | architect decided: a folder is hidden only when at least two rows share it and it has strictly the most rows |
| 31 | The row click guard also applies for 250 ms after a peek appears. | architect decided: the report says "after any open"; a peek popping under the pointer is the case it protects |
| 32 | WP1 edits `IslandView.swift` mechanically and WP6 then redesigns it; WP6 changes sizes the controller relies on. | architect decided: sequenced ownership, the section 4 signature list, and the geometry test that both packages must keep green |
| 33 | The UX files in the scratchpad can vanish. | architect decided: section 3 restates the full spec; the prototype is a convenience only |
| 34 | Sound is unchanged here; `Chime` still plays for done as well as needs-you. | lead decided (decision 9): see `docs/plans/bellhop-sound-settings.md` |
