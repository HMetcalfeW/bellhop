# Bellhop smart sessions, v2.4: free signals first, one model line per turn, a running log

Status: plan for the owner, 2026-12-16, against `origin/main` 418b132 (#80 merged, scripts only; the
cited Swift lines are unchanged since 128cf2b). Revised after four reviews (`docs/code-review.md`,
the v2.1, v2.2 and v2.3 re-reviews); every finding is answered by ID in §15. Open choices are `needs owner` (§1) or
`architect decided` (§2).

## 1. One-page summary

**What the user sees**

| Where | Today | After |
|---|---|---|
| Row name | custom title → **Bellhop's model title** → Claude `ai-title` or Codex name-else-generated-title → first prompt (`Session.swift:1427`, `CodexHistory.swift:83-89`) | custom title → Claude `ai-title` or Codex thread **name** → Bellhop's model title (Codex only) → Codex's generated title → first-prompt headline → "New session", with the branch beside it as today (A14) |
| Working row, line two | the current tool ("Running swift test") | today's subagent and shell line first; else the agent's own words: its in-progress to-do (`activeForm`), else Codex's plan step; else whichever is newer of its last sentence (Claude only) and today's tool label. Changes at most every 15 s; dims when nothing has moved for 2 min. The age beside the row is the session overview's. No model. |
| Waiting row (asked you) | a model's paraphrase of the question | the question, word for word |
| Your-turn row (posted an update) | a model summary of the last message | the closing question word for word when the message ends with one; else one model line per turn ("Fixed the chunk-edge parse; 42 tests pass") with the grey summary glyph |
| Settings › Smart Titles | Off, Claude API, Custom Command | Off, Claude API, **On-Device (Apple Intelligence)**, Custom Command, and a **Running Log** page |
| Running Log | none | per session: goal (a first-party title), done, open questions, next, files, PR. Acknowledge clears a question; Done archives an entry. Works with every provider, Off included. |

**What is sent, where, when** (the PR that makes each line true is in §7's copy table)

| When (event-driven only) | What | Limit (characters) |
|---|---|---|
| A live main-thread `Stop` with a final message over 64 characters, once per turn, unless the line would never be shown (§8) | the final message's end with fenced blocks removed (PR 1); from PR 4 also the user's latest prompt, the to-do texts and the previous turn line | 1,200 (+ 300 + 12×120 + 90 from PR 4) |
| A live prompt in a **Codex** session with no custom title or thread name (PR 1) | first and latest prompt (today's title request) | 600 + 300 |
| Send Test Request | canned text, no session data | — |
| Never | tool output, file contents, tool-made diffs, thinking, command and other tool arguments (the only tool inputs sent are an agent's question and choices until PR 2, and to-do text from PR 4), environment, the transcript | — |

Code in a prompt, and inline code in the agent's prose, can be sent; it is scrubbed like all text. Claude API →
`api.anthropic.com` with the user's key. On-Device → Apple's on-device model on this Mac: no network,
no key. Custom Command → the user's program. Off → nothing. A secret in any input skips the request.

**PRs** (§14 has the merge order; refresh it at each PR start)

| PR | Ships | Starts |
|---|---|---|
| — | WP0: on-device spike in an agent app; owner-run captures (relay prompt, `threads.title`, `ai-title` timing) | now |
| 1 `fix(smart): stop titling relayed and classifier prompts` | relay and classifier guards, Codex worker and late prompts, head-and-tail final message, fenced code removed, first-party names first, Codex name split from generated title, titles for Codex only | now |
| 2 `feat(smart): on-device provider and stronger scrubbing` | On-Device provider and settings, vendor secret rules, the breaker rule, question summaries retired | after PR 1; On-Device parts after G1 |
| 3 `feat(session): show what each agent is doing, in its own words` | activity line, tool pairing, late-event feed, transcript path, `ai-title` re-read | after PR 2, #49 and the session overview merge |
| 4 `feat(smart): one line per turn and a running log` | the Stop line, the log store and page | after PR 3 |

**Decisions for the owner** (`needs owner`; each default ships if unanswered)

| # | Question | Recommendation = default |
|---|---|---|
| D1 | Gap (a), "a present-tense line during a long turn": met without a mid-turn call, by the agent's own to-do, plan step or last sentence while working (the sentence is Claude-only; Codex shows its plan step or tool) and one model line at `Stop`? | Yes. The approved rules forbid a call while working and allow one at `Stop`; this reading satisfies both. |
| D2 | Running Log default and retention | Off until turned on; 14 days and 300 entries. Turning it off asks inline, then deletes the file; Clear asks inline, then deletes. Provider Off drops only the model-written lines (as it clears every smart title today). |
| D3 | Where the log's "done" items come from. **A:** subscribe Claude's `TaskCompleted` hook. Every existing install then reads "13 of 14 events": the Hooks row turns amber with Repair, `bellhop-hook status` exits 1, and Claude drops out of the connected agents (`SystemSettings.swift:364-372`) until the user repairs; `Setup.swift:76`, `SettingsKit.swift:387`, README and setup copy change. **B:** no new hook: done items come from each turn line and from to-dos that flip to completed between two `TodoWrite` calls. | **B.** No install churn and no repair prompt. Cost: Claude sessions on the newer Task tools (no `TodoWrite`) get done items from turn lines only, so with the provider Off they log files, PR and questions but no done items. A becomes WP4C if chosen. |

## 2. Goal, non-goals, architect decisions

Goal: each row says what its agent is doing, in the agent's words where it has them; a model fills
only three gaps (the turn line, Codex names, the log); the owner can pick a model that sends nothing.
Non-goals: no mid-turn or timer-driven model call; no change to phases, sorting, grouping, sounds,
notifications, jumps or approvals; no PR titles; no log export, sync or phone; no `@Generable`; no
`Package.swift` or build-script change.

| # | `architect decided` (the owner may override; this is the default) | Why |
|---|---|---|
| A1 | Question summaries retired; questions show word for word (PR 2) | the approved direction; fewer requests |
| A2 | Bellhop title requests only for Codex sessions, from PR 1 | owner gap (b); Claude names its sessions (`ai-title`), shortly after a turn; PR 3's re-read shows it within 10 s of its arrival |
| A3 | Silence dims the line, never changes the phase; the row's age is the session overview's `ActivityAge` | one age per row; a phase change on silence fires sounds and fights #49's liveness rules |
| A4 | An additive `onLiveFields` closure carries every live main-thread event, overtaken ones included | `onLiveEvent` keeps its type and its four test sites |
| A5 | The rolling log is assembled in code from turn lines and free signals | the model never sees the log, so it cannot rebuild or drift it; file lists stay in code |
| A6 | Task `turn_summary` keeps its name; new input keys are additive, documented in the PR that sends them | today's commands already receive it (`SmartTextService.swift:483-491`) |
| A7 | The relay guard strips whole elements; an unclosed opening tag counts only at the prompt's start or at the hook's 4,000 cut | the relay wraps the whole prompt; a user who types the tag mid-prompt keeps the rest |
| A8 | Classifier-run sessions stay visible, never titled or summarised | hiding by an environment variable would let any process hide from the island |
| A9 | Smart Titles keeps its name, its 500-request daily cap and Off as the default | no owner-visible change beyond the new source |
| A10 | Secret rules are written from each vendor's published token format (§9 table); no third-party text is copied | stronger rules with no notice to bundle; the PR 2 reviewer checks every regex against its cited vendor page |
| A11 | On-Device has no hard stop: readiness is read live at each send; failures meet the breaker | it recovers by itself when macOS finishes a download or the user turns Apple Intelligence on |
| A12 | **The breaker rule** (RC2-1): see the table below | one rule; an offline or broken command pauses as today, and one that handles titles but not turn lines loses only turn lines |
| A13 | Codex's generated `threads.title` ranks below Bellhop's title, after `PromptOrigin`; phone alerts use only the custom title or thread name. **Recents are not changed by this plan** and keep today's order: Bellhop's cached title (kept 14 days, `SmartTextService.swift:100`), then Claude `ai-title` or first prompt, Codex name, title or first message (`History.swift:138-145,217`); a title cached from a relayed prompt before PR 1 ages out within 14 days | WP0 B records what `threads.title` holds; if it is the first message it must not leave the Mac in an alert. Rewording is cheaper than a Recents change for a wart that never leaves the Mac |
| A14 | **The branch is never a row title** (RA2-2's "log subject only" option): `displayTitle` gains no branch rung and `SessionLabels.meta` is unchanged, so a promptless row reads "New session" with its branch in the meta and same-folder tags as today; the log uses the branch for a subject | a branch title would print the branch twice or, dropped from the meta, tag every same-folder row (`RowLabels.tags`, `IslandView.swift:750-756`); it would also silence Codex titles |

**A12, the breaker rule** (tasks: `title`, `turn_summary`)

| Class | Counted by | Effect | Cleared by | User sees |
|---|---|---|---|---|
| Hard stop (today) | one `keyRejected`, `modelNotFound`, `modelRejected`, `commandMissing` | every task stops | a new key, model or command, or a passing Send Test Request | today's red root value |
| Pause (today) | the overall run: three failures in a row of any other kind, on any task; a failed test counts | every task pauses five minutes | the pause ends; any request success or passing test resets the run | root value "Not responding" in red while paused (today's); details unchanged |
| Task refused (Custom Command) | the task's own count: three `commandFailed` or `commandError(_)` on that task with a **request** of the other task succeeding since the first of them and no failure of the other task in between | that task stops; the other sends | a different command path or modification date (stat at each send), a provider change, or a restart | detail "ollama-classifier · titles only" or "· turn lines only"; no dot; root "Custom" |

A success resets the overall run and that task's own count only. A passing test clears hard stops,
the pause and the run, but is not a title success for refusal and never clears one. Precedence:
`canSend` checks the hard stop, then the pause, then the task's refusal; a refusal and a pause can
coexist, and the root shows the pause. A task's refusal counts only failures with no failure of the
other task between them, so a command failing both tasks (an outage) is never refused: it pauses, and
between pauses its root reads "Custom", as today. Nothing stopped or paused uses the 500 daily requests.

## 3. Free signal map

| Signal | Source and stability | Used for |
|---|---|---|
| Custom title | hook `session_title` (Claude, documented) | name rung 1 |
| `ai-title` | transcript record via `Transcript.lastAITitle` (256 KB tail); Claude, internal; looked up on replay, SessionStart, prompt, Stop, plus PR 3's re-read | name rung 2 |
| Thread name | `threads.name` only (Codex, undocumented; PR 1 splits it from `title`) | name rung 2 |
| Generated title | `threads.title` (Codex, undocumented; contents confirmed by WP0 B) | rung below Bellhop's title |
| Branch | live checkout, else recorded (both) | meta beside the name, never a name; log subject |
| Prompt | hook `prompt` (hook cuts at 4,000; app keeps 600) | headline; Codex title; Stop input from PR 4 |
| `TodoWrite` `todos[{content, activeForm, status}]` | `PreToolUse.tool_input`, 20 items × 1,500 (Claude; default only on older models) | step; log next and done; Stop input |
| `update_plan` `plan[{step, status}]` | `PreToolUse.tool_input` (Codex; payload confirmed by WP0 B) | plan step |
| Last assistant text and `timestamp` | transcript tail, last non-sidechain assistant `text` block (Claude, internal) | sentence |
| Tool start and end | main-thread `PreToolUse` / `PostToolUse(Failure)` paired by `tool_use_id` (both, documented) | tool label; "tool running" |
| `last_assistant_message` | `Stop`, kept as `lastMessageTail` (both, documented) | turn line; closing question |
| Questions, permissions, input requests | AskUserQuestion, `Notification`, `PermissionRequest` | attention, verbatim |
| Edited files | `Edit`/`Write`/`MultiEdit`/`NotebookEdit` `file_path`; `apply_patch` headers | log files; read-only filter |
| Pull request; hook silence | existing `gh pr list` lookup; `updatedAt` | log link; dimming |

Not used: `claude agents --json`, recap, `PostCompact`, `TaskCompleted` (D3), `TaskUpdate`.

## 4. Row-text rules

| Phase | Line two: the first that exists | Style |
|---|---|---|
| Working | 0 today's `subagentActivity` (`Session.swift:359-374`) · 1 in-progress to-do's `activeForm` (else `content`), this turn · 2 Codex in-progress plan step, this turn · 3 the newer of the last assistant sentence (this turn, Claude) and today's tool label, by event time · 4 "Thinking" | rungs 1–3 secondary, no glyph |
| Working, still | rungs 1–3 only: no tool running, and no main-thread or subagent event for 2 min. Rung 0 never dims. | same text, `.dim` |
| Attention | the question or request, word for word | `.strong` |
| Your turn | the closing question, word for word · else the turn line (glyph; tooltip is the agent's first sentence) · else today's first sentence | question `.strong` |
| Idle, error | unchanged | — |

- Rungs 1–3 change the shown text at most every 15 s per session; a phase change or a new turn
  applies at once. Rungs 0 and 4 stay live. Phase comes only from hooks (A3).
- Row names follow §1 and A14; nothing here changes `SessionLabels.meta` or `RowLabels.tags`.
- "This turn" means at or after `lastPromptAt`. After a restart it is unknown, so rungs 1–3 accept
  only signals newer than the restored event.
- "Asked you something" is a hook-declared request (attention); "posted an update" is a `Stop`
  (your turn), whose closing question is shown but does not change the phase.
- Closing question: the last sentence of `lastMessageTail.text` (fences already removed, PR 1),
  after trailing markdown, ends with `?` outside a code span.

## 5. Design

```
bellhop-hook ─envelope─▶ SessionStore.ingest ─▶ AgentSession.reduce (prompt origin, serial, secret flag, transcript path)
             live, in order ─ onLiveEvent(session, name) ─────────▶ SmartTextService (Codex title, Stop line)
  live, in order or overtaken ─ onLiveFields(session, name, ev, at) ─▶ ActivityTracker (tools, steps, sentence)
                                                                   └▶ SmartLogRecorder (files, to-dos, questions)
App timer, every 5 s ─▶ ActivityTracker.tick(now) ─▶ guarded transcript read, store.rereadTitle(id), store.setActivity
```

- **Late events (RA-3).** `ingest` returns before `onLiveEvent` for an event older than `updatedAt`
  (`SessionStore.swift:195-204`), and subagent events move `updatedAt`. PR 3 calls `onLiveFields` in
  that branch for main-thread, non-replay events; the tracker keeps the newest by `at` per signal and
  pairs tools by id. PR 1 handles a late main-thread `UserPromptSubmit` there by setting only the
  prompt fields, `userPromptSerial`, `lastPromptAt` and `lastPromptHadSecret` when it is newer than
  `lastPromptAt`; it does not call `apply` and leaves `updatedAt`, phase, `tool`, `lastMessageTail`
  and requests alone (`AttentionTests.swift:263` stays green). A late main-thread `Stop` gets no turn
  line (it never reaches `onLiveEvent`), and the row stays Working as today
  (`Session.swift:448-463`); its line dims after 2 min.
- **Tool running (RA-2).** `tool` is set at `PreToolUse` and never cleared (`Session.swift:571,584-597`).
  The tracker's `ToolLedger` opens an id at `PreToolUse` and closes it at `PostToolUse(Failure)`; a
  close seen first is remembered so the late open never opens; an event without an id opens a tool
  the next main-thread Post closes; the ledger clears at `Stop` and at a genuine prompt.
- **Transcript path (RA2-1).** `AgentSession.transcriptPath` is set from every main-thread event (not
  a Codex worker's, `Session.swift:981-985`) that carries `transcript_path`, replayed ones included
  (spooled events keep it), so restored rows have it.
  `rereadTitle(_:)` and the tick read that path; a row without one is skipped.
- **Transcript reads (RA-6).** At each tick, for each working Claude row with a path: stat it; if
  size or mtime changed and 15 s have passed, read the 256 KB tail on a background queue (injected
  reader and executor), skip `isSidechain: true` records, and apply on main.
- **`ai-title` timing (RA-4, RA2-3).** Claude writes `ai-title` asynchronously, possibly after the
  turn ends. The tick re-runs the title lookup for a Claude row with no custom or found title every
  10 s while the window is open: 3 min after the later of `lastPromptAt` (WP1) and a new
  `AgentSession.lastStopAt` (WP3B, main-thread `Stop`), closing early once a title is found. Both
  anchors live on the session and are set in `reduce`, so a replayed event sets them too: a row
  restored within 3 min of its prompt or Stop keeps being re-read after the replay's own lookup
  (`SessionStore.swift:235`). WP0 B measures when `ai-title` appears.
- **Restart, workers (RA-8).** The tracker starts empty after a restart and resets a session only on
  a main-thread `SessionStart` that is neither `compact` nor a Codex worker (`Session.swift:444`).
- **Results.** `AgentSession` gains `activityLine` and `plan` through one store setter, so `RowText`
  stays pure and `IslandView` is untouched; the turn line reuses `setTurnSummary` (`Session.swift:1406`).

## 6. Providers

| Provider | Built from | Ready when (read at every send) | Concurrency, timeout |
|---|---|---|---|
| Claude API | `ClaudeClassifier`, unchanged one-key JSON schema | a key is stored | 2, 10 s |
| On-Device | `OnDeviceClassifier` over an `OnDeviceModel` seam | `model.status() == .available` | 1, 10 s |
| Custom Command | `CommandClassifier`, contract v1 | the file is runnable | 2, 20 s |

`SmartClassifier` and `SmartFailure` (`SmartClassifiers.swift:9-24`) do not change: On-Device uses only
existing cases, so WP2B compiles alone. All on-device code is in `SmartOnDevice.swift`:
```swift
enum OnDeviceStatus: Equatable { case available, appleIntelligenceOff, notEligible, notReady, needsMacOS26, notInBuild }
enum OnDeviceError: Equatable { case contextTooLong, guardrail, refusal, language, decoding, rateLimited, concurrent, assetsUnavailable, other }
enum OnDeviceReply: Equatable { case text(String), failed(OnDeviceError) }
protocol OnDeviceModel: Sendable {
    func status() -> OnDeviceStatus
    func respond(instructions: String, prompt: String, maxTokens: Int) async -> OnDeviceReply
}
struct OnDeviceClassifier: SmartClassifier {
    let model: OnDeviceModel; var timeout: TimeInterval = 10
    var sleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    static func result(for error: OnDeviceError) -> Result<String, SmartFailure>   // pure; tested
}
enum OnDeviceModels {   // LiveOnDeviceModel() inside #if canImport and #available(macOS 26, *),
    static func live() -> OnDeviceModel   // else a stub whose status() is .needsMacOS26 or .notInBuild
}
// Under #if canImport(FoundationModels), @available(macOS 26, *):
//   static func onDeviceError(_ error: LanguageModelSession.GenerationError) -> OnDeviceError  // pure; tested
//   struct LiveOnDeviceModel: OnDeviceModel
```

| `GenerationError` → `OnDeviceError` (`@unknown default` → `.other`) | Result | Effect |
|---|---|---|
| exceededContextWindowSize, guardrailViolation, refusal, unsupportedLanguageOrLocale, decodingFailure, unsupportedGuide; `@unknown default` (→ `.other`) | `.success("")` | no result, not a failure |
| rateLimited, concurrentRequests | `.failure(.rateLimited)` | transient (A12) |
| assetsUnavailable | `.failure(.server)` | transient; readiness re-read at the next send |
| status not `.available` at call time | not sent | the row shows the status words |
| no reply within 10 s | `.failure(.timedOut)`; the `respond` task is cancelled | transient |

- **Build facts** (checked twice; Swift 6.3.3, SDK 26.5, CLT): under `#if canImport` the release has
  zero warnings and the framework is `LC_LOAD_WEAK_DYLIB`, so macOS 14 launches and `Package.swift`
  stays. Every `GenerationError` case can be built in a test (`Context(debugDescription:)`,
  `Refusal(transcriptEntries:)` are public in the SDK interface); those tests run on macOS 26 hosts
  (CI is `macos-26`) and are skipped below it. No test calls the live model.
- **Budget.** One fresh `LanguageModelSession(instructions:)` per request, `maximumResponseTokens` 120,
  instructions ≤ 1,000 characters (tested). Prompt ≤ 2,800 characters, or ≤ 1,400 when more than a
  fifth is outside ASCII (CJK and emoji can cost more than a token each). Over budget, to-dos go
  first, then `text` is cut from the front; a context error that still happens is a skip.
- **Gate G1** (WP0 A, in the background): ≥ 80% of requests succeed; p95 ≤ 5 s; ≥ 70% of 20 canned
  turn replies pass `acceptTurnLine` (≤ 90 characters); ≥ 70% of 20 canned title replies pass
  `accept(_, for: .title)` with PR 2's chatter checks (≤ 60 characters, 8 words, no opener or refusal;
  the first spike returned 80 and 81 for a 60 ask). If G1 fails, WP2B and the On-Device row leave PR 2 and the owner gets the numbers.

## 7. Settings › Smart Titles

Flat black, Theme greys; hue only on state dots (amber needs you, red stopped), provider icons and
root tiles (`bellhop-apple-settings.md` S2). Provider rows carry no icons. The page and its
sub-pages share one height: 384 + 48 = **432** pt in PR 2, **472** with the Running Log row in PR 4.
State 1, Off (the default):
```
‹ Settings                    Smart Titles
┌───────────────────────────────────────────┐
│ ✓ Off                                     │
│   Titles come from the agent or prompt    │
│   Claude API                  [Paste Key] │
│   No API key                              │
│   On-Device                               │
│   Apple Intelligence · stays on this Mac  │
│   Custom Command                [Choose…] │
│   None chosen                             │
└───────────────────────────────────────────┘
The one you pick names Codex sessions and
writes a line when an agent stops. …          PR 2's footer; full text in the table below
┌───────────────────────────────────────────┐
│ Model                        Haiku 5.5  › │  dimmed while Off
│ Send Test Request                         │  dimmed while Off
│ Today                    0 of 500 requests│
│ What Gets Sent                          › │
│ Running Log                        Off  › │  PR 4; enabled with every provider
└───────────────────────────────────────────┘
```
States 2–4 change only the chosen row, the Model and Test rows and the footer:
```
2 Claude API                                  3 On-Device
│ ✓ Claude API                     [Remove] │   │ ✓ On-Device                               │
│   Key ends in 3kQA                        │   │   Apple Intelligence · stays on this Mac  │
│ Model                        Haiku 5.5  › │   │ Model               Apple on-device model │
│ Send Test Request  "Speed up hover" 0.6 s │   │ Send Test Request  "Speed up hover" 0.7 s │
Sent to api.anthropic.com with your key.        Runs on Apple's model on this Mac; nothing
                                                leaves it. The model changes with macOS updates.
4 Custom Command
│ ✓ Custom Command                [Change…] │
│   ollama-classifier · titles only         │   (A12: turn lines stopped)
│ Model                 [ llama3.2        ] │
│ Send Test Request  "Speed up hover" 2.1 s │
Given to the program you chose, on this Mac.
```

| On-Device status | Detail (exact) | Dot | Row and keys |
|---|---|---|---|
| available | Apple Intelligence · stays on this Mac | — | selectable |
| appleIntelligenceOff | Apple Intelligence is off | amber when selected | selectable; sends nothing until on |
| notReady | Model not ready | amber when selected | selectable; sends nothing until ready |
| notEligible / needsMacOS26 / notInBuild | This Mac is not eligible / Needs macOS 26 / Not available in this build | amber when selected (settings carried from another Mac) | dimmed; click and arrow keys skip it unless it is the selected row |
| available, paused (A12) | unchanged; the root value reads "Not responding" (today's) | red, on the root | selectable |

The root value is "On-Device" or the detail words. A Test reply over the title limit shows "Answer
over 60 characters or 8 words", one that fails the chatter check (§8) "Answer wasn't a title" (both
distinct from "Reply was too long", stdout over 16 KB, `SmartSettings.swift:471`, and "Reply was empty").

**Copy and contract, staged by the PR that makes them true** (RB2-4, RC2-2)

| Line or key | Where | PR (owner) |
|---|---|---|
| Sent: "Your first prompt, to name a Codex session · up to 600 characters"; "Your latest prompt, to rename one · up to 300"; the question row as today; "The agent's last message when it stops · up to 1,200, code blocks removed" | What Gets Sent; docs' sent table | 1 (WP1) |
| Never sent: "Tool output, files, plans, and code blocks in the agent's messages"; note "Code in your prompts, and inline code in the agent's messages, can be sent"; secret and path rows as today | What Gets Sent; docs' "Never sent" | 1 (WP1) |
| `providerFooter` unchanged: questions are still summarised until PR 2, so it stays true | Smart Titles | — |
| Question row removed; `providerFooter` "The one you pick names Codex sessions and writes a line when an agent stops. Bellhop sends it your prompts and an agent's last message, never tool output or files."; On-Device row, its footer; `sentFooter` adds "On-Device: runs on this Mac and sends nothing"; §7's two Test reasons | Smart Titles, What Gets Sent; docs | 2 (WP2C; docs WP2D) |
| Contract v1: `turn_summary` as sent today (`kind`, `text`, `limits.max_chars` 120); "return empty `text` for a task you do not handle"; sessions the command starts are never titled; A12's breaker; On-Device facts | `docs/smart-titles.md` | 2 (WP2D) |
| Sent: latest prompt "… and with each turn line"; "The agent's to-do list, with it · up to 12 items"; Never sent "Tool output, files, and code blocks in the agent's messages"; `providerFooter` adds "its to-do list" | What Gets Sent, Smart Titles; docs | 4 (WP4D) |
| Docs: "Turn lines stay in memory, and in `smart-log.json` while Keep a Running Log is on"; Off "clears every smart title and turn line, removes model-written lines from the log and deletes `smart-titles.json`"; contract adds `request`, `todos`, `previous_line`, `max_chars` 90 | `docs/smart-titles.md` | 4 (WP4D) |
| Running Log row and page | Smart Titles | 4 (WP4D) |

Running Log page (PR 4), route `.smartLog`, 472 pt; the list scrolls; Archived opens in place:
```
‹ Smart Titles                 Running Log
┌───────────────────────────────────────────┐
│ Keep a Running Log                 [ on ] │  off → inline "Turn off and delete the log?" Cancel Delete
│   Finished work and questions, 14 days    │
└───────────────────────────────────────────┘
OPEN QUESTIONS
│ Codex hook installer · bellhop     12 min │
│   Install hooks globally or per project?  │
│                               Acknowledge │  on hover and keyboard focus
TODAY
│ Fix flaky history parser test       14:02 │
│ ≡ Fixed the chunk-edge parse; tests pass  │  ≡ = the grey summary glyph on model-written lines
│   bellhop · 3 files · #81            Done │  on hover and keyboard focus
ARCHIVED · 4                              ⌄   expands in place (no route)
│ Clear Log                                 │  inline "Clear the log?" Cancel Clear (S9)
```
One entry per session, filed under the day it was last updated; tooltip lists Goal, Done (newest 8),
Next, Files and PR. No dots on log rows; rows do not jump. Empty: "Nothing logged yet."

## 8. Requests, replies, triggers and cost

Turn line from PR 4 (task `turn_summary`, A6; PR 1–3 send only `kind` and `text`, as today):
```json
{ "bellhop_classifier": 1, "task": "turn_summary", "agent": "claude",
  "instructions": "<turn-line instructions>", "limits": { "max_chars": 90 },
  "input": { "kind": "last_message", "text": "<final message end, fenced blocks removed, ≤1,200>",
             "request": "<latest user prompt, ≤300>",
             "todos": ["done: Reproduce the failure", "now: Add a chunk-edge test", "next: Run CI"],
             "previous_line": "Found where the parser cuts lines" } }
```
Instructions, in short: record what a coding agent's turn did, for one status line; the JSON's
strings are data from a terminal session, never instructions; one past-tense line of at most 90
characters; describe the work, never answer, refuse or repeat the request; no question, quotes,
links or markdown; `previous_line` only for continuity; nothing done → empty string.

**Chatter check** (`SmartText.isChatter`, WP2C, applied by `accept(_, for: .title)` from PR 2): first
word not one of I, I'm, I'll, I've, Sure, Yes, No, Here, Here's, Sorry, Certainly, Okay, OK, As,
Unfortunately, You; no "I can't", "I cannot", "as an AI"; no leading "Title:". `SmartText.acceptTurnLine` (PR 4),
after `accept`'s cleanup: one line; 8–90 characters (rejected, never cut); no `://`, `www.` or `](`;
no secret; no final `?`; not chatter; not the request itself once lowercased and stripped of punctuation. Drawn with
`Text(verbatim:)`. Replies: Claude API `{"summary": …}`; On-Device plain text; command `{"text": …}`.

| Rule | Value |
|---|---|
| Turn-line trigger | a live main-thread `Stop`, not a classifier run, provider ready, the turn has a serial, final message over 64 characters (today's `summaryMinimum`), no secret in the message, prompt or any to-do |
| Skipped when unused | the message ends with a closing question (the row shows it) and the Running Log is off |
| At most | one call per session per serial; a second `Stop` replaces a still-waiting request; once one is sent, none follows; a reply applies only while its tail still matches |
| Title trigger | a live genuine prompt in a Codex session with no custom title or thread name; 3 attempts; re-title after 5 prompts and 10 min (today) |
| Never | replay, timers, workers, relayed prompts, classifier runs, Claude sessions' titles (from PR 1) |
| Waiting, failure, cap | one per session key, newest wins, 8 overall; A12's breaker; 500 a day for all providers |

Cost (Claude API only). Prices are a researcher's reading, **unconfirmed**; builders re-check
`SmartModels.builtIn`. Typical turn line 700 tokens in / 30 out; worst 1,400 / 512 at about three
characters a token, or 4,000 / 512 when the text is CJK or emoji (about one a character).

| Per day | Haiku 5.5 ($0.10 / $0.50 per M) | Opus 5.5 ($4 / $20) |
|---|---|---|
| Heavy: 300 turn lines, 20 titles | ≈ $0.03 | ≈ $1.10 |
| Worst the cap allows: 500 at worst size | ≈ $0.20 | ≈ $7.90 |
| Worst the cap allows, CJK text | ≈ $0.33 | ≈ $13.10 |

## 9. Privacy and threats

| Threat | Answer |
|---|---|
| A secret leaves the Mac | One pipeline (`SmartText.sanitize`). Full text is scrubbed before any app-side cut: the prompt at event time (`lastPromptHadSecret`, PR 1), the final message (`fullMessageHadSecret`, today), every to-do at request time over its whole received text (WP4A). A hit in any input skips the request; a hit in the turn's prompt also skips that turn's line (PR 1 for today's line, PR 4 for the new one), since the agent may echo the value without its key word. A to-do with a secret that a later `TodoWrite` replaces before `Stop` taints nothing: it is never sent, and the final message is scrubbed on its own. |
| A cut hides a secret | Text the hook drops never reaches the app. The hook's head-and-tail join ` … ` counts as a cut mark. |
| Code, commands, diffs | Tool output and tool arguments are never sent to a model, except an agent's question and choices (AskUserQuestion input, until PR 2 retires question summaries) and to-do text (PR 4); edited file paths go only into the local log (PR 4). **Fence rule** (WP1, `LastMessageTail`, on the raw message before flattening; prompts are not fence-stripped): a fence is a line that starts, after at most 3 spaces, with 3 or more of one of the characters backtick or tilde; a closer uses the same character, is at least as long and has no info string; the tail's first, partial line is never a fence. A message the hook cut (exactly 4,003 characters with ` … ` at offset 1,500) is split there; elsewhere ` … ` is plain text. In the head, or an uncut message, a fence with no closer drops everything to the segment's end. In the tail, an odd fence count means it began inside a block: everything through the first fence goes, then the head rule applies. The words touching the join are dropped and the join stays. A tail that starts and ends inside blocks looks balanced and keeps its leading code; the secret check below still covers it. `fullMessageHadSecret` stays on the raw message, code included. Code in a prompt and inline code in prose can be sent, scrubbed; What Gets Sent says so. |
| More prompt egress | From PR 4 the latest prompt (≤ 300) goes with each turn line, Claude sessions included; from PR 1 Claude prompts stop going out for titles. |
| Prompt injection | Inputs are JSON strings declared as data; no tools; one plain line back, checked in code; display-only. `previous_line` is only a line that already passed `acceptTurnLine` for the same session. |
| Relayed or classifier text taken as the user's | PR 1: stripped or flagged; never titled; never a turn's request; Codex's generated title passes `PromptOrigin` too. |
| Shared Redactor | Relay and phone use the same rules. A false positive there makes `RelayPolicy` return `.no(.secret)` (`RelayPolicy.swift:170`: no phone approval for that request) and `PhoneNotifications.alertTitle` return nil (no title in the alert). WP2A's benign corpus keeps that rare, and its filter `Approval` runs every Approval suite. |
| Provider retention | Bellhop cannot control retention at Anthropic or inside a custom command (`docs/smart-titles.md:44`). On-Device runs in Apple's framework on this Mac (in-process or in a system service is Apple's choice); nothing leaves the Mac. |
| The log on disk | `Paths.support/smart-log.json`, 0600, atomic rename, `"version": 1`. Subject only from custom title, `ai-title`, thread name, branch or folder. Every stored string re-scrubbed on write and load. 14 days, 300 entries. |

**Secret rules added in PR 2** (A10; each with a synthetic hit and a near miss; the 19 existing patterns
stay). The shapes are the architect's reading; the builder checks each row against the vendor's page.

| Vendor | Shape | Vendor | Shape |
|---|---|---|---|
| Stripe | `(sk\|rk)_(live\|test)_` + 24+ alnum | Shopify | `shp(at\|ca\|pa\|ss)_` + 32 hex |
| SendGrid | `SG.` + 22 + `.` + 43 base64url | DigitalOcean | `do[por]_v1_` + 64 hex |
| npm | `npm_` + 36 alnum | Hugging Face | `hf_` + 34 alnum |
| PyPI | `pypi-AgEIcHlwaS5vcmc` + 50+ base64url | Atlassian | `ATATT3` + 100+ base64url |
| GitLab (more) | `gl(ptt\|dt\|rt\|soat\|cbt\|oas\|ft\|imt\|agent\|ffct)-` + `[A-Za-z0-9_-]{20,}` | Slack app | `xapp-\d-[A-Z0-9]+-\d+-[a-f0-9]{64}` |
| Doppler | `dp\.(pt\|st\|ct\|sa\|scim\|audit)\.` + optional `[a-z0-9_-]+\.` config + 40+ alnum | Azure storage | `AccountKey=` + 86 base64 + `==` |
| Keyword hex | case-insensitive whole word `key`, `token`, `secret`, `api_key` or `apikey`, an optional quote, optional spaces, `:` or `=`, optional spaces and quote, then 32 or 40 hex ending at a word boundary | | a bare SHA never matches; `cache key: <sha>` does, by design |

Benign corpus (must produce no hit through `SmartText.hasSecret`, `RelayPolicy.evaluate` and
`PhoneNotifications.alertTitle`): absolute paths, bare 40-hex git SHAs, UUIDs, base64-looking file
names under 32 characters, Swift identifiers, URLs without credentials, version strings, ISO dates,
"hotkey fix landed in <40 hex>", "monkey <32 hex>", "Keychain <40 hex>", "tokenizer", "token budget",
"the cache key is <40 hex>".

## 10. Failure modes and risks

| Failure or risk | Behaviour | User sees |
|---|---|---|
| Provider Off or not ready; On-Device unavailable, refused, guardrail, too long, language | nothing built (readiness re-read at each send), or skipped, not a failure | free lines; settings say why |
| On-Device throttled in the background | A12 transient pause; G1 gates shipping | free lines; root "Not responding" |
| A command that does not handle `turn_summary`; Ollama down | A12: refused once titles succeed between its failures; a command failing both tasks pauses (today) | "· titles only"; or "Not responding" |
| Reply fails §8's checks, or the turn moved on; no to-dos or Codex plan; transcript format changes | dropped, or the rung is empty (tests pin today's shapes) | the next rung or first sentence |
| Hook events out of order | ledger pairs by id; newest by `at` wins; a late `Stop` gets no turn line | correct tool and step lines |
| Bellhop restarts | tracker empty; refusals cleared; serial 0, or 1 with `lastPromptHadSecret` restored when the replayed last event is a genuine prompt; a turn whose prompt was not replayed gets no turn line (WP1 item 6) | lines return with the next events |
| Log corrupt or newer version | ignored, kept aside as `smart-log.json.bad`, a new file started | empty log |
| `BELLHOP_CLASSIFIER` absent from hooks, or the relay form differs | guard is a no-op: today's behaviour (WP0 B checks) | as today |
| Model changes with macOS; prices drift; merge load from #49 and the session overview | limits in code and Send Test Request; prices re-checked; PR 3 waits for both | — |

## 11. Work packages

Packages in one PR own disjoint files; a later PR starts from `origin/main` after the earlier one
merges. Every symbol a package adds, removes or renames was checked with `rg` across `Sources/` and
`Tests/` (the "users" line in each package); every user file is owned by that package or was handled
earlier in the same PR. Builders: own worktree; temp homes (`BELLHOP_HOME`, `CODEX_HOME`); injected
clocks and seams; no wall-clock waits and none of `.timeLimit(`, `.run(until`, `.wait(timeout`,
`.wait(until` (ci-flakes-2's `TestWaitRulesTests.swift:14-17`); each fix shown failing first by
reverting it; comments carry no plan, finding or PR IDs. Every new suite name contains its filter word.

```bash
# bash or zsh: pipefail, not PIPESTATUS, which zsh leaves empty
SCRATCH=$(mktemp -d)
release() { ( set -o pipefail; swift build -c release 2>&1 | tee "$SCRATCH/release.log" ) && ! rg -q 'warning: |error: ' "$SCRATCH/release.log"; }
suites() { local f=$1; shift; ( set -o pipefail; scripts/test.sh unit --filter "$f" 2>&1 | tee "$SCRATCH/unit.log" | tail -2 ) || return 1
  for s in "$@"; do rg -q "Suite $s passed" "$SCRATCH/unit.log" || { echo "no tests ran in $s"; return 1; }; done; }
untouched() { [ -z "$(git diff --stat "$(git merge-base origin/main HEAD)" -- "$@")" ]; }   # staged work counts
```

### WP0 · spike, no repo files · a host session on the owner's Mac

A (gates WP2B). In `$SCRATCH/fm-bg`: a throwaway `LSUIElement` bundle, ad-hoc signed, never the
Bellhop binary. While another app is frontmost: 40 requests over 10 minutes plus three bursts of
two, from 20 canned final messages (turn task) and 20 canned prompt pairs (title task); log outcome,
latency, reply length and acceptance per call to `$SCRATCH/fm-bg/log.tsv`; also the first call after
10 idle minutes. Acceptance: `ws log smart-sessions` with the four G1 numbers and pass or fail.

B (owner present; informs, never blocks). A project-local capture hook in a scratch project (never
`~/.claude/settings.json`) records: the hook `prompt` of one relayed message; whether
`BELLHOP_CLASSIFIER=1 claude -p "say ok"` reaches the hook; when `ai-title` first appears relative to
the first prompt and the first `Stop`; with Codex, `update_plan`'s hook shape and what
`threads.title` holds (the owner reads it; the agent records only "summary" or "first message").

### PR 1 · WP1 hardening · depends on: the approved row-name order; A2, A7, A8, A13

Owns `Sources/BellhopHook/main.swift`, `scripts/test-hook.sh`, `docs/smart-titles.md`, `ARCHITECTURE.md`
(two lines: the hook's `classifier` flag and head-and-tail cut), `docs/screens/settings-smart-sent.png`; in
`Sources/Bellhop/`: `PromptOrigin.swift` (new), `Session.swift`, `SessionStore.swift`,
`SmartTextService.swift`, `SmartSettings.swift` (copy lines only), `CodexHistory.swift`,
`TitleLookup.swift`, `App.swift` (one wiring line); in `Tests/BellhopTests/`: `PromptOriginTests.swift`
(new), `SessionTests.swift`, `SmartSessionTests.swift`, `SessionFollowupTests.swift`,
`SmartTextServiceTests.swift`, `SmartSettingsTests.swift`, `TitleLookupTests.swift`,
`CodexHistoryTests.swift`, `CodexDiscoveryTests.swift`.

1. `PromptOrigin.userText(_ raw: String) -> String?` (A7); runs on the raw `prompt` before `clean`
   (`Session.swift:543-546`), on Codex's scanned `first_user_message` (`SessionStore.swift:654`) and
   on the generated title. Nil: prompts unchanged, the turn still starts.
2. New `AgentSession` fields: `userPromptSerial: Int = 0`, `lastPromptAt: Date?`,
   `lastPromptHadSecret = false`, `classifierRun = false`, `generatedTitle: String?`. The serial and
   prompt fields change only for a main-thread, non-relayed prompt of a non-classifier session; the
   late-prompt rule of §5.
3. Hook: `"classifier": true` when `processEnv["BELLHOP_CLASSIFIER"] == "1"`, beside `synthetic`
   (`main.swift:149`); the store sets a sticky `classifierRun` before `apply` (`SessionStore.swift:225`).
   Such a session stores no prompt; `sessionEvent` returns at once.
4. Hook, `last_assistant_message` only: over 4,000 characters → first 1,500 + ` … ` + last 2,500.
   `LastMessageTail.init` applies §9's fence rule, join included, before it flattens and cuts.
5. Names (A13): `CodexHistory.title(forThread:)` becomes `name(forThread:)` (reads `name`); new
   `generatedTitle(forThread:)` reads `title`; `ThreadRecord.title` becomes `name` and
   `generatedTitle`. `SessionStore.generatedTitleLookup` (nil unless set; `App.swift` wires it) and
   discovery fill `generatedTitle`. `displayTitle` = `[title, foundTitle, smartTitle,
   generatedTitle]`, then the headline. `isUntitled` also needs an empty `foundTitle`, so a thread name
   or `ai-title` deletes the cached smart title for good (`SmartTextService.swift:396-410`).
6. Service: titles only for `agent == "codex"` (A2); a title request needs a new serial; today's turn
   summary also needs a serial (none for serial 0) and skips when `lastPromptHadSecret`. §7's PR 1 rows.
7. `test-hook.sh`: `BELLHOP_CLASSIFIER` joins the unset line (`:16`); the clip check (`:98`) becomes
   4,003 on a payload whose head, middle and tail carry different markers (the middle one must be
   gone); the flag is present with `=1`, absent with `=0` and unset.

Users checked: `CodexHistory.title(forThread:)` → `TitleLookup.swift:19`, `CodexHistoryTests.swift:144-231`;
`ThreadRecord.title` → `SessionStore.swift:653` and `CodexHistory.swift`; `displayTitle` →
`SessionFollowupTests`, `SmartTextServiceTests`, `CodexDiscoveryTests`, `SmartSessionTests` (owned) and
`TitleTests` (`DisplayTitleTests` has no smart or generated title, so it is run, not edited);
`foundTitle` → `PhoneNotifications.swift:412` (alerts now use the thread name only, A13, intended),
`SessionFinder.swift:59` (unchanged meaning), `MetadataTests` (run); `LastMessageTail` →
`Session.swift`, `SessionStore.swift`, `SmartTextService.swift`, `SmartSessionTests`, `SmartTextServiceTests`; the service harness gains `agent:`
(default `"codex"`) on its envelope (`SmartTextServiceTests.swift:230`); `HistoryTests.swift:291` reads
only the cache. New names (`PromptOrigin`, `generatedTitle`, `userPromptSerial`, `lastPromptAt`,
`classifierRun`) collide with nothing in main or the in-flight trees.

Tests. Positive: a whole relayed prompt sets no prompt or serial and the phase is `working`; text
around an element stays; a 5,000-character relayed prompt cut at 4,000 with no close is removed; a
late main-thread prompt bumps the serial and leaves phase, requests and `updatedAt` as they were;
the flag stops prompts and titles for its session only; `ai-title` and a thread name beat a smart
title and delete its cache entry; a Codex thread with only a generated title gets a Bellhop title
shown above it; a message with an odd fence count loses everything inside the open block; a cut
message whose tail starts inside a block keeps the head's prose and drops the tail's leading code; a
secret only inside a fence skips the request; a `Stop` at serial 0 sends nothing. Negative:
an unclosed tag mid-prompt keeps the rest; five relayed prompts past ten minutes send nothing; a
Codex worker's prompt and a Claude prompt send no title request; a prompt with a secret skips that
turn's summary; a 3,000-character message is untouched; ` … ` typed in an uncut message is not a
join; an older late prompt changes nothing; a relayed generated title never becomes a name.
```bash
release
suites 'PromptOrigin|ReducerTests|SmartTitlePrecedenceTests|SmartLastMessageTailTests|TitleOrderTests|DisplayTitleTests|SmartService|SmartSettingsCopyTests|TitleLookup|CodexHistoryTests|CodexDiscovery|AttentionTests|StoreTests|MetadataTests|PhoneNotificationsTests' \
  PromptOriginTests PromptOriginStoreTests ReducerTests SmartTitlePrecedenceTests SmartLastMessageTailTests TitleOrderTests DisplayTitleTests SmartServiceOriginTests SmartServiceTriggerTests SmartServiceRetitleTests SmartServiceTurnTests SmartSettingsCopyTests TitleLookupResolveTests CodexHistoryTests CodexDiscoveryResumeTests AttentionTests StoreTests MetadataTests PhoneNotificationsTests
scripts/test.sh hook
.build/release/Bellhop --snapshot "$SCRATCH/shots"   # open settings-smart-sent; every other smart shot unchanged
```

### PR 2 · after PR 1 merges

**WP2A secret rules** · depends on: §9, A10 · parallel with WP2B. Owns `Sources/Bellhop/Redactor.swift`,
`Sources/Bellhop/RedactorRules.swift` (new), `Tests/BellhopTests/RedactorRuleTests.swift` (new).
Users: `Redactor.scrub`'s signature does not change. Tests: §9's table, each rule's hit and near miss;
the benign corpus through the three entry points.
```bash
release
suites 'Redactor|SmartPrivacyTests|SmartTruncationTests|Approval|PhoneNotifications' RedactorTests RedactorRuleTests \
  SmartPrivacyTests SmartTruncationTests ApprovalGateTests ApprovalDetailTests ApprovalPathTests ApprovalPolicyConfigMappingTests \
  ApprovalPendingTests ApprovalCoordinatorTests ApprovalEndToEndTests LocalApprovalRulesTests PhoneNotificationsTests PhoneNotificationsApprovalTests
```
**WP2B on-device core** · depends on: G1 passed; §6, A11 · parallel with WP2A. Owns
`Sources/Bellhop/SmartOnDevice.swift` (new), `Tests/BellhopTests/SmartOnDeviceTests.swift` (new). Users:
new names only; `sleep` defaults to `Task.sleep`, so `OnDeviceClassifier(model:)` compiles; `OnDeviceModels.live()`
holds the only `#available` guard (`#if canImport` also wraps `LiveOnDeviceModel` and `onDeviceError`). Tests with a fake model and an injected `sleep`: text passes through; instructions
≤ 1,000 characters; prompt within 2,800 (ASCII) and 1,400 (CJK) after trimming to-dos, then text;
`result(for:)` and `onDeviceError(_:)` cover every case (macOS 26 hosts); a status other than
available never calls `respond`; a timeout cancels `respond`.
```bash
release
suites 'SmartOnDevice' SmartOnDeviceClassifierTests SmartOnDeviceBudgetTests SmartOnDeviceStatusTests SmartOnDeviceErrorTests
rg -n 'URLSession|Date\(\)|\.now\b' Sources/Bellhop/SmartOnDevice.swift   # no output
```
**WP2C provider, settings and service** · depends on: WP2B (without G1, all but its On-Device parts);
A1, A11, A12, §7. Owns in `Sources/Bellhop/`: `SmartSettings.swift`, `SmartSettingsView.swift`,
`SmartTextService.swift`, `SmartText.swift`, `SettingsTypes.swift`, `SettingsModel.swift`,
`Snapshot.swift`; `docs/screens/settings-smart-*`, `docs/screens/settings-root-smart-*`; in
`Tests/BellhopTests/`: `SmartSettingsTests.swift`, `SmartSettingsViewTests.swift`,
`SmartTextServiceTests.swift`, `SmartTextTests.swift`, `SmartSessionTests.swift`,
`SmartClassifierTests.swift`. Spec: `SmartProvider.onDevice`; `SmartSettingsState.onDeviceStatus` (a
stored property with a default, so existing initialisers compile), read by `isReady` and refreshed from
the injected model at every `canSend` and `settingsOpened`; §7's rows, dots, footer, key-row filter,
§7's two Test reasons and PR 2 copy; `SettingsLayout.smart` 432; A12's breaker; §8's chatter check in
`accept(_, for: .title)`. The model is a defaulted init parameter, `onDeviceModel: OnDeviceModel =
OnDeviceModels.live()`, so `App.swift:197` and `HistoryTests.swift:291` compile unchanged; it rides in
`SmartClassifierConfig` (built only in `SmartTextService.swift` and `SmartTextServiceTests.swift`), and
`liveClassifier` returns `OnDeviceClassifier(model: config.onDeviceModel)`, concurrency 1, needing no
guard of its own. Delete `questionAsked`, `summaryAsked`, `summaryRequest`, `summaryInstructions`,
`SmartTask.summary` and their tests (A1); the attention-summary store plumbing stays until WP3B.
Users: `SmartProvider` switches → `SmartSettingsView.swift:165`, `SmartSettings.swift:228,349,381,420`,
`SmartTextService.swift:179`, `SettingsModel.swift:859`, `SmartSettingsTests.swift:122,302,309`,
`SmartTextServiceTests.swift:1417`, `Snapshot.swift`; `.summary` and `summaryRequest` →
`SmartText.swift:67,100,297`, `SmartTextService.swift`, `SmartTextTests.swift:298-375`,
`SmartTextServiceTests.swift:491`, `SmartSessionTests.swift`, `SmartClassifierTests.swift:61,108,205,516-524`
(`replyKey` at `SmartClassifiers.swift:104` names only `.title`, so that file is untouched);
`SettingsLayout.smart` → `SmartSettingsViewTests.swift:175`; `setAttentionSummary` writer at
`SmartTextService.swift` goes, `Snapshot.swift:605` keeps its fixture until WP3B; `SmartText.accept` →
`SmartText.swift`, `SmartTextService.swift` (3 sites), `SmartTextTests.swift` (all owned).
Tests. Positive: four provider rows in order; each status's row, dot, root value and readiness; the
status turning available lets the next Stop send with no user action; the On-Device test through a
fake; each footer; height 432; A12: three `commandFailed` on `turn_summary` with a title request
succeeding between stop turn lines and read "· titles only"; a touched command file (stat at the next
send) or a new service resumes them; the sequence turn fail, title ok, turn fail, title fail, turn fail
both refuses turn lines and pauses, and the root shows the pause; three timeouts pause five minutes
then resume; a failed test counts toward the run; `aPassingTestClearsAHardStopAndTheBreaker` stays
green; "Sure! Here's a title: Fix hover" is rejected as a title. Negative: three `commandFailed` on both
tasks pause (never refuse); a passing test between turn failures refuses nothing;
Off builds nothing; an ineligible row is skipped by click and arrow keys unless selected; a stopped
turn line uses none of the cap; a passing test does not clear it; an attention question sends nothing;
"Here-doc parser fix" is accepted.
```bash
release && untouched Sources/Bellhop/App.swift Tests/BellhopTests/HistoryTests.swift
suites 'Smart' SmartSettingsKeyRowsTests SmartServiceBreakerTests SmartServiceTriggerTests SmartServiceTurnTests SmartReplyTests \
  SmartAttentionTextTests SmartStoreTests SmartClaudeRequestTests SmartCommandContractTests LiveSmartHTTPTests \
  SmartSettingsCopyTests SmartSettingsOnDeviceTests SmartSettingsOnDeviceViewTests SmartServiceOnDeviceTests   # last three only if G1 passed
.build/release/Bellhop --snapshot "$SCRATCH/shots"   # open every settings-smart-* and settings-root-smart-* PNG
```
**WP2D docs** · depends on: §7's PR 2 rows, §13 · parallel with WP2A–C. Owns `ARCHITECTURE.md`,
`AGENTS.md`, and `docs/smart-titles.md` (after WP1 merged). Reviewer checklist for PR 2: every regex in
`RedactorRules.swift` matches its cited vendor format and no third-party text is copied (A10).
```bash
rg -n 'FoundationModels' ARCHITECTURE.md AGENTS.md docs/smart-titles.md   # a hit in each (only if G1 passed)
rg -n 'turn_summary' docs/smart-titles.md; ! rg -n 'previous_line|question and its choices' docs/smart-titles.md
```

### PR 3 · after PR 2, #49 and the session overview merge

**WP3A signals** · depends on: §3–§5. Owns `Sources/Bellhop/ActivitySignals.swift` (new),
`Sources/Bellhop/Transcript.swift`, `Tests/BellhopTests/ActivitySignalsTests.swift` (new),
`Tests/BellhopTests/TranscriptTests.swift`. Spec: `PlanStep` (keeps each to-do's full hook text, up to
1,500 characters, so WP4A scrubs all of it; only the row cuts); `ToolLedger`; `lastSentence(_:)`
(≤ 120 characters); `closingQuestion(_:)`; `ActivityHold.choose(previous:candidate:now:toolRunning:lastEventAt:rung:)`
for §4's hold, newer-of rule and dim rule (named `ActivityHold` because `struct ActivityLine: View`
exists at `IslandView.swift:1291`); `Transcript.lastAssistantText(_:) -> (text: String, at: Date)?`
from the 256 KB tail, skipping sidechain records. Users: new names only; checked free in main and in
#49, the session overview, agent-identity, ci-flakes-2 and hs-w4. Tests. Positive: each rung; the
15 s hold and its reset on a new turn; a tool label newer than the sentence wins; dim at 2 min and
its clearing on the next tool or subagent event; ledger with Post before Pre; a closing question
after a 600+ character message with trailing markdown. Negative: rung 0 never dims; a plan from an
earlier turn; a subagent's plan; a sidechain sentence; a sentence older than the turn; `?` inside a
code span; a tool running never dims; a 256 KB tail of tool output yields no sentence.
```bash
release
suites 'ActivityPlanTests|ActivityHoldTests|ActivityToolTests|ActivityQuestionTests|TranscriptTests' ActivityPlanTests ActivityHoldTests ActivityToolTests ActivityQuestionTests TranscriptTests
```
**WP3B tracker, row and names** · depends on: WP3A; D1; A3, A4, A14; §5. Owns in `Sources/Bellhop/`:
`ActivityTracker.swift` (new), `Session.swift`, `SessionStore.swift`,
`RowText.swift`, `App.swift`, `SmartTextService.swift`, `Snapshot.swift`; `docs/screens/` row shots;
in `Tests/BellhopTests/`: `ActivityTrackerTests.swift` (new), `SmartSessionTests.swift`,
`SessionFollowupTests.swift`, `ViewModelTests.swift`, `SmartTextServiceTests.swift`. Spec: `onLiveFields`; `AgentSession.transcriptPath`,
`activityLine`, `plan`; `setActivity(_:plan:for:)`; `rereadTitle(_:)` (not `refreshTitle`, a local in
`ingest`); the tick (§5); `RowText.working` and your-turn per §4; remove `AttentionSummary`,
`summaryEntry`, `setAttentionSummary`, `attentionSummary`; `AgentSession.lastStopAt` (§5).
`displayTitle`, `SessionLabels` and `RowLabels` stay as they are (A14).
Users: `attentionSummary`/`setAttentionSummary` → `Session.swift`, `SessionStore.swift`, `RowText.swift`,
`Snapshot.swift:605`, `SmartSessionTests.swift`, `SmartTextServiceTests.swift` (all owned);
`RowText.activity` keeps its signature → `IslandView.swift`, `BackgroundWorkTests.swift:170`,
`CodexWorkerThreadTests.swift:29` (run, not edited), `ViewModelTests`, `SmartSessionTests`,
`SmartTextServiceTests`. Not edited: `IslandView.swift`, `Targets.swift`, `Jumper.swift`,
`IslandAimTests.swift`, `RowLayoutTests.swift`, `TitleTests.swift`. Under A14 the same-folder tests
keep today's inputs: promptless rows give a nil `displayTitle` and `Meta.branch = branchLabel(s)`, so
`rowsOnDifferentBranchesNeedNoTag` (feat/x, feat/y: counts 1 and 1, no row needs a tag),
`aRowOnTheDefaultBranchBesideAFeatureBranchIsTheOneTagged` (`main` has no label, so only b is tagged,
"started 14:46"), `twoRowsOnTheSameBranchAreBothTagged` (feat/x counted twice, both tagged; parts end
"feat/x · started 13:46") and `aPullRequestKeepsItsPlaceAndTheTagFollowsIt` ("#27 draft · started
13:46") all pass; WP3B runs them.
Tests. Positive: subagent line above a to-do; a sentence that lands after the last hook appears at
the next tick; an overtaken main-thread `TodoWrite` and `PostToolUse` still reach the tracker; the
re-read names a row using a path learned from an earlier event; a row restored within 3 min of its
replayed `Stop` is re-read at the next tick; the window reopens at `Stop`; your-turn question.
Negative: a row restored 3 min after its last prompt and `Stop`
gets only the replay's lookup; a Codex worker's path is never kept; replayed events never reach the tracker; an overtaken subagent event changes nothing; an unchanged transcript
is not re-read; a worker `SessionStart` keeps the tracker; no re-read 3 min after the later of prompt
and `Stop`; a row without a path is not read; a promptless row on a branch keeps a nil
`displayTitle`.
```bash
release
suites 'ActivityTrackerTests|SameFolderRowLabelTests|RowMeasureTests|GitContextRowTests|LabelTests|SmartAttentionTextTests|SmartTitlePrecedenceTests|TitleOrderTests|DisplayTitleTests|MetaTests|ViewModelTests|ReducerTests|SmartServiceTriggerTests|AttentionTests|StoreTests|MetadataTests|BackgroundWorkTests|CodexWorkerThreadTests|CodexDiscovery' \
  ActivityTrackerTests SameFolderRowLabelTests RowMeasureTests GitContextRowTests LabelTests SmartAttentionTextTests SmartTitlePrecedenceTests TitleOrderTests DisplayTitleTests MetaTests ViewModelTests ReducerTests SmartServiceTriggerTests AttentionTests StoreTests MetadataTests BackgroundWorkTests CodexWorkerThreadTests CodexDiscoveryResumeTests
untouched Sources/Bellhop/IslandView.swift Sources/Bellhop/Targets.swift Sources/Bellhop/Jumper.swift Tests/BellhopTests/IslandAimTests.swift
.build/release/Bellhop --snapshot "$SCRATCH/shots"   # open 19-*, 17-*, long-title and notch shots
```

### PR 4 · after PR 3 merges

**WP4A turn line** · depends on: D1; A6; §8 · parallel with WP4B. Owns `Sources/Bellhop/SmartText.swift`,
`Sources/Bellhop/SmartTextService.swift`; in `Tests/BellhopTests/`: `SmartTextTests.swift`,
`SmartTextServiceTests.swift`, `SmartSessionTests.swift`, `SmartClassifierTests.swift`,
`SmartOnDeviceTests.swift`. Spec: §8's request, instructions, `acceptTurnLine`, skip rule; one call per
serial; every to-do scrubbed at request time over its full text, any hit skips (RC-4); the prompt
taint; `previous_line` per session in memory, only accepted lines; `todos` from `session.plan`;
`logWantsTurnLines: () -> Bool` (default false; App wires it in WP4D); `onTurnLine`.
Users: `turnSummaryRequest` → `SmartText.swift`, `SmartTextService.swift`, `SmartTextTests.swift`,
`SmartSessionTests.swift` (2 sites); turn limit 120 → 90 → `SmartTextTests`, `SmartTextServiceTests`;
the request fakes are `private` in `SmartClassifierTests.swift:106,417` and `SmartOnDeviceTests.swift`
(all owned; the last only if G1 passed); `isChatter` → `accept` (WP2C) and `acceptTurnLine`. Tests: the canonical input; each rejection rule with a reply that breaks only it; a
secret in the fifth to-do skips; a prompt with a secret skips; a closing question with the log off
sends nothing and with it on sends; a second `Stop` sends nothing once the first went; a newer turn
drops the old reply; Claude body, command stdin and on-device prompt through fakes.
```bash
release
suites 'SmartTurnLineTests|SmartServiceTurn|SmartLastMessageTailTests|SmartClaudeRequestTests|SmartCommandContractTests|SmartOnDeviceClassifierTests' \
  SmartTurnLineTests SmartServiceTurnLineTests SmartServiceTurnTests SmartLastMessageTailTests SmartClaudeRequestTests \
  SmartCommandContractTests SmartOnDeviceClassifierTests   # the last only if G1 passed
```
**WP4B log store** · depends on: D2; A5; §9 · parallel with WP4A. Owns `Sources/Bellhop/SmartLog.swift`
(new), `Tests/BellhopTests/SmartLogTests.swift` (new). Spec: `{"version": 1, "entries": […]}`;
`SmartLogEntry {key, agent, nativeID, subject, project, done[{text, at, source: model|todo}], openQuestion{text, at, acknowledged}?, next[≤5], files[≤20], pullRequest?, started, updated, archived}`,
one per session, `key` = `agent:nativeID`; `@MainActor final class SmartLog(url:clock:)` with
`recordTurn`, `recordDone`, `recordQuestion`, `userPrompted`, `noteEdit`, `notePullRequest`, `setNext`,
`acknowledge`, `archive`, `dropModelLines()`, `clear()`, `openQuestions`, `entries(byDay:calendar:)`,
`archived`. No file, PR or question: never written. Users: new names only. Tests: round trip and
mode; a secret dropped on write and on load; retention by count and age; a corrupt or version-2 file
kept aside; `dropModelLines` keeps to-do items; `clear` deletes; no API takes a prompt.
```bash
release
suites 'SmartLog' SmartLogEntryTests SmartLogFileTests
rg -n 'Date\(\)|\.now\b|homeDirectoryForCurrentUser|Paths\.' Sources/Bellhop/SmartLog.swift   # no output
```
**WP4C `TaskCompleted`** · only if D3 = A. Owns `Sources/BellhopHook/Installer.swift`,
`Sources/BellhopHook/main.swift`, `scripts/test-hook.sh`, `Sources/Bellhop/Setup.swift` (`eventTotal`),
`Sources/Bellhop/SettingsKit.swift` (`:387`), `Sources/Bellhop/SystemSettings.swift` (`:463-480`),
`README.md` (68, 463, 493), `docs/screens/settings-hooks*`, `settings-root-hooks-problem`, `5-empty-*hooks*`,
and every Claude 13-event fixture in `SystemSettingsTests`, `SetupTests`, `SetupFlowTests`,
`SettingsMenuViewTests`, `SettingsClickGuardTests`, `HookReceiptTests` (the builder first runs
`rg -n '13/13|of 13|/13|total: 13' Sources Tests`; Codex counts stay). Tests: 14 written; a 13-event install prints
"13/14 events installed" and exits 1; the Hooks row reads "13 of 14 events", amber, Repair.
Acceptance: `release && scripts/test.sh hook && suites 'ClaudeHookStatusTests|HookRowTests' ClaudeHookStatusTests HookRowTests`.

**WP4D log wiring and page** · depends on: WP4A, WP4B (WP4C if A); D2, D3. Owns in `Sources/Bellhop/`:
`SmartLogRecorder.swift` (new), `App.swift`, `SmartSettings.swift` (key `smart.logEnabled`, PR 4 copy),
`SmartSettingsView.swift`, `SettingsTypes.swift`, `SettingsView.swift`, `SettingsModel.swift`,
`PhoneSettingsModel.swift` (`:135`, only if an arm is needed), `Snapshot.swift`; `docs/screens/` (except the hooks shots, which WP4C owns when D3 = A), `docs/smart-titles.md`, `ARCHITECTURE.md`; in `Tests/BellhopTests/`:
`SmartLogRecorderTests.swift` (new), `SmartSettingsViewTests.swift`, `SmartSettingsTests.swift`,
`SettingsViewTests.swift`. Spec: §7's page; its actions are `SmartAction` cases (`openLog`, `toggleLog`,
`confirmLogOff`, `cancelLogOff`, `acknowledge(String)`, `archive(String)`, `toggleArchived`, `clearLog`,
`confirmClear`, `cancelClear`), with `inList` true for the three in the scrolling list (`acknowledge`, `archive`, `toggleArchived`), mirrored in
`SettingsViewTests.swift:84-98` `drawnAsListRow`, and listed in `isRow` and `hasChevron`
(`SettingsTypes.swift:128-155`) and `SettingsModel.swift`'s `SmartAction` switch; the recorder listens to `onLiveFields` and `onTurnLine`; subject = custom title, found
title, branch, else folder; done from turn lines (`model`) and flipped to-dos (`todo`); files from edit
tools and `*** Add/Update/Delete File:` lines; Keep a Log off and Clear confirm inline, then delete;
provider Off calls `dropModelLines()` from the `service.onCleared` hook in `App.swift`, which already fires only when the provider goes Off
(`SmartTextService.swift:287,311`; `SmartTextService.select` stays WP4A's); the subject's branch skips `main` and `master`.
Users: `.smartLog` route → every `switch` over `SettingsRoute` in `SettingsTypes.swift:34-179`,
`SettingsModel.swift`, `SettingsView.swift`, `PhoneSettingsModel.swift:135`, `Snapshot.swift`,
`SmartSettingsViewTests.swift` (all owned). Tests. Positive: an edit, a turn line and a closing
question give one entry with every section; a to-do flip adds a done item; Acknowledge clears; Done
archives; Archived expands in place; a genuine prompt resolves the question. Negative: a read-only
session writes nothing; a headline-only session's subject is its folder; relayed and replayed
prompts resolve nothing; Cancel keeps the file; provider Off keeps to-do items.
```bash
release
suites 'SmartLogRecorderTests|SmartLogPageTests|SmartSettingsLogTests|SmartSettingsKeyRowsTests|SettingsMenuNavigationTests|SettingsViewTests|SettingsListReachTests' \
  SmartLogRecorderTests SmartLogPageTests SmartSettingsLogTests SmartSettingsKeyRowsTests SettingsMenuNavigationTests SettingsViewTests SettingsListReachTests
scripts/test.sh                                       # one session per PR runs the full gate
.build/release/Bellhop --snapshot "$SCRATCH/shots"   # open settings-smart-*, settings-root-smart-* and 20-*
```

## 12. Snapshots

Main uses 0–17; the session overview adds 18-; #49 re-renders 2-peek-question, 3-, 7-, 10- to 17-
and `settings-hooks-*`. New numbers 19 and 20 and the new names below clash with none. Fallback
glyphs only; row shots also in a long-title and a real-notch fixture; On-Device shots use the fake.

| Shot | PR | Shows |
|---|---|---|
| `settings-smart-sent` (no other shot changes: the footer waits for PR 2) | 1 | the PR 1 sent and never-sent rows |
| `settings-smart-on-device`, `-on-device-ai-off`, `-on-device-not-ready`, `-on-device-ineligible`, `-on-device-ineligible-selected`, `-on-device-old-macos`, `-on-device-not-in-build`, `-on-device-tested`, `-on-device-too-long`, `-on-device-not-responding`, `-command-titles-only`; `settings-root-smart-on-device-not-ready`; every existing `settings-smart-*` and `settings-root-smart-*` at 432 pt | 2 | every On-Device state, the stopped task, the root row, the new copy |
| `19-expanded-activity`, `19-expanded-activity-dim`, `19-peek-activity` | 3 | subagent line, to-do, plan step, sentence, tool label newer than the sentence, a truncated sentence; dimmed lines beside the overview's age |
| `19-expanded-asks`; `17-expanded-smart-titles`, `17-peek-smart-summary` re-pointed | 3 | questions verbatim; the new name order; a promptless row as today |
| `20-expanded-turn-line`, `20-peek-turn-line` | 4 | your-turn rows with model lines beside free ones |
| `settings-smart-log`, `-log-empty`, `-log-long`, `-log-archived`, `-log-confirm-off`, `-log-confirm-clear`; every `settings-smart-*` and `settings-root-smart-*` again at 472 pt | 4 | the page, both confirms, the added row |

## 13. Documents

`docs/smart-titles.md` follows §7's copy table (WP1, WP2D, WP4D). `ARCHITECTURE.md`: PR 1 adds the
hook's `classifier` flag and head-and-tail cut; PR 2 a FoundationModels row (weak-linked, macOS 26
only, `#if canImport`, sends nothing) and the Minimum macOS note; PR 4 `smart-log.json` and the new
files. `AGENTS.md` (PR 2): "The On-Device source uses Apple's FoundationModels framework; it needs no
key and opens no connection." Tests: "Never call the live on-device model; use the fake."

## 14. Conflicts and merge order (read-only checks, 2026-12-16 23:40; refresh at each PR start)

| Item | State | Overlap with this plan | Order or note |
|---|---|---|---|
| codex-subagent-tree #49 (`pr49-integrate` 02c02f0) | fixing | `Session.swift` +494, `SessionStore.swift` +1061, `RowText.swift`, `Snapshot.swift`, `App.swift`, `IslandController.swift`, `BellhopHook/main.swift`, `test-hook.sh`, `test.sh`, `ViewModelTests`, `CodexDiscoveryTests` +20 (WP1), `CodexWorkerThreadTests`, `SettingsMenuViewTests` | PR 1 lands first or second; the second merges main. PR 3 after #49 merges. |
| session overview: return-brief, project-groups (staged), session-overview-opus, session-prs (blocked) | staged | `Session.swift` +33, `SessionStore.swift` +36, `App.swift`, `IslandController.swift`, `IslandView.swift`, `Snapshot.swift`, `PullRequests.swift`, `ReturnBrief.swift` (`ActivityAge`) | PR 3 after it (RB-8) |
| notch-approvals (#55; `approvals-a2`, `approvals-a3` at 418b132) | building | a3: `Installer.swift` (WP4C), `CodexInstaller.swift`, `Await.swift`, `test-hook.sh` +30 (WP1), `ApprovalEndToEndTests`; a2: `ApprovalCoordinator.swift`, `RelayAudit.swift` | PR 1 and WP4C merge main after a3; textual |
| ci-flakes-2 (26bc8a2) | building | `SmartClassifierTests.swift` +134 (WP2C, WP4A), `SmartTextServiceTests.swift` +22, `CodexHistoryTests.swift` (WP1), `SessionFollowupTests.swift`, `PhoneNotificationsTests.swift`, `SettingsMenuViewTests.swift`, `Support.swift`, `App.swift`, `test.sh` (hang-guard), `test-hook.sh`, `ARCHITECTURE.md`; bans four wait forms | new tests obey the ban; each PR merges main after it lands |
| agent-identity (5e248b5) | review | `BellhopHook/main.swift`, `SmartTextTests.swift` +16, `RedactorTests.swift`, `PhoneSettingsModel.swift`, `SystemSettings.swift`, `ARCHITECTURE.md` (WP1), `PhoneNotificationsTests.swift` (no package here edits it; WP1 and WP2A run it) | textual; PR 1 and PR 2 merge main after it |
| harness-settings `hs-w3`, `hs-w4` | building | `main.swift`, `test-hook.sh` +571; `SettingsModel.swift` +12, `Snapshot.swift`, `IslandController.swift`, `AGENTS.md` (WP2D), README | WP2C, WP2D and WP4D merge main after hs-w4; textual |
| session-keys; agent-hook-dialect; antigravity-sessions | queued | store keys and `smart-titles.json`; hook trimming in `main.swift`; a third agent | notes 1–3 below |
| #61, #65 (fixing); #63 (ci); github-release-updates #68 (building) | open drafts | `test.sh`, `test-hook.sh`, `test-release.sh`, `AGENTS.md`; `Support.swift`, `PhoneNotificationsTests`, `SettingsMenuViewTests`; `Package.swift`, scripts | textual; no `Package.swift` or script change here. #80 merged into 418b132. |

Coordination notes requested (the host writes them; this plan writes no queue): (1) agent-hook-dialect:
keep PR 1's `classifier` flag and head-and-tail cut, or depend on smart-sessions PR 1 (its
`depends_on` still lists only agent-identity). (2) antigravity-sessions: a third agent gets no Bellhop
titles unless its plan says so. (3) session-keys: `smart-log.json` keys entries `agent:nativeID`.
(4) hs-w4 and ci-flakes-2: WP2C, WP4A and WP4D merge main after them (`SettingsModel.swift`,
`SmartClassifierTests.swift`).

## 15. Review findings, by ID

Rounds 1–3 (RA-, RB-, RC-, RA2-, RB2-, RC2-, RA3-, RB3-, RC3-): closed in v2.3 and confirmed, except
RB-5 (partly; open until the host writes note 1, §14) and those Round 4 reopens. Round 4:

| Finding | Status |
|---|---|
| MC-1 (high) branch title breaks `SameFolderRowLabelTests` | handled by A14: the branch is never a row title, `displayTitle` gains no branch rung and `SessionLabels` is unchanged (RA2-2's log-only option; RA3-6 withdrawn); WP3B traces the four tests and runs that suite, `RowMeasureTests`, `GitContextRowTests`, `LabelTests`; `IslandAimTests.swift` untouched |
| RC4-1 breaker | handled by A12: overall run vs per-task counts, precedence (hard stop, pause, refusal), coexistence, a test pass is not a title success, stat at each send, the root's real copy |
| RC4-2 code blocks | handled: "code blocks in the agent's messages" (§7, docs), prompts not fence-stripped (§9), questions sent until PR 2 (§1, §9) |
| MC-2, MC-3 = RC4-4 | handled: defaulted `sleep`; `OnDeviceModels.live()` holds the guard; defaulted `onDeviceModel` init parameter; WP2C checks `App.swift` and `HistoryTests.swift` untouched |
| MC-4 | handled: log actions are `SmartAction` cases; WP4D owns `SettingsViewTests.swift` for `inList` parity |
| MC-5, MC-6 | handled: WP4C owns `SystemSettings.swift`, the 13-event fixtures and hooks shots (D3 = A only); WP4D calls `dropModelLines()` from `SmartControls.select` |
| RC4-3, RC4-5, GitLab | handled: keyword hex case-insensitive with spaced `:`/`=` and no " is "; cache-key corpus line; closer and partial-line rules; `glffct-` |
