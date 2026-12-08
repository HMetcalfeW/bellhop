# Bellhop: Allow and Deny in the notch (local approval)

Design and build plan for roadmap item X1, decision D1 (`docs/plans/bellhop-roadmap.md`, PR #51).
The owner has said yes to the feature. It builds on the approval path of
`docs/plans/bellhop-phone-relay.md` (the "relay plan": the waiter hook, `decide.sock`, the
coordinator) and shares its waiting machinery with phone approvals, whose UX plan is
`docs/plans/bellhop-phone-approvals-ux.md` (the "phone UX plan", on `feat/relay-r7-docs` at
`cab5674` until it merges). Section 13 lists what this plan changes in those two.

Line references are to `main` at `688b4f1`. The playbook binds every builder; `AGENTS.md` wins
where they differ (agents commit with `--signoff` and open draft PRs in this repo). Every open
decision is marked `architect decided: <why>` or `needs Hunter`.

## 0. Summary

- A permission request from Claude Code or Codex can be answered in the island: a card pinned
  above the session list shows the tool, the working directory and the whole command or change,
  with **Deny** and **Allow**.
- **Off by default, one switch per agent**, on the Hooks page. Turning it on asks first and adds
  the existing waiter hook entry (`bellhop-hook await`, 320 s; `codex-await`, 140 s). Nothing
  changes for a user who does not turn it on.
- **A decision needs three things at once**: an island the user opened by a click or the hot key
  (never a hover or a peek); a card that has been on screen, unmoved, for one second; and an
  explicit click on the button or Command-Return (Allow) / Command-D (Deny). No global shortcut,
  timer, default or remembered answer decides. Bellhop only ever sends the bare `allow` or `deny`.
- **Never allow what was not shown.** The card draws every character of the request. A request
  too long to draw in full can be denied or answered in the terminal, not allowed.
- **Shell commands are allowed locally** (`architect decided`, section 5.3). They stay excluded
  from the phone.
- **One coordinator, one waiter, two channels.** `ApprovalCoordinator` keeps the only route to a
  hook's answer. The local card and the phone are two channels on the same waiter, and the end
  conditions found by spikes S2 and S5 (the session moves on; for Codex, the owner returns) are
  built once, in WP-A2, for both. Phone package R7-3 reuses them.
- Seven work packages after a spike pass. Three run in parallel, then two, then two in sequence.
  One draft PR, one Opus security review, then the grade.
- Two items are `needs Hunter` (section 11): the exact wording of the new `AGENTS.md` Safety
  rule, and which release carries the feature.

## 1. Goal

A user who has turned the switch on answers a waiting permission request where they see it,
without changing windows: Allow or Deny reaches the harness in under a second, the harness
proceeds, and nothing is ever allowed without an explicit click or key in an island the user
opened, on a request shown in full.

## 2. Non-goals

- Allowing anything automatically, by rule, by default, on a timer or from a remembered answer.
  "Always allow" and permission rules are never sent (`updatedPermissions`), and the input is
  never edited (`updatedInput`).
- A global shortcut that decides. The existing hot keys open the island or jump to a waiting
  session and stay that way.
- Answering `AskUserQuestion` or approving a plan (`ExitPlanMode`). Roadmap X1 makes question
  answers a second step after its own spike.
- Typing into the terminal on the user's behalf.
- A diff viewer. The card shows the request's own text; a change too long to show goes to the
  terminal.
- Picking which waiting request to answer first. The card shows the oldest; the others wait
  behind it (decision L9).
- Any change to phone approval's policy, protocol, pairing or its rule that a phone never
  approves a shell command.
- The fast-path hook (`bellhop-hook` with no argument, `bellhop-hook codex`): its code, its 3 s
  alarm and its "prints nothing, exits 0" contract are untouched.
- Reporting whether the waiter hook entry is present in the user's config (risk 6).
- New hook events. Every event this design needs is already installed, so roadmap D6 is not
  touched and no user sees an Update prompt.

## 3. Facts this design rests on

Measured on 2026-12-07 (Claude Code 2.1.337, Codex CLI 0.174.0; relay plan WP-R0). Treated as
facts.

| # | Fact |
|---|---|
| F1 | Allow is `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`. Deny adds a `message`. Codex fails closed on `interrupt`, `updatedInput` and `updatedPermissions`. |
| F2 | Claude: its own prompt stays visible and usable while the hook waits. Answering in the terminal does **not** end the hook; the hook runs on and its late `allow` is ignored. Empty output leaves Claude's prompt up. |
| F3 | Codex: its own prompt is **hidden** while the hook waits (the pane reads "Running hook"). The hook is SIGKILLed at its timeout. Empty output with exit 0 restores Codex's prompt in under 1 s. The `hooks.json` key is `timeout`. |
| F4 | Decided waits: Claude 300 s, Codex 120 s (`ApprovalCoordinator.expiry`, `:15`). Hook entry timeouts 320 s and 140 s (`Installer.swift:32`, `CodexInstaller.swift:19`); the waiter's own alarm 310 s and 130 s (`Await.swift:26`). |

Read in the code:

| # | Fact | Where |
|---|---|---|
| K1 | The waiter hook exists and is complete: it verifies that the peer is this user's own Bellhop executable and the only listener, sends one request line, and prints a verdict only for an exact `{"d":"allow"}` or `{"d":"deny"}` followed by EOF. | `Await.swift:29-57`, `:204-229` |
| K2 | The app can write exactly those two lines; "no answer" is a close with no bytes. | `DecisionServer.swift:225-226`, `:66-73` |
| K3 | The coordinator is phone-only today: no pairing ends the waiter at once (`:176`), the request id is made when the request is sealed for the phone (`:239`), the expiry timer starts at phone registration (`:264`), a changed pairing record ends every waiter (`:484`), and the socket listens only while phone approval is armed (`:481-489`). | `ApprovalCoordinator.swift` |
| K4 | A waiter ends without a decision only on expiry, a failed publish, a stream failure or the hook's EOF (`waiterGone`, audited `local_answer`). Nothing ends it when the session moves on. | `ApprovalCoordinator.swift:321-327` |
| K5 | The island takes the keyboard only when a click or the hot key opened it. A hover or a peek never takes keys. | `HotKey.swift:68-70`, `IslandController.swift:59`, `:1757` |
| K6 | Clicks are routed by the controller through a pure policy with a 0.25 s guard after an open; a double-click's second click never acts. | `InteractionPolicy.swift:25-42`, `Motion.swift:61` |
| K7 | An accessibility press calls the target's action directly and skips those guards. | `Targets.swift:86-104` |
| K8 | While the pointer is inside the open island, list rows keep their slot and height (`FrozenOrder`), so a row cannot grow a card under the pointer. Status notices are pinned above the list, outside it. | `IslandView.swift:117-140`, `:747-775` |
| K9 | The fast-path hook clips long strings (1,500 characters) before the app sees an event; the waiter sends `tool_input` whole up to 64 KB, else `"oversize":true`. | `BellhopHook/main.swift:81-90`, `Await.swift:84-111` |
| K10 | Codex adds the model's `description` to a request's `tool_input`, so a request never equals its tool event byte for byte. | `Session.swift:80-112` |
| K11 | `approve-install` / `approve-uninstall <agent>` add and remove only the waiter entry; `install` keeps one that exists; `uninstall` removes it. | `Installer.swift:444-549`, `CodexInstaller.swift:260-293` |

Not measured, with a spike in WP-A0 and a safe fallback each: a late `deny` after a terminal
answer; two requests waiting in one Claude session; a subagent's request; a Codex hold released
after some seconds. The design does not depend on how they fall.

## 4. Threat model

**What is protected.** That nothing runs on the Mac because of Bellhop unless the person at the
Mac chose it for that exact request. Local approval adds no new authority: the same person can
already allow the same request with one key in the terminal. So the threats are a decision the
person did not mean (a misclick, a swap, a stale card) and a decision made on false information
(a spoofed or disguised request).

**Out of scope, as for the terminal prompt itself.** A process running as the user can edit
`~/.claude/settings.json`, type into the terminal, or (with Accessibility access) press keys
anywhere. Local approval gives such a process nothing it lacks. Someone at the unlocked Mac can
answer the terminal as easily as the island.

| # | Threat | Handling |
|---|---|---|
| T1 | **A spoofed hook connection.** Any process of this user can connect to `decide.sock` and send a request line; the app cannot tell it from the real hook. | It gains nothing. A decision is written only to the connection that asked, and the card shows only what that same connection sent (L5). So a fake request can only ever be allowed back to the faker, and it cannot change what a real request's card says. A request is offered only for a live session of that agent that the store already shows (L6). At most 4 wait per session and 8 in all; more get no decision. The worst case is clutter, cleared by Deny or by expiry. |
| T2 | **A spoofed app.** A process answers the hook with `allow`. | Unchanged from the phone path and already reviewed (K1): the hook believes only this user's Bellhop executable beside it, holding the listener alone, checked before and after the reply. New here: the socket now also listens while local approval is on, with the same hardening. |
| T3 | **A request swapped under the pointer.** The card's request ends or is answered and the next takes its place as the click lands. | Arming (5.5): each request must be on screen, with its buttons in the same place, for one second before either button is a target. The target carries the request id, and the coordinator refuses an id that is no longer waiting. A double-click's second click and a held key never decide. |
| T4 | **Click-through on an island that opened by itself.** A hover, or a peek that appears as the request arrives, puts the island under a pointer already on its way to a click. | The buttons do not exist in a hover-opened island or a peek (L2). There the card reads "Click to answer"; that click only makes the island the user's (it takes the keyboard) and starts the arming second. |
| T5 | **A stale request.** Claude was answered in the terminal, but its hook is still waiting (F2). | The coordinator ends the request when the session moves on (5.2). Until the next event arrives a stale card can remain; its answer goes to a hook whose output Claude ignores (F2), and it can never reach a different request, because each hook process answers only its own invocation. Residual in risk 2. |
| T6 | **Two requests waiting in one session.** | Each has its own waiter, id and card content. One card at a time, oldest first, with "1 of 2". The second is armed afresh after the first is answered (T3). An end condition that cannot tell them apart ends the older one, which fails towards the terminal (5.2). |
| T7 | **A disguised request.** A prompt-injected agent writes a command that looks harmless in a one-line summary: a long line, trailing text after whitespace, control or bidirectional characters, or a soothing `description`. | The card draws the whole text, hard-wrapped, with control and format characters written out as escapes (5.4). It never shows the model's `description` for a known tool. What cannot be drawn in full cannot be allowed (L4). |
| T8 | **A reflex.** The same key that answers the terminal, or a stray Return, allows. | Allow is a chord, Command-Return; plain Return on a row still jumps to the terminal. Deny is Command-D, not Command-Delete, because Delete sits beside Return. Keys work only while the island holds the keyboard (K5) and the card is armed. |
| T9 | **VoiceOver.** The focused element changes under the VoiceOver cursor, or an accessibility press skips the guards (K7). | Section 5.10: accessibility presses of Allow and Deny get no exemption from arming or from the user-opened rule; each request's buttons are new elements named for their request; a change of request is announced and moves focus to the card's text. |
| T10 | **Asking forever.** With Codex the terminal cannot be answered while Bellhop holds the request (F3). | The 120 s wait stands (F4). The card's "Answer in Terminal" and a click on the session's row hand the request back at once (5.7). Quitting Bellhop hands back everything. |
| T11 | **The switch turned on behind the user's back** (`defaults write`). | It could only make cards appear; nothing decides without the user. The hook entry is also needed, and that needs write access to the user's config, which is already game over. |
| T12 | **The log leaks a command.** | The audit entry type already narrows every field to ids and labels (`RelayAudit.swift:97-140`); the new events use it unchanged (5.9). |

## 5. Design

### 5.1 One waiter, two channels

`ApprovalCoordinator` stays the only owner of a waiting hook and the only route to its
`finish`. Today it is built around the phone (K3). WP-A2 makes the waiter independent of the
phone and gives it two channels.

1. **Every waiter gets its identity up front.** `receive` parses the line by today's rules
   (`:529-544`, now also reading `agent_id`), then gives the waiter a request id (16 random
   bytes, as now) and one expiry deadline (F4) before either channel sees it. The same id names
   the request on the card, on the phone and in the audit log.
2. **Two channels may each take it.**
   - *Local*: if local approval is on for that agent and the rules of 5.3 pass, a `LocalRequest`
     joins the coordinator's ordered list and `onLocalChange` fires.
   - *Phone*: today's path, checking exactly what it checks now (a QR pairing, armed for the
     agent, the policy, away, the rate limits), then sealing and publishing under the same id.
   - A waiter that neither channel takes ends at once with no decision, as an ineligible request
     does today.
3. **A decision has exactly two sources**: a verified, signed reply for that id (unchanged), or
   `decideLocally(id, decision)` called by the island for a request that is in the local list.
   `allow` is refused there unless the request `canAllow` (5.4). The first source to decide
   wins; `conclude` already makes `finish` once-only (`:309-319`).
4. **Closing one channel never ends a waiter the other still holds.** A changed or removed
   pairing, a pause, a stream failure, a failed publish and a flood close only the phone channel.
   Turning the local switch off closes only the local channel. Today all of these end the waiter
   outright; that stays true whenever the other channel is not holding it.
5. **Ends of the waiter itself close both**: expiry, the hook's EOF, and the end conditions of
   5.2. Every one gives `finish(nil)` exactly once.
6. **The socket listens while either feature is on**: phone approval armed, or local approval on
   for any agent. A default install still never listens.

Phone bookkeeping is unchanged for a waiter the phone channel took: `finishApproval` once, the
30 s linger, and one `late` acknowledgement for a reply that arrives after the end.

`architect decided`: one coordinator with two channels, not a second coordinator beside it. Two
owners of one connection would need a third thing to guarantee "exactly one answer", and the end
conditions would be written twice.

### 5.2 End conditions (shared by both channels)

A waiting request ends with no decision, audited `local_answer`, when:

| Cause | Ends | Audit reason |
|---|---|---|
| `PostToolUse` or `PostToolUseFailure` for the same session, subagent and tool | The request whose input matches, else the oldest waiting request of that session, subagent and tool | `session_moved` |
| `Stop`, `StopFailure`, `Interrupt`, `UserPromptSubmit` or `SessionEnd` for the session | Every waiting request of that session | `session_moved` |
| `SubagentStop` for a subagent | That subagent's waiting requests | `session_moved` |
| The hook goes away (killed at its timeout, its own alarm, the agent quit) | That request, as today | `waiter_gone` |
| Codex only: presence flips from away to present | The **phone channel** of every Codex waiter; the waiter itself only if the island is not holding it | `returned` |
| The island hands a Codex request back (5.7) | That request | `handed_back` |
| The local switch goes off for the agent | The local channel of that agent's waiters | `switched_off` |

- The coordinator learns of session events through one new entry,
  `sessionMoved(agent:sessionID:agentID:event:tool:input:)`, fed from the event socket's handler
  in `App.swift` beside `store.ingest`. These are events the fast path already forwards, for both
  agents. A terminal denial reaches Bellhop as one of them (`PostToolUseFailure`, `Interrupt` or
  `Stop`); which one is recorded by spike S7, and all three end the request.
- **Matching a tool event to a request.** A `PermissionRequest` has no `tool_use_id`, the fast
  path clips long inputs (K9) and Codex adds `description` (K10), so byte equality is not
  available. The rule: the same session, the same `agent_id`, the same tool name; among those,
  the request whose input digest without `description` equals the event's; if none matches, the
  oldest. `architect decided`: both ways of being wrong are safe. Ending a request that is still
  open only removes its card, and the terminal prompt is still there (Codex shows it within 1 s,
  F3). Leaving one that was answered leaves a card whose answer the harness ignores (F2).
- **Presence.** `PresenceSource` only answers `isAway`. While at least one Codex request is on
  the phone channel, the coordinator asks again every 2 s through its injected `sleep`, and acts
  on the first "present". `architect decided`: no new system observers, and tests drive it with
  the clock they already have. A flip from present to away ends nothing.
- These are requirements 3 and 4 of the relay plan's WP-R7. **WP-A2 builds them** for both
  channels; phone package R7-3 no longer does (section 13).

### 5.3 Which requests are offered in the island

A request is offered locally when all of these hold. Any other request gets no local card and,
unless the phone channel takes it, no decision: the agent's own prompt handles it.

1. Local approval is on for the agent (5.8).
2. The session is a live session of that agent in the store.
3. The tool is not `AskUserQuestion` or `ExitPlanMode`.
4. Fewer than 4 requests of that session are already waiting locally.

Every other tool is offered, including shell commands, MCP tools, web requests and files outside
the project. An oversize request (K9) is offered for Deny only (5.4).

`architect decided`: **shell commands are approvable locally.** The phone rule exists because a
phone is a remote device that may be in someone else's hand, sees a reduced view, and no static
check of a command line held up. None of that applies at the Mac: the person is the one the
terminal prompt would ask, and the terminal lets them allow the same command with one key and a
shorter view of it. The local threats are a misclick and a disguised or swapped request, and
T3, T4, T7 and T8 answer those for every tool alike. Excluding shell would also leave the
feature without the request people get most. The phone rule does not change.

### 5.4 What the card shows

One pure function, `ApprovalDetail.render(tool:input:cwd:)`, builds everything on the card that
says **what is being allowed**, from the waiter's own request line and nothing else (L5):

| Part | Content |
|---|---|
| Question | `Allow <tool>?`, the tool's name as sent (an MCP tool as `server · tool`, as the row writes it today) |
| Where | `in <cwd>`, the working directory in full with the home folder written `~`, on up to two lines |
| Detail | A shell tool: the `command`, then any other key except `description` as `key: value`. `Edit`, `MultiEdit`: the file path, then each replacement as `-` and `+` lines, and "every occurrence" when `replace_all` is set. `Write`, `NotebookEdit`: the path, then the content as `+` lines. `apply_patch`: the patch as sent. `Read`, `Glob`, `Grep`, `WebFetch`, `WebSearch`: their path, pattern, URL or query and any other key. Anything else: the whole input as sorted, pretty-printed JSON. |

Rules for the detail, so that what is counted is what is drawn:

- **Hard-wrapped by the function, not by the view.** The text is cut into rows of at most
  `ApprovalDetail.columns` (72, checked in a test against the mono font's advance and the box
  width); a non-ASCII character counts two columns. The view draws one `Text` per row and never
  wraps or truncates. Newlines start a row. Nothing is collapsed, trimmed or elided.
- **Nothing invisible.** Every control character except newline, every Unicode format character
  (bidirectional overrides, zero-width joiners) and the line and paragraph separators are written
  as `\u{XXXX}`; a tab as `⇥`. Runs of spaces stay as they are.
- **The model's `description` is never shown for a known tool.** It is the agent's own account
  of its request, which is exactly what a prompt injection would write. For an unknown tool the
  whole input is shown, because its fields' meaning is unknown.
- **Complete or not allowable.** The request `canAllow` only when the working directory fits its
  two lines, the detail fits `ApprovalDetail.maxRows` (20) and the request was not oversize.
  Otherwise the card shows the first rows, the line "Too long to show here in full.", and offers
  **Deny** and **Answer in Terminal** only. The coordinator enforces the same flag (5.1 item 3),
  so no view bug can allow what was not drawn.

So a long command is shown in full by being drawn in full: the card grows by one 15 pt row per
line, up to 20 rows, and the list under it gives up the height. There is no "show more" step and
no scrolling inside the card. `architect decided`: a card that always shows everything has no
state in which Allow is visible beside hidden text; a scroll-to-the-end gate is easy to satisfy
without reading and hard to build in a panel that routes its own clicks.

Around that, as context and never as what is allowed, the card's first line shows the session's
harness mark with its state dot, its title and its harness label from the store, the queue
position ("1 of 2") and the time waiting.

### 5.5 When a decision counts

All of these, checked by the controller before it calls `decideLocally`, for a pointer click, a
key and an accessibility press alike:

1. **The island is the user's.** It was opened by a click or the hot key, or a hover-opened or
   peeked island was claimed by a click on the card. This is the state in which the panel may
   take the keyboard today (K5); the buttons are drawn only then.
2. **The card is armed.** The request at the head of the queue has been on screen in the
   expanded list view, with its buttons at the same frame, for `Motion.approvalArm` (1.0 s). The
   clock restarts when the request changes, when the island opens or is claimed, when the card's
   frame moves (a notice appears above it), and when the list view returns from settings, the
   finder or New Task. Until then the buttons are drawn at 40 % and are not targets, as a dimmed
   switch is not.
3. **The act is explicit and single.** A click on the button itself, or the chord. A click with
   a count above one does nothing; a key repeat does nothing.
4. **The id is still waiting.** The target and the key act on the request id the card was armed
   for; the coordinator refuses any other.

Keys, only while the island holds the keyboard and the list view is showing:

| Key | Does |
|---|---|
| Command-Return | Allow the card's request |
| Command-D | Deny the card's request |
| Return, digits, arrows, Delete, Esc, Command-F | What they do today. Return on a highlighted row still jumps to its terminal; Esc closes the island and decides nothing. |

The global hot keys (open the island; jump to the next waiting session) decide nothing. Opening
with the hot key and then pressing Command-Return is two presses a second apart at least.

A hover or a peek shows the card without buttons. In a peek the band beside the notch reads
"Click to answer", and a click anywhere on the peek opens the island as the user's (today a
click on a peek's row jumps; for a session with a waiting card it opens instead). In a
hover-opened island the card's foot reads "Click to answer" and the card is the target.

A list row clicked within the existing 0.25 s guard of the card appearing, disappearing or
changing height does nothing, because the list has just moved under the pointer.

`architect decided`: one second, for pointer and keys alike. It is the time to read one line,
the request has usually been waiting longer than that already, and one rule is easier to test
and to review than a rule per input. `architect decided`: user-opened only, at the cost of one
more click from a hover or a peek. It is the same condition that already gates the keyboard, so
the Safety rule can be one sentence.

### 5.6 After a decision

- The coordinator ends the waiter with the decision, the server writes its one line and closes,
  and the hook prints F1's output. Deny's message becomes "Denied in Bellhop" for both channels
  (WP-A3): the two reply lines stay the only two, and the hook cannot know which channel decided.
- The card leaves, or the next request takes its place and arms afresh.
- **The row stops asking.** The store learns that a permission was answered only from the next
  event, and for a long command that is its end. So `App.swift` tells the store on a local
  decision, and the session drops its oldest pending permission for that subagent and tool
  (WP-A4), returning the row to "working" at once. If the harness did not take the answer, its
  own prompt is still up and Claude's `permission_prompt` notification raises the row again
  within seconds. `architect decided`: matched by tool name and age, not by input, for the
  reasons in 5.2; a wrong match only mislabels a row until the next event and never changes
  what is allowed.

### 5.7 Claude Code and Codex

| | Claude Code | Codex |
|---|---|---|
| Wait before the request goes back unanswered | 300 s | 120 s |
| The terminal's own prompt while Bellhop waits | Visible and usable; first answer wins | Hidden ("Running hook") |
| Answered in the terminal | The hook is not told. The card stays until the session's next event (5.2), and its answer is ignored | Not possible while held |
| "Answer in Terminal" and a click on the session's row | Jumps to the terminal. The request keeps waiting, so either place can still answer | Hands the request back first (no decision; Codex's prompt returns within 1 s), then jumps |
| Presence returning | Nothing | Closes the phone channel; the card stays if the switch is on |
| At the hook's timeout | The hook's own alarm exits silently; the prompt is still up | SIGKILL, then Codex's prompt |
| Output | Bare `allow`; `deny` with a message | The same, the only shape Codex accepts |
| Settings copy | "Applies to sessions started from now on." | The same, and "While a request waits here, Codex hides its own prompt for up to 2 minutes." |

`architect decided`: the Codex switch is offered, off by default, with that sentence on the page
and the hand-back on the card. The cost is real, but it is the user's to choose, it is stated
where the switch is, and one click ends it.

### 5.8 The switch, the hook entry and opting in

**Where.** A second group on the Hooks page, under the two hook switches. `architect decided`:
the switch installs a hook entry in the user's config and has the same states as the hook rows
(running, failed, untrusted, restart needed), so it reuses that page's row, its confirm line and
its click guard. A page of its own would need a route, a root row and a tile colour for two
switches.

**Copy.**

| Place | Text |
|---|---|
| Group header | Allow and Deny in Bellhop |
| Row, off | `Claude Code` / `Off` (and `Codex` / `Off`) |
| Row, hooks off for that agent | `Needs Claude Code hooks`, switch dimmed and not a target |
| Confirm line, on | "Answer Claude Code's permission requests in Bellhop?" / "Adds a hook to Claude Code's settings. Nothing is ever allowed for you." **Cancel**, **Turn On** |
| Row, running | `Turning on…`, switch dimmed |
| Row, on | `On` |
| Row, failed | red dot, `Couldn't update Claude Code's settings`; the switch is back off |
| Row, Codex untrusted | amber dot, `Codex hasn't trusted the hook yet`, **Repair** |
| Group footer, always | "Bellhop shows the whole request and waits for your click. It never answers for you and never remembers an answer. Requests you don't answer here stay in the terminal." |
| Footer, an agent on | "Applies to sessions started from now on. Restart the ones already open." |
| Footer, Codex on | "While a request waits here, Codex hides its own prompt for up to 2 minutes. Click Answer in Terminal to bring it back." |

Only the switch is a target, as on the hook rows. On asks and off does not: on changes the
user's config and lets a click run a command; off only removes that.

**Where the setting lives.** Two booleans in `UserDefaults` (`localApproval.claude`,
`localApproval.codex`), default off, read through one small type that the coordinator and the
settings page are handed as closures. `architect decided`: it is a local preference like "Open
on hover", it grants nothing by itself (T11), and it must work without a phone pairing, so the
Keychain record is the wrong home. The phone files' "no `UserDefaults`" check is kept: the new
type lives outside `Approval*.swift`, `Relay*.swift` and `Phone*.swift`.

**The hook entry.** One entry serves both features, so one function owns it:
`ApprovalHooks.sync(agent)` runs `approve-install <agent>` when that agent's hooks are on and
local or phone approval is on for it, else `approve-uninstall <agent>`. It is called after the
local switch changes, after the agent's hooks switch changes and, from R7, after the phone switch
changes and on unpair. Turning local approval on: confirm, save the switch, run the sync, and
save it back off if the sync fails (for Codex an "installed, untrusted" result keeps it on and
shows Repair). Off: save first, so the island stops offering at once, then sync.

**What the installer changes.** No installer logic changes. The waiter entry and its timeouts
are the ones built for the phone path (K11, F4): a second `PermissionRequest` entry beside the
fast-path one, `bellhop-hook await` with `timeout` 320 for Claude and `codex-await` with
`timeout` 140 for Codex, placed last, with Codex's trust step. The fast-path entry keeps its 5 s.
WP-A3 only renames "phone approval" in the two messages those commands print.

**Existing users.** Nothing happens on upgrade: no entry is added, no socket listens, no Update
prompt appears. They opt in with the switch. Sessions already open keep the hooks they started
with. Uninstalling hooks removes the entry, as today.

### 5.9 Audit log

The same file, `relay-audit.jsonl`, with the same fields and the same narrowing (ids, labels and
the first 8 hex characters of the input digest; never a command, a path or a title).

| Event | When | Fields |
|---|---|---|
| `local_on`, `local_off` (new) | The switch changes | `agent` |
| `local_offered` (new) | A request joins the local list | `agent`, `sid`, `rid`, `tool`, `digest` |
| `local_decision` (new) | Allow or Deny was sent to the hook from the island | the same, `decision`, `ms` since offered |
| `approval_skipped` | A request local approval was on for is not offered | `reason`: `local_unknown_session`, `local_interaction_tool`, `local_session_cap` |
| `local_answer` | Ended with no decision (5.2) | `reason` as in 5.2's table |
| `expired` | The wait ran out | as today |

The coordinator writes all of them; `local_on` and `local_off` come from `localSettingChanged`
when an agent's value differs from the last one it read.

`architect decided`: a distinct `local_decision`, not `decision_delivered` with a flag. A
reviewer can then state the whole rule from the log: an `allow` reaches a hook only after
`reply_accepted` or `local_decision` for the same `rid`. An `allow` in the log means Bellhop sent
it; for Claude it does not prove the harness used it (risk 2).

### 5.10 VoiceOver and keyboard-only use

- The card is one accessibility group: "Permission request. `<session title>`, `<harness>`.
  Allow `<tool>`? In `<cwd>`.", then the detail as text that reads every row, with the escapes
  spoken as written.
- Deny and Allow are buttons labelled with their request: "Allow Bash, `<first row>`". They are
  new elements for each request, so the VoiceOver cursor cannot stay on a button while the
  request behind it changes.
- When the card's request changes, VoiceOver focus moves to the card's text (the existing
  `MovesVoiceOverHere`) and the change is announced.
- An accessibility press of Allow or Deny goes through the same four checks as a click (5.5).
  This is the one place a target does not take K7's exemption. While unarmed the buttons carry
  the disabled trait.
- "Click to answer" is a button; pressing it claims the island.
- Everything the pointer can do has a key: the hot key opens, Command-Return and Command-D
  decide, a highlighted row's Return goes to the terminal.
- Reduce Motion: arming changes opacity with no animation. Increase Contrast: the `Theme`
  levels already switch.
- A long request read aloud can outlast Codex's 120 s. The request then returns to Codex's own
  prompt; nothing is decided (risk 8).

### 5.11 Decisions

Each is `architect decided`.

| # | Decision | Why |
|---|---|---|
| L1 | Off by default, per agent, on the Hooks page; on asks first. | D1; 5.8. |
| L2 | Decisions only in an island the user opened; a hover or a peek shows the card without buttons. | T4. The condition already exists for the keyboard (K5). |
| L3 | A one-second arming delay per request, for clicks, keys and accessibility presses. | T3, T9. |
| L4 | The card draws the whole request; what does not fit can be denied, not allowed. | T7; D1's "shows the exact command". |
| L5 | Everything that says what is allowed comes from the waiter's request line; the store supplies only the title and the mark. | T1: the event socket is not authenticated, and a decision must match what its own connection asked. |
| L6 | A request is offered only for a live session of that agent. | T1, and a card needs a session to name. |
| L7 | Shell commands, MCP tools and files outside the project are approvable locally. | 5.3. |
| L8 | A pinned card above the list, not a row that grows. | K8: rows are frozen under the pointer. A fixed place also makes arming a statement about one frame. |
| L9 | One card, oldest first, no skipping. | A second control that changes which request the buttons mean is another way to swap a request under the pointer. The terminal (and for Codex, the hand-back) is the way round a request you want to leave. First follow-up if the owner finds the queue in the way. |
| L10 | Command-Return and Command-D. | T8. |
| L11 | "Deny" and "Allow". | The hooks' own words and the roadmap's; Deny sits left, Allow at the trailing edge as the primary button, as the kit's confirm lines do. |
| L12 | One neutral deny message for both channels. | 5.6; no third reply line on a protocol that is exact bytes. |
| L13 | After a decision the store is told, by tool name and age. | 5.6. |
| L14 | The setting lives in `UserDefaults`, behind closures. | 5.8. |
| L15 | `ApprovalHooks.sync` owns the waiter entry for both features. | Otherwise turning phone approval off would remove the entry local approval needs. |
| L16 | New audit events, same file and narrowing. | 5.9. |
| L17 | No auto-highlight, no auto-open and no sound of its own. | The existing peek, dot and sound already announce a waiting request. |

## 6. Mock-ups

ASCII at the island's proportions (560 pt wide). Everything is a `Theme` grey on black: titles
`text1`, activity `text2`, meta and hints `text3`; the card is a raised group (`fillRaised`), the
detail box is the black surface inside it, Deny is a `fillControl` button and Allow the kit's
small primary button (white, black text). The only hue is the amber state dot on the harness
mark, written `(*)`, and the header's needs-you dot. Builders' snapshots replace these.

**M1. The card, armed, in an island the user opened.**

```
+----------------------------------------------------------------------------+
|  5 sessions . 2 agents                        * 1 needs you    (Q)  (gear) |
|                                                                            |
|  +----------------------------------------------------------------------+  |
|  | [C](*)  Fix flaky retry test   Claude Code . bellhop             12s |  |
|  |         Allow Bash?                                                  |  |
|  |         in ~/Projects/bellhop                                        |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | npm test -- --filter RetryPolicy                               |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  |  |
|  +----------------------------------------------------------------------+  |
|                                                                            |
|  Needs you  1                                                              |
|  [C](*)  Fix flaky retry test   Claude Code . bellhop          permission  |
|          Allow Bash?                                                  12s  |
|          npm test -- --filter RetryPolicy                                  |
|                                                                            |
|  Working  1                                                                |
|  [X](o)  Notch hover feels slow   Codex CLI . gpt-6.2-sol         working  |
|          Editing IslandController.swift                               14m  |
+----------------------------------------------------------------------------+
```

**M2. The same card in its first second (and whenever it has just changed).** The buttons are at
40 % and are not targets.

```
|  |  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  |  |
|  |                                          `----- 40 % opacity -----'  |  |
```

**M3. A hover-opened island.** No buttons; the card is the target.

```
|  |  +----------------------------------------------------------------+  |  |
|  |  | npm test -- --filter RetryPolicy                               |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Answer in Terminal ->                              Click to answer  |  |
```

**M4. A long command, shown whole.** One row per line, no truncation; the list below gives up
the height.

```
|  | [C](*)  Seed the demo data   Claude Code . site                   4s |  |
|  |         Allow Bash?                                                  |  |
|  |         in ~/Projects/site                                           |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | python3 - <<'EOF'                                              |  |  |
|  |  | import json, pathlib                                           |  |  |
|  |  | rows = json.loads(pathlib.Path("seed.json").read_text())       |  |  |
|  |  | for r in rows:                                                 |  |  |
|  |  |     pathlib.Path("out", r["name"]).write_text(r["body"])       |  |  |
|  |  | EOF                                                            |  |  |
|  |  | run_in_background: false                                       |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  |  |
```

**M5. Too long to show.** No Allow.

```
|  | [C](*)  Regenerate fixtures   Claude Code . bellhop               9s |  |
|  |         Allow Write?                                                 |  |
|  |         in ~/Projects/bellhop                                        |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | Tests/Fixtures/sessions.json                                   |  |  |
|  |  | + {                                                            |  |  |
|  |  | +   "sessions": [                                              |  |  |
|  |  |   (17 more rows of the first 20)                               |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Too long to show here in full.                                      |  |
|  |                              [ Deny ⌘D ]  [ Answer in Terminal -> ]  |  |
```

**M6. An edit, and a hidden character written out.**

```
|  |         Allow Edit?                                                  |  |
|  |         in ~/Projects/bellhop                                        |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | Sources/Bellhop/Motion.swift                                   |  |  |
|  |  | - static let dwell: TimeInterval = 0.12                        |  |  |
|  |  | + static let dwell: TimeInterval = 0.08\u{200B}                |  |  |
|  |  +----------------------------------------------------------------+  |  |
```

**M7. Two waiting.** The count sits with the time; the second arms after the first is answered.

```
|  | [C](*)  Fix flaky retry test   Claude Code . bellhop    1 of 2 . 12s |  |
```

**M8. Codex.** The same card; the link hands the request back before it jumps.

```
|  | [X](*)  Notch hover feels slow   Codex CLI . gpt-6.2-sol         31s |  |
|  |         Allow shell?                                                 |  |
|  |         in ~/Projects/bellhop                                        |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | swift build -c release                                         |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  |  |
```

**M9. The peek, for a session with a card.** A click anywhere opens the island as the user's.

```
        +------------------------------------------------------------+
        |  Permission              (notch)            Click to answer |
        |                                                            |
        |  [C](*)  Fix flaky retry test   Claude Code . bellhop      |
        |          Allow Bash?                                       |
        |          npm test -- --filter RetryPolicy                  |
        |               ------------------------------               |
        +------------------------------------------------------------+
```

**M10. Settings, Hooks page.** Off; asking; on with Codex on.

```
  <  Hooks                                    <  Hooks
  +--------------------------------------+    +--------------------------------------+
  | [C] Claude Code               ( on ) |    | [C] Claude Code               ( on ) |
  |     Installed                        |    |     Installed                        |
  |--------------------------------------|    |--------------------------------------|
  | [X] Codex                     ( on ) |    | [X] Codex                     ( on ) |
  |     Installed and trusted            |    |     Installed and trusted            |
  +--------------------------------------+    +--------------------------------------+
  Allow and Deny in Bellhop                   Allow and Deny in Bellhop
  +--------------------------------------+    +--------------------------------------+
  | Claude Code                   ( off )|    | Claude Code                   ( off )|
  | Off                                  |    | Off                                  |
  |--------------------------------------|    | Answer Claude Code's permission      |
  | Codex                         ( off )|    | requests in Bellhop?                 |
  | Off                                  |    | Adds a hook to Claude Code's         |
  +--------------------------------------+    | settings. Nothing is ever allowed    |
  Bellhop shows the whole request and         | for you.       [ Cancel ] [ Turn On ]|
  waits for your click. It never answers      |--------------------------------------|
  for you and never remembers an answer.      | Codex                         ( off )|
  Requests you don't answer here stay in      | Off                                  |
  the terminal.                               +--------------------------------------+

  Allow and Deny in Bellhop
  +--------------------------------------+
  | Claude Code                   ( on ) |
  | On                                   |
  |--------------------------------------|
  | Codex                         ( on ) |
  | On                                   |
  +--------------------------------------+
  Bellhop shows the whole request and waits for your click. It never answers
  for you and never remembers an answer. Requests you don't answer here stay
  in the terminal.
  Applies to sessions started from now on. Restart the ones already open.
  While a request waits here, Codex hides its own prompt for up to 2 minutes.
  Click Answer in Terminal to bring it back.
```

A failed row carries a red dot beside grey words; an untrusted Codex row an amber dot and
**Repair**. No text is tinted.

## 7. Interfaces between packages

Names and shapes the packages build against. Bodies are the builders'.

| Owner | Interface |
|---|---|
| WP-A1 | `struct ApprovalDetail { let question: String; let directory: [String]; let rows: [String]; let complete: Bool }` with `static func render(tool:input:cwd:oversize:) -> ApprovalDetail`, `static let columns`, `static let maxRows`. |
| WP-A1 | `struct LocalRequest: Identifiable, Equatable { id (the request id), agent, sessionID, agentID?, tool, cwd, detail, offeredAt; var canAllow: Bool }`. |
| WP-A1 | `enum LocalApprovalRules { static let excludedTools; static let sessionCap = 4; static func refusal(tool:sessionKnown:waitingInSession:) -> String? }` (the audit reason, or nil when offered). |
| WP-A1 | `struct ApprovalArming` : pure; `mutating func shown(id:frame:at:)`, `func isArmed(id:at:) -> Bool`, `static let delay`. |
| WP-A1 | `struct LocalApprovals { var requests: () -> [LocalRequest]; var decide: (String, ReplyDecision) -> Bool; var handBack: (String) -> Void }` : the seam the island holds. Default: no requests, refuses everything. |
| WP-A2 | On `ApprovalCoordinator`: init gains `local: (String) -> Bool`, `sessionKnown: (String, String) -> Bool`, `onLocalChange: ([LocalRequest]) -> Void`, `onLocalDecision: (LocalRequest, ReplyDecision) -> Void`, each with a default that leaves today's behaviour. `var localRequests`, `func decideLocally(_:_:) -> Bool`, `func handBack(_:)`, `func localSettingChanged()`, `func sessionMoved(agent:sessionID:agentID:event:tool:input:)`. |
| WP-A4 | `SessionStore.permissionAnswered(sessionID:agentID:tool:)`. |
| WP-A5 | `IslandController.approvals: LocalApprovals`, `func approvalsChanged()`; target `IslandTarget.approval(ApprovalAction)` with `.allow(id)`, `.deny(id)`, `.claim`, `.terminal(id)`; `KeyAction.allow`, `.deny`. |
| WP-A6 | `enum LocalApprovalSetting { static func isOn(_ agent:) ; static func set(_:agent:) }`; `struct ApprovalHooks { func sync(_ agent:, completion:) }` behind a protocol, taking "hooks on", "local on" and "phone on" as closures. |

## 8. Work packages

Builders are Sonnet, each in its own worktree from the feature branch `feat/notch-approvals`
(cut from a fresh `origin/main`). Every package ends with `swift build -c release` at zero
warnings as well as its own command. Builders run the focused commands below; one session runs
the full `scripts/test.sh`, and no more than two test runs go at once (`AGENTS.md`).

```
A0 (spikes, lead)
A1 --+--> A2 --------------+
     +--> A5 --> A6 -------+--> A7 --> security review --> grade
A3 ------------------------+
A4 ------------------------+
```

Wave 1 in parallel: A1, A3, A4. Wave 2 in parallel: A2, A5. Then A6, then A7. Packages in the
same wave own disjoint files. A5 and A6 share `IslandController.swift` and `Snapshot.swift`, and
A3 and A7 share `ApprovalEndToEndTests.swift`, so each pair is a sequence.

**Overlap with other open work.** `IslandController.swift`, `IslandView.swift`,
`Snapshot.swift` and the settings files are also edited by PR #49, the model picker's panel
package and phone packages R7-4 and R7-5. A5 and A6 start from a `main` that holds whichever of
those has merged, and none of them is built beside A5 or A6 in the same files.
`ApprovalCoordinator.swift` is also R7-3's (the practice request): **A2 merges first** and R7-3
builds on it.

### WP-A0: spikes (the lead; no production code, scratch only)

Run the way S2 and S5 were: a scratch project with a project-local settings file, or a temporary
`CODEX_HOME`, never a real home. Results go into section 3 of this plan.

| # | Question | Pass | If not |
|---|---|---|---|
| S7 | Claude: after a terminal Allow of a long-running command, is a late `deny` ignored like a late `allow`? Which event does a terminal Deny produce? | The command keeps running and the turn is not blocked; the event is one of 5.2's | If a late `deny` has any effect: a Claude card is removed when its session's row leaves "needs you" for any reason, and risk 2 is rewritten |
| S8 | Claude: two tool calls that both need permission. Do both hooks run at once, and is a hook `allow` for the second honoured while the first's prompt is showing? | Recorded either way | None needed: the queue handles one or many. If the second is not honoured, 5.3 gains "one local request per session" |
| S9 | Claude: a subagent's request. Does it carry `agent_id`, and is a hook `allow` honoured? | Both yes | Requests with an `agent_id` are not offered |
| S10 | Codex: a hook that waits 20 s and then exits 0 with no output. Does Codex's prompt return within 1 s, as it did for an immediate exit? | Yes | The hand-back copy says how long it takes; the 120 s stands |

### WP-A1: what a request shows (pure, new files only)

- **Owns:** new `Sources/Bellhop/LocalApproval.swift`, new
  `Tests/BellhopTests/LocalApprovalTests.swift`.
- **Depends on:** nothing.
- **Spec.** Sections 5.3, 5.4 and the arming rule of 5.5, as the pure types of section 7. No
  I/O, no `UserDefaults`, no view. `render` never throws and never drops text: input it cannot
  read as the known shape of its tool falls back to the JSON form.
- **Tests.** One case per tool family in 5.4's table, positive and malformed. A shell command
  with a second line, a 500-space run before a tail, a tab, an ESC, a right-to-left override, a
  zero-width space and a U+2028: each appears, escaped where 5.4 says, and the tail is in the
  rows. `description` is absent for `Bash` and present for an unknown tool. Wrapping: 72 ASCII
  characters are one row, 73 are two; a non-ASCII character counts two; `columns` times the mono
  font's advance fits the box width. `complete` is false at 21 rows, for an oversize request and
  for a working directory longer than two lines, and true at 20. `refusal` for each rule of 5.3
  and for the fifth request of a session. Arming: not armed before the delay, armed at it, and
  restarted by a new id, a moved frame and a re-show.
- **Acceptance:** `scripts/test.sh unit --filter LocalApproval`.

### WP-A2: the shared waiter, the local channel, the end conditions, the audit events

- **Owns:** `Sources/Bellhop/ApprovalCoordinator.swift`, `Sources/Bellhop/RelayAudit.swift`,
  `Tests/BellhopTests/ApprovalCoordinatorTests.swift`, `Tests/BellhopTests/ApprovalFixtures.swift`,
  `Tests/BellhopTests/RelayAuditTests.swift`.
- **Depends on:** A1.
- **Spec.** Sections 5.1, 5.2 and 5.9. The new init parameters default to "local approval off",
  so `App.swift` compiles unchanged until A7. Every existing coordinator test passes with no
  change to what it expects: with the defaults the behaviour is today's, byte for byte. The
  coordinator stays free of `UserDefaults`.
- **Tests** (injected clock and sleep; no wall-clock waits).
  - Local only, no pairing: a request is offered; `decideLocally` allow and deny each reach
    `finish` once; an unknown id, a second call and an allow on a request that cannot be allowed
    are refused and `finish` is not called.
  - Not offered: switch off, unknown session, each excluded tool, the fifth in a session; each
    ends unanswered with its audit reason.
  - Both channels: a local decision ends the phone entry (a later valid reply gets no decision
    and one `late` acknowledgement); a phone reply removes the local request; each of pause,
    unpair, a changed record, a stream failure, a failed publish and a flood leaves a locally
    held waiter waiting and ends one that is not; the local switch going off leaves a phone-held
    waiter waiting.
  - End conditions, for a Claude and a Codex request each: every event of 5.2 ends the right
    request once with `local_answer` and its reason; an event for another session, another
    subagent or another tool ends nothing; with two requests for one tool the matching input is
    ended, and with no match the older; `finishApproval` is called once for a phone-admitted one.
  - Presence: away to present closes the phone channel of Codex waiters and of no Claude waiter;
    a Codex waiter the island holds stays; present to away ends nothing; the poll stops when no
    Codex request is on the phone channel.
  - Listening: on while phone is armed or any local switch is on; off when neither.
  - Audit: `local_offered`, `local_decision`, `local_on`, `local_off` and each reason encode
    with the existing narrowing; a command or a path passed in any field does not reach the line.
- **Acceptance:** `scripts/test.sh unit --filter 'ApprovalCoordinator|ApprovalPending|RelayAudit|DecisionServer'`.

### WP-A3: the hook's wording

- **Owns:** `Sources/BellhopHook/Await.swift`, `Sources/BellhopHook/CodexInstaller.swift`,
  `scripts/test-hook.sh`, and the deny constant in `Tests/BellhopTests/ApprovalEndToEndTests.swift`.
- **Depends on:** nothing.
- **Spec.** The deny message reads "Denied in Bellhop". The two lines `approve-install codex`
  prints say "approval hook", not "phone approval hook". Nothing else in the waiter or the
  installers changes: not the peer check, the reply rule, the alarms or the timeouts.
- **Tests.** `scripts/test-hook.sh`: the exact new deny JSON for `await` and `codex-await`; every
  existing "no answer" mode still prints nothing; `approve-install` still writes `timeout` 320
  and 140 and leaves the fast-path entries byte-identical; with `BELLHOP_AWAIT_ALARM` shortened,
  a waiter the fake app never answers exits 0 with empty output for both agents.
- **Acceptance:** `swift build --product bellhop-hook && scripts/test-hook.sh`, and
  `scripts/test.sh unit --filter ApprovalEndToEnd`.

### WP-A4: the row after an answer

- **Owns:** `Sources/Bellhop/Session.swift`, `Sources/Bellhop/SessionStore.swift`, new
  `Tests/BellhopTests/PermissionAnsweredTests.swift`.
- **Depends on:** nothing.
- **Spec.** Section 5.6. `permissionAnswered` drops the oldest pending permission of that
  session and subagent whose tool has that name (or the oldest permission raised by a
  notification, which has no tool), then settles the phase. It touches nothing else: no tool
  receipt is recorded, so the real `PostToolUse` is applied as it is today.
- **Tests.** A waiting row returns to working; with two pending, one remains and the row still
  asks; another tool's name, another subagent and an unknown session change nothing; a question
  or a plan is never dropped; a later `PostToolUse` for the same call changes nothing further; a
  later `permission_prompt` notification raises the row again. Claude and Codex fixtures (Codex
  from `CodexPermissionMatchTests`' builders).
- **Acceptance:** `scripts/test.sh unit --filter 'PermissionAnswered|CodexPermissionMatch|Attention|SessionTests'`.

### WP-A5: the card in the island

- **Owns:** new `Sources/Bellhop/ApprovalCardView.swift`, `Sources/Bellhop/IslandView.swift`,
  `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/Targets.swift`,
  `Sources/Bellhop/HotKey.swift`, `Sources/Bellhop/InteractionPolicy.swift`,
  `Sources/Bellhop/Motion.swift`, `Sources/Bellhop/Snapshot.swift`,
  `Tests/BellhopTests/InteractionPolicyTests.swift`, `Tests/BellhopTests/KeyboardTests.swift`,
  new `Tests/BellhopTests/ApprovalCardTests.swift`, `docs/screens/17-approval-*.png`.
- **Depends on:** A1.
- **Spec.** Sections 5.4 (the view), 5.5, 5.7's island column, 5.10 and mock-ups M1 to M9.
  - The card sits between the status notices and the list, outside the scrolling list, and its
    height is one function in `Metrics` used by the view, the panel frame and the list's maximum.
    It is not drawn in settings, the finder or New Task.
  - The controller holds `approvals` and shows the head of `requests()`. It tracks whether the
    island is the user's, feeds `ApprovalArming`, and runs one timer to redraw when the card
    arms.
  - `.approval(.allow)` and `.deny` call `decide` only after the four checks of 5.5, on every
    path into `perform`, the accessibility action included. `.claim` promotes a hover-opened
    island as opening settings does today (`IslandController.swift:1595`). `.terminal` jumps, and
    for a Codex session hands back first. A click on a Codex session's row with a waiting card
    does the same.
  - Keys: `KeyPolicy.action` maps Command-Return and Command-D; nothing else changes meaning.
  - The peek for a session with a card: the band's hint, and the whole peek opens.
  - Snapshots: one per mock-up M1 to M9, plus a long session title, a real notch fixture, the
    menu-bar presentation (#42) and Increase Contrast for M1. No provider logos.
- **Tests.**
  - Policy (pure): Allow and Deny each perform only when user-opened and armed; not in a
    hover-opened island, a peek, the first second, after the request changed, after the frame
    moved, on a second click, on a key repeat, or for an id that is not the card's; a list row
    clicked inside the guard after the card's height changed does nothing.
  - Keys: Command-Return and Command-D map to allow and deny; Return, Command-Delete, Option- and
    Control-Return, digits and letters do not; neither acts while the panel is not key, while
    settings, the finder or New Task is open, or while a text field has focus.
  - Controller, with a fake `LocalApprovals`: a decision calls `decide` once with the card's id;
    a refused `decide` leaves the card; "Click to answer" claims and does not decide; the
    accessibility action is refused while unarmed; Codex row click and "Answer in Terminal" call
    `handBack` then jump, Claude's only jump; no card and no change in behaviour when `requests`
    is empty (the default seam), which every existing island test exercises.
  - Layout: the card's height for 1, 3 and 20 rows and for the too-long form; the panel frame
    and hit targets agree with it.
- **Acceptance:** `scripts/test.sh unit --filter 'ClickPolicy|KeyPolicy|ControllerKeyboard|ApprovalCard|PanelGeometry|RowLayout'`;
  then the `bellhop-snapshots` skill: render with `Bellhop --snapshot <dir>`, open every new and
  changed shot, and say what each shows.

### WP-A6: the switch

- **Owns:** new `Sources/Bellhop/LocalApprovalSettings.swift` and new
  `Tests/BellhopTests/LocalApprovalSettingsTests.swift`; `Sources/Bellhop/SettingsTypes.swift`,
  `Sources/Bellhop/SettingsModel.swift`, `Sources/Bellhop/SettingsMenuView.swift`,
  `Sources/Bellhop/SystemSettings.swift`, `Sources/Bellhop/SettingsView.swift`,
  `Tests/BellhopTests/SettingsMenuViewTests.swift`, `Tests/BellhopTests/SystemSettingsTests.swift`,
  `Tests/BellhopTests/SettingsClickGuardTests.swift`, `docs/screens/settings-hooks-*.png`; and,
  after A5 has merged into the feature branch, further edits to
  `Sources/Bellhop/IslandController.swift` and `Sources/Bellhop/Snapshot.swift`.
- **Depends on:** A5 (same files, so a sequence).
- **Spec.** Section 5.8 and mock-up M10. The setting type and `ApprovalHooks` (run through the
  existing detached runner, behind a protocol so tests use a fake; `Hooks.run` is not edited).
  The second group on the Hooks page, its confirm line with the click guard the hook question
  has, the arrows reaching the new rows, and the page's height for every state with no clipped
  footer. Turning an agent's hooks off or on calls `sync`.
- **Tests.** Off by default and after an upgrade with no stored value. On: confirm, save, sync;
  a non-zero exit writes it back off and shows the failed row; a Cancel and a click inside the
  guard never write it on. Off: saved before the sync runs. With the agent's hooks off the switch is not a target.
  `sync` installs when hooks are on and local or phone is on, and uninstalls otherwise (all eight
  combinations). Codex's untrusted exit shows Repair. Tests run under `BELLHOP_HOME` and a
  private defaults suite and never touch the real config.
- **Acceptance:** `scripts/test.sh unit --filter 'LocalApprovalSettings|SettingsMenuView|SystemSettings|SettingsClickGuard|SettingsModel'`;
  the Hooks shots rendered and looked at;
  `rg -n "UserDefaults" Sources/Bellhop/Relay*.swift Sources/Bellhop/Phone*.swift Sources/Bellhop/Approval*.swift Sources/Bellhop/DecisionServer.swift`
  prints nothing.

### WP-A7: wiring, end to end, docs

- **Owns:** `Sources/Bellhop/App.swift`, `Tests/BellhopTests/ApprovalEndToEndTests.swift`,
  `README.md`, `docs/TODO.md`, `AGENTS.md` (section 12, once the owner has approved the wording).
- **Depends on:** A2, A3, A4, A5, A6.
- **Spec.** `makeApprovalPath` hands the coordinator the setting, the store's "live session of
  this agent" and the two callbacks; `onLocalChange` reaches the island, `onLocalDecision` reaches
  `permissionAnswered`; the event socket's handler also calls `sessionMoved`; the settings page
  gets `localSettingChanged`. README: a section "Allow and Deny in the notch" with how to turn it
  on, the keys, what is never done for you, the Codex sentence, and the limits in risks 2 and 6.
  `docs/TODO.md`: the on-device checks of 9.3.
- **Tests** (`ApprovalEndToEndTests`: the real `bellhop-hook` against the real `DecisionServer`
  built by `makeApprovalPath`, temp homes, `BELLHOP_AWAIT_ALARM` shortened). For `await` and
  `codex-await` each: local allow prints the exact allow JSON; local deny the exact deny JSON;
  hand-back, each end condition, expiry, the switch going off and the app side stopping each
  print nothing and exit 0; with the switch off and no pairing the hook cannot connect; an
  excluded tool and an unknown session print nothing; the store is told after a decision and not
  after any other end; with both channels on, the first decision wins and the hook prints once.
- **Acceptance:** `scripts/test.sh unit --filter ApprovalEndToEnd`, then the full
  `scripts/test.sh` twice (A2 and A5 touch timing) and `scripts/gate.sh`.

### After the last package

One Opus reviewer who built none of it gets the diff, this plan and the playbook, with a security
brief: try to get `allow` to a hook without a click on Allow or Command-Return in a user-opened,
armed island; try through a hover, a peek, a double-click, a held key, the accessibility action,
a request that changed, a card that moved, a stale id, an oversize or too-long request, an
excluded tool and a switch that is off; try to make the card show anything its own connection did
not send, or hide anything it did; try to make the app write anything to `decide.sock` but the
two lines; try to get a command, a path or a title into the audit log; try to end the wrong
waiter, or the right one twice; and check that with both switches off nothing listens and every
existing test passes unchanged. No high finding may be open at merge (D1).

## 9. Test plan

### 9.1 By output path

| Path | Positive | Negative |
|---|---|---|
| Claude, Allow | Click and Command-Return each send `allow`; the hook prints F1's JSON; the row returns to working | Every refusal in A5's policy tests; nothing is sent |
| Claude, Deny | Click and Command-D each send `deny` with "Denied in Bellhop" | The same refusals |
| Claude, no decision | Each end condition, expiry, the hook leaving, the switch off: empty output, exit 0 | An event for another session or tool ends nothing |
| Codex, Allow and Deny | The same through `codex-await`, bare shape only | No `updatedInput`, `updatedPermissions` or `interrupt` is ever written (the server has only two lines) |
| Codex, hand back | Row click and "Answer in Terminal" end the request unanswered, then jump | Claude's row click does not end its request |
| Codex, presence | Away to present closes the phone channel | An island-held Codex waiter stays; a Claude waiter is untouched |
| Both channels | Local first: the phone reply is `late`. Phone first: the card leaves | Closing one channel does not end the other |
| Not offered | Each rule of 5.3, with its audit reason | A request for an agent whose switch is off never reaches the island |
| The card | Each tool family, 1 to 20 rows, escapes, the queue count | 21 rows, oversize and a long directory offer no Allow |
| Hover and peek | "Click to answer" claims; the peek opens | No button target exists before the claim |
| VoiceOver | Buttons named for the request; focus moves on change | An accessibility press while unarmed is refused |
| The switch | Confirm, save, sync, on; off saves first | A failed sync writes it back off; Cancel, hooks off, the guard |
| Hook entry | `sync` over all eight combinations; timeouts 320 and 140 | The fast-path entries are byte-identical; no entry without a switch |
| Audit | Each new event and reason | No command, path or title in any line |
| Default install | Both switches off: no socket, no entry, no card | Every existing test passes with no changed expectation |
| Snapshots | Every state in M1 to M10 has a committed shot | No provider logo; no shot of a real request |

### 9.2 Harnesses and gates

Both harnesses carry the feature: Swift Testing (`scripts/test.sh unit --filter …` per package,
with the real hook binary in `ApprovalEndToEndTests`) and `scripts/test-hook.sh` (the hook binary
against the fake app, for `await` and `codex-await`). No test waits on the wall clock: clocks and
sleeps are injected, and the hook's own alarm is shortened only through `BELLHOP_AWAIT_ALARM`
under `BELLHOP_HOME`. No test touches a real `~/.claude`, `~/.codex` or support directory.

Gates: `swift build -c release` with zero warnings; `scripts/test.sh` green twice with a non-zero
test count; `scripts/gate.sh`; snapshots rendered and each changed image opened; hosted CI green
on the exact head; the security review with no high finding.

### 9.3 On the owner's Mac (after install; recorded in the queue item)

No test can show these, and each is unverified until done:

1. Claude: switch on, new session, a Bash request. Open the island with the hot key, wait for the
   buttons, Command-Return. The command runs and the pane says a hook allowed it.
2. Claude: Deny from the island; the model is told "Denied in Bellhop".
3. Claude: answer in the terminal while the card is up; the card leaves when the tool finishes.
4. Codex: the same three, and "Answer in Terminal" brings Codex's prompt back within a second.
5. Hover-open and a peek: no buttons until the card is clicked.
6. VoiceOver: the card reads the whole command; Allow is refused in the first second; a second
   request is announced.
7. Switch off: a new session's requests show no card.

## 10. Risks

| # | Risk | Handling |
|---|---|---|
| 1 | The coordinator is reviewed security code and A2 restructures it. | The defaults keep today's behaviour and every existing test must pass unchanged; the invariants of 5.1 each have a test; the security review reads A2 first. |
| 2 | **A stale Claude card.** After a terminal Allow of a long command, the card stays until the command ends or 300 s pass. A click then sends an answer Claude ignores (F2), the card leaves, and the log holds a `local_decision` the harness never used. A Deny there does not stop the running command. | Stated in the README. The card cannot affect any other request. S7 checks the deny case. No hook event exists between the terminal answer and the tool's end, so there is nothing sooner to end it on. |
| 3 | Codex hides its own prompt for up to 120 s while Bellhop holds a request; a user who did not see the island is stuck looking at "Running hook". | Off by default; stated beside the switch; the existing peek, dot and sound; one click hands back; quitting Bellhop hands back. |
| 4 | An end condition ends the wrong one of two same-tool requests. | Fails towards the terminal either way (5.2). |
| 5 | The arming second, or the extra click from a hover, feels slow. | One constant and one rule, both decided here on the safe side. Loosening either is a Safety change and the owner's. |
| 6 | The waiter entry is removed by hand, or its session predates the switch: the switch reads On and no card appears. | The terminal still asks, so nothing is lost. The footer says "sessions started from now on". Off and on restores the entry. A status check for the entry is a follow-up. |
| 7 | The card's height takes room from the list on a small or no-notch display. | The card is capped at 20 rows; A5 renders the menu-bar presentation and a long request. |
| 8 | A VoiceOver user cannot hear a long request within Codex's 120 s. | The request returns to Codex's own prompt undecided. Stated in the README. |
| 9 | `PermissionRequest` hooks now run for up to 300 s in every session of an agent whose switch is on, also when the user answers in the terminal. | S2 showed a waiting hook does not block Claude's turn; the end conditions release it at the session's next event. |
| 10 | A5 and A6 edit the most contended files in the repo while other work is open. | Sequenced through the feature branch and `main` (section 8); never built beside another package in the same files. |
| 11 | Main-actor tests starve under the full parallel run. | No wall-clock waits; the full gate twice, not a filtered run. |
| 12 | A newer Claude Code or Codex changes what S2 and S5 measured. | Every unknown falls to "no decision". The on-device checks of 9.3 are repeated when a harness's hook behaviour changes. |

## 11. Open decisions

Everything in section 5 is `architect decided` where marked. These two are not.

| # | Decision | Marked |
|---|---|---|
| H1 | The wording of the new `AGENTS.md` Safety rule (section 12). Safety rules change only with the owner, and this one defines what "explicit" means for every later change to this feature. | **needs Hunter**. Recommended: the text in section 12 as written. Until it is approved, A7 leaves `AGENTS.md` alone and the feature does not merge. |
| H2 | Which release carries it. Roadmap D8 puts the pilot after 0.2.0 "with X1 in the build if it is ready"; the owner's rule holds 0.2.0 for the onboarding and install work. | **needs Hunter**. Recommended: not 0.2.0. Ship it in the release after, once the checks of 9.3 are done on the owner's Mac. |

## 12. The proposed `AGENTS.md` change

Not applied by this plan's PR. WP-A7 applies it in the feature's PR once H1 is decided.

```diff
 - **Phone approval is opt-in and never auto-allows.** It is off by default. Anything other than a
   verified, signed `allow` produces no decision, and shell commands are never approvable remotely.
+- **Local approval is opt-in and never auto-allows.** Allow and Deny in the island are off by
+  default, per agent. Bellhop sends `allow` to a hook only for a click on Allow or Command-Return,
+  in an island the user opened by a click or the hot key, for a request whose tool, working
+  directory and whole command or change have been on screen and unmoved for a second. No global
+  shortcut, hover, peek, timer, rule, default or remembered answer ever decides, and an
+  accessibility press gets no exemption. A request that cannot be shown in full can be denied,
+  never allowed. Bellhop sends only the bare `allow` or `deny`: never `updatedInput`,
+  `updatedPermissions` or `interrupt`. Every other end produces no decision and leaves the request
+  with the agent's own prompt. Shell commands are approvable here because the person is at the
+  Mac; they stay unapprovable from the phone.
```

## 13. What this changes in the phone plans

For the owner of relay R7 to fold into those documents; this plan edits neither.

- **The end conditions move here.** Relay WP-R7's "End conditions added after S2 and S5"
  (requirements 3 and 4) and the matching bullet and tests in the phone UX plan's WP-R7-3 are
  built by WP-A2, for both channels. R7-3 keeps its `PhoneNotifications` members and the practice
  request, and builds the practice request on A2's coordinator.
- **Presence closes a channel, not always a waiter.** With local approval on for Codex, a return
  to the Mac ends the phone request and leaves the card.
- **The waiter entry has one owner.** R7-3's `PhoneApprovalHooks` is replaced by A6's
  `ApprovalHooks.sync`; R7-4 (unpair) and R7-5 (the phone switch) call `sync` and never
  `approve-uninstall` directly, or turning phone approval off would break local approval.
- **The deny message** is "Denied in Bellhop" for both (relay 3.7 step 6).
- **The socket** listens while either feature is on (relay 3.7, 5.1.4 D2).
- **The audit log** gains the events of 5.9, and `local_answer` gains a `reason` (relay 3.11).
- **Acknowledgements are unchanged.** A request ended at the Mac is not announced to the phone;
  a reply that arrives afterwards gets its one `late`, as today. Whether the phone page should be
  told sooner stays R7-3's question.
