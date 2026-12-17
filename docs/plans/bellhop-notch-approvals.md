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
  explicit click on the button, or Command-Return (Allow) / Command-D (Deny) once the pointer,
  keyboard focus or VoiceOver focus has moved to the card. Someone who uses only the keyboard or
  only VoiceOver can decide. Plain Return never decides. The decision is bound to the request id
  the card was armed for. No global shortcut, timer, default or remembered answer decides.
  Bellhop only ever sends the bare `allow` or `deny`.
- **Never allow what was not shown.** The card prints every field of the request. Only an
  allowlist of characters is drawn as itself; everything else is an escape. Rows are wrapped by
  measured width in the real font, and a request that does not fit whole inside its box can be
  denied or answered in the terminal, not allowed.
- **One queue per session, and a way out that is not a decision.** One card is open; other
  sessions' requests are one-line stubs the user can open. "Answer in Terminal" hands a
  session's requests back to the agent's own prompt, for Claude and Codex alike.
- **Shell commands are allowed locally** (`architect decided`, section 5.3). They stay excluded
  from the phone.
- **One coordinator, one waiter, two channels.** `ApprovalCoordinator` keeps the only route to a
  hook's answer. The local card and the phone are two channels on the same waiter, and the end
  conditions found by spikes S2 and S5 (the session moves on; for Codex, the owner returns) are
  built once, in WP-A2, for both. Phone package R7-3 reuses them.
- Seven work packages after a spike pass. Three run in parallel, then two, then two in sequence.
  One draft PR, one Opus security review, then the grade.
- One item is `needs Hunter` (section 11): the exact wording of the new `AGENTS.md` Safety rule.
  The release is decided: after 0.2.0.
- Revised after the Opus review of PR #55 (findings N1 to N11): sections 5.1, 5.2, 5.4, 5.5, 5.7,
  7, 8 and 12.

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
- Reordering one session's requests: within a session the oldest is answered first. Across
  sessions the user picks (5.4).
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
answer; two requests waiting in one Claude session, and in one Codex session; a subagent's
request; a Codex hold released after some seconds. The design does not depend on how they fall.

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
| T3 | **A request swapped under the pointer.** The card's request ends or is answered and the next takes its place as the click lands. | Arming (5.5): each request must be on screen, with its buttons in the same place, for one second before either button is a target. A decision is bound to the request id the card was armed for, and the coordinator refuses an id that is no longer waiting. A double-click's second click and a held key never decide. |
| T4 | **Click-through on an island that opened by itself.** A hover, or a peek that appears as the request arrives, puts the island under a pointer already on its way to a click. | The buttons do not exist in a hover-opened island or a peek (L2). There the card reads "Click to answer"; that click only makes the island the user's (it takes the keyboard) and starts the arming second. |
| T5 | **A stale request.** Claude was answered in the terminal, but its hook is still waiting (F2). | The coordinator ends the request when the session moves on (5.2). Until the next event arrives a stale card can remain; its answer goes to a hook whose output Claude ignores (F2), and it can never reach a different request, because each hook process answers only its own invocation. "Answer in Terminal" dismisses it without a decision, and it never stands in front of another session's request (5.4). Residual in risk 2. |
| T6 | **Two requests waiting in one session.** | Each has its own waiter, id and card content. Within the session, oldest first, with "1 of 2". The second is armed afresh after the first is answered (T3). An end condition that cannot tell them apart ends the older one, which fails towards the terminal (5.2). Spikes S8 and S11 record whether Claude and Codex ever hold two at once. |
| T7 | **A disguised request.** A prompt-injected agent writes a command that looks harmless at a glance: a long line, trailing text after whitespace, invisible, blank, right-to-left or very wide characters, a flag in a field the card leaves out, or a soothing `description`. | 5.4: only an allowlist of characters is drawn as itself and the rest are escape chips; every row is forced left to right and wrapped by its measured width in the real font; every input key is printed except the model's `description` on a known tool; and a request with any row wider than its box, or too long, cannot be allowed (L4, L19, L20). |
| T8 | **A reflex.** The same key that answers the terminal, or a stray Return, allows. | Allow is a chord, Command-Return. Plain Return can never reach a button, even with the pointer resting on Allow, because Allow and Deny are not key rows and the arming check is told the input kind (5.5 rule 3). Return on the highlighted card does nothing. Deny is Command-D, not Command-Delete, because Delete sits beside Return. The chords work only while the island holds the keyboard (K5), the card is armed, the user has acted inside the island since it opened, and the card has focus (5.5 rule 5), so the hot key followed by the chord does nothing. |
| T9 | **VoiceOver.** The focused element changes under the VoiceOver cursor, or an accessibility press skips the guards (K7). | Section 5.10: accessibility presses of Allow and Deny are one of the three input kinds and get no exemption from arming or from the user-opened rule; each request's buttons are new elements named for their request; a change of request is announced and moves focus to the card's text. |
| T10 | **Asking forever.** With Codex the terminal cannot be answered while Bellhop holds the request (F3). | The 120 s wait stands (F4). The card's "Answer in Terminal" and a click on the session's row hand that session's requests back at once, for both agents (5.7). Quitting Bellhop hands back everything. |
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

**Every close of the phone channel consumes its entry.** Whatever closes the phone channel of a
waiter (a card answer, a hand-back, an end condition, expiry, Codex's presence return, a
failed publish) also calls `table.cancel` for that id at that moment, whether or not the island
still holds the waiter. A valid signed reply that arrives afterwards therefore gets no decision,
and one `late` acknowledgement while the pairing still stands. Without this a locally held waiter
whose phone channel was "closed" could still be allowed from the phone. Closes that drop the
whole table (unpair, a pause, a changed record, a flood, a stream failure) leave no entry to reply
to: a paused record has no link to read a reply with.

Phone bookkeeping is otherwise unchanged for a waiter the phone channel took: `finishApproval`
once, when its phone channel closes, and the 30 s linger.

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
| The island hands a session's requests back (5.7), for either agent | Every waiting request of that session | `handed_back` |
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

One function, `ApprovalDetail.render(tool:input:cwd:oversize:)`, builds everything on the card
that says **what is being allowed**, from the waiter's own request line and nothing else (L5):

| Part | Content |
|---|---|
| Question | `Allow <tool>?`, the tool's name as sent (an MCP tool as `server · tool`, as the row writes it today) |
| Where | `in <cwd>`, the working directory in full with the home folder written `~`, on up to two lines |
| Detail | The tool's main fields first. A shell tool: the `command`. `Edit`, `MultiEdit`: the file path, then each replacement as `-` and `+` lines, and "every occurrence" when `replace_all` is set. `Write`, `NotebookEdit`: the path, then the content as `+` lines. `apply_patch`: the patch as sent. `Read`, `Glob`, `Grep`, `WebFetch`, `WebSearch`: their path, pattern, URL or query. **Then every input key the renderer did not use, for every tool, as `key: value` with the value as JSON**, except `description`. A tool the renderer does not know, or an input that is not the known shape of its tool: the whole input as sorted, pretty-printed JSON, `description` included. |

So no field of the request is ever left off the card except the model's `description` on a known
tool. It is the agent's own account of its request, which is exactly what a prompt injection
would write.

**Only an allowlist is drawn as itself.** Every scalar of the question, the directory and the
detail is one of these, or it is written as an escape `\u{XXXX}`:

1. U+0020 to U+007E (printable ASCII).
2. A letter or a decimal digit (general category L or Nd) whose bidirectional class is
   left-to-right and that is not a default-ignorable code point.
3. At most two combining marks directly after a character of rule 2.

Newline starts a row; a tab is written as an escape. Everything else is escaped, which by
construction includes control characters, bidirectional overrides and isolates, zero-width
characters, variation selectors, U+034F, the blank letters and fillers (U+115F, U+1160, U+3164,
U+FFA0, U+2800), every space that is not U+0020 (NBSP, U+2000 to U+200A, U+3000), a third and
later combining mark, right-to-left letters, and all non-ASCII punctuation, symbols and emoji (a
curly quote is not a shell quote, and the card should say so).

- **An escape is drawn as a chip**, not as plain text: the code in `text2` on a `fillControl`
  cap, the kit's key-cap look. The same characters typed literally in a command stay plain text,
  so the two cannot be confused. VoiceOver reads a chip as "escaped character U+200B".
  A chip is wider than its text, and the difference is part of the measurement: its width is
  the width of its code in `ApprovalDetail.font` plus `ApprovalDetail.chipInset` (3 pt) inside
  the cap and `ApprovalDetail.chipGap` (1 pt) outside it, on each side. `width(of:)` adds them
  and the view draws with the same two constants, so a row of chips cannot measure as fitting
  and draw wider. `architect decided`: constants in A1, because the measurement decides
  `canAllow` and the drawing must not be able to disagree with it.
- **Every row is forced left to right**, in the measurement and in the view, whatever it holds.

**Wrapped by measured width, with the font that draws it.** `render` lays the runs out with
Core Text in `ApprovalDetail.font` (the mono face and size the view uses) and breaks a row when
the next cluster would pass `ApprovalDetail.boxWidth`. Counting characters is not enough: in the
system mono font U+FDFD measures 5.2 cells, U+12219 6.5 and U+1242B 7.5, and a rule of "at most
two cells each" would let text run outside the box. The view draws one line per row and never
wraps or truncates. Nothing is collapsed, trimmed or elided; runs of spaces stay as they are.

**Complete or not allowable.** After layout every row is measured once more, whole. The request
`canAllow` only when every row measures no wider than the box, the working directory fits its two
lines, the detail fits `ApprovalDetail.maxRows` (20) and the request was not oversize. Otherwise
the card shows the first rows, the line "Too long to show here in full.", and offers **Deny** and
**Answer in Terminal** only. The coordinator enforces the same flag (5.1 item 3), so no view bug
can allow what was not drawn.

So a long command is shown in full by being drawn in full: the card grows by one 15 pt row per
line, up to 20 rows, and the list under it gives up the height. There is no "show more" step and
no scrolling inside the card. `architect decided`: a card that always shows everything has no
state in which Allow is visible beside hidden text; a scroll-to-the-end gate is easy to satisfy
without reading and hard to build in a panel that routes its own clicks.

Around that, as context and never as what is allowed, the card's first line shows the session's
harness mark with its state dot, its title and its harness label from the store, the position in
that session's queue ("1 of 2") and the time waiting.

**One open card, one queue per session.** Each session's requests queue oldest first. One card
is open at a time: the head of one session's queue. Every other session with a request waiting
is a one-line stub under the card (its mark, its title, `Allow <tool>?` and the time), and a
click on a stub makes that session's head the open card. The open card stays where the user put
it until its request ends; then the session with the oldest waiting request opens. A stub never
decides, and a newly opened card arms afresh (5.5). `architect decided`: a single queue across
sessions would let one request that the user wants to leave, or one stale card, block every
other session, and would teach people to click through it.

### 5.5 When a decision counts

All of these, checked by the controller before it calls `decide`, on every path that can reach
it:

1. **The island is the user's.** It was opened by a click or the hot key, or a hover-opened or
   peeked island was claimed by a click on the card. This is the state in which the panel may
   take the keyboard today (K5); the buttons are drawn only then.
2. **The card is armed.** The open card's request has been on screen in the expanded list view,
   with its buttons at the same frame, for `Motion.approvalArm` (1.0 s). The clock restarts when
   the open card's request changes (answered, ended, or another session's stub was clicked),
   when the island opens or is claimed, when the card's frame moves (a notice appears above
   it), and when the list view returns from settings, the finder or New Task. Until then the
   buttons are drawn at 40 % and are not targets, as a dimmed switch is not.
3. **The input is one of three kinds, and the check is told which.** A pointer click on the
   button itself; the chord for that button; or an accessibility press of the button. Nothing
   else can decide: no `.approval(...)` target (Allow, Deny, "Click to answer", a stub, "Answer
   in Terminal") is ever a member of `keyRows()` (`IslandController.swift:1728-1745`), so plain
   Return, Space and the digit keys, which act on the highlighted or hovered row (`:1774-1787`),
   cannot reach them even with the pointer resting on Allow. The card itself is a key row
   (rule 5), a separate target that performs nothing. A click with a count above one does
   nothing; a key repeat does nothing.
4. **The decision is bound to the request id the card was armed for.** The target, the chord and
   the press all carry that id; the coordinator refuses an id that is not waiting locally.
5. **For the chord only: the user has acted inside the island since it opened, and the card
   has focus.** Both are checked when the chord arrives.
   - *An interaction in this open.* One of: the pointer is inside the island at a position
     **on screen** different from where it was when the island opened, or a click landed in
     the island; the keyboard moved the highlight (Up, Down, Tab or Shift-Tab); or the user
     moved the VoiceOver cursor onto the card or within it. Opening the island is not one, so
     a hot-key open followed straight away by the chord does nothing, however long the card
     has been armed. A pointer that has not moved on screen is not one, whatever the island
     does under it: the island opening, growing, shrinking or moving changes the pointer's
     position in the island's own coordinates, and that is why the comparison is made in
     screen coordinates and not with the controller's existing `moved` flag
     (`IslandController.swift:762-773`), which compares island coordinates and reads "no
     earlier sample" as a move. VoiceOver focus that Bellhop itself placed on the card (5.10)
     is not one, and if a move Bellhop asks for can be reported more than once (spike S12),
     VoiceOver focus is not an interaction at all.
   - *Focus on the card now.* The island's one highlight (`ui.hovered`, which the pointer and
     the keyboard both drive) is on the card or on a control inside it, or the VoiceOver
     cursor is inside the card. A highlight on a session row, a notice or a stub is focus
     somewhere else, and the chord does nothing.

   For this the card is one stop in the keyboard order: a key row, `.approvalCard`, after the
   notices and before the sessions, where it sits on screen, present only in a user-opened
   island's list view. With the highlight on it the card is drawn one step lighter, as a
   highlighted row is (M11). Performing it does nothing: Return, Space and Delete on the
   highlighted card decide nothing, jump nowhere and remove nothing. It carries no session id,
   so Delete (`IslandController.swift:1879`) cannot remove a session through it, and the digit
   keys still count session rows only (`HotKey.swift:78-81`). Landing on the card does not
   move its frame, so it does not restart the arming clock.

Keys, only while the island holds the keyboard and the list view is showing:

| Key | Does |
|---|---|
| Command-Return | Allow the open card's request (rules 1 to 5) |
| Command-D | Deny the open card's request (rules 1 to 5) |
| Up, Down | Move the highlight, as today. The card is a stop between the notices and the sessions. |
| Tab, Shift-Tab | New, in the list view only: the same as Down and Up. They do nothing today (`HotKey.swift:34-52`), so no key changes meaning. |
| Return, Space, digits, Delete, Esc, Command-F | What they do today. Return on a highlighted session row still jumps to its terminal; on the highlighted card Return, Space and Delete do nothing; Esc closes the island and decides nothing. |

The global hot keys (open the island; jump to the next waiting session) decide nothing.

A hover or a peek shows the card without buttons. In a peek the band beside the notch reads
"Click to answer", and a click anywhere on the peek opens the island as the user's (today a
click on a peek's row jumps; for a session with a waiting card it opens instead). In a
hover-opened island the card's foot reads "Click to answer" and the card is the target.

A list row clicked within the existing 0.25 s guard of the card or the stubs appearing,
disappearing or changing height does nothing, because the list has just moved under the pointer.

`architect decided`: one second, for every input kind. It is the time to read one line, the
request has usually been waiting longer than that already, and one rule is easier to test and to
review than a rule per input. `architect decided`: user-opened only, at the cost of one more
click from a hover or a peek. It is the same condition that already gates the keyboard.
Decided in review: rule 5, and that it must not shut out someone who uses only the keyboard or
only VoiceOver. The keyboard highlight and the VoiceOver cursor count as the pointer does, and
the chord needs the card to have focus whichever of the three brought it there.
`architect decided`: VoiceOver focus that Bellhop placed on the card does not count as the
interaction. Bellhop moves the cursor there whenever a request appears (5.10), so counting it
would let the hot key followed by the chord decide for anyone with VoiceOver on.
`architect decided`: Tab and Shift-Tab move the highlight in the list view only, not in
settings, the finder or New Task. Tab is the first key a keyboard user tries, it is unused in
the list, and the other three views have their own text fields and key handling.
`architect decided`: the stubs and "Answer in Terminal" are not keyboard stops. Every stop
beside the card that Return performs is one more reflex path. A keyboard user hands a request
back with Return on its session row, and reaches another session's request by answering or
handing back the open one. VoiceOver reaches both as buttons.

### 5.6 After a decision

- The coordinator ends the waiter with the decision, the server writes its one line and closes,
  and the hook prints F1's output. Deny's message becomes "Denied in Bellhop" for both channels
  (WP-A3): the two reply lines stay the only two, and the hook cannot know which channel decided.
- The card leaves, or the next request takes its place and arms afresh.
- **The row stops asking.** The store learns that a permission was answered only from the next
  event, and for a long command that is its end. So `App.swift` tells the store on a local
  decision, and the session drops its oldest pending permission for that subagent and tool
  (WP-A4), returning the row to "working" at once. The subagent is named as the store names it
  from an event: Claude's `agent_id`, or for a Codex worker (no `agent_id`) its `transcript_path`.
  A subagent with nothing of its own falls back to the main thread's `permission_prompt`
  notification, which is how Claude reports a subagent's prompt. A change of phase reaches
  `onTransition`, so the phone and the peek follow it. If the harness did not take the answer, its
  own prompt is still up and Claude's `permission_prompt` notification raises the row again
  within seconds. `architect decided`: matched by tool name and age, not by input, for the
  reasons in 5.2; a wrong match only mislabels a row until the next event and never changes
  what is allowed.

### 5.7 Claude Code and Codex

| | Claude Code | Codex |
|---|---|---|
| Wait before the request goes back unanswered | 300 s | 120 s |
| The terminal's own prompt while Bellhop waits | Visible and usable; first answer wins | Hidden ("Running hook") |
| Answered in the terminal | The hook is not told. The card stays until the session's next event (5.2) or until it is handed back; its answer would be ignored | Not possible while held |
| "Answer in Terminal", and a click on the session's row | Hands back every waiting request of that session (no decision, the cards leave), then jumps. Claude's prompt was up all along (F2) | The same. Codex's prompt returns within 1 s (F3) |
| Presence returning | Nothing | Closes the phone channel; the card stays if the switch is on |
| At the hook's timeout | The hook's own alarm exits silently; the prompt is still up | SIGKILL, then Codex's prompt |
| Output | Bare `allow`; `deny` with a message | The same, the only shape Codex accepts |
| Settings copy | "Applies to sessions started from now on." | The same, and "While a request waits here, Codex hides its own prompt for up to 2 minutes." |

Going to the terminal always hands the session's requests back, for both agents. `architect
decided` (after review): for Codex it is needed, because its prompt is hidden until the hook
ends. For Claude it is safe, because its prompt never left, and it gives every card a way out
that is not a decision: a stale card, or one the user would rather read in the terminal, is
dismissed without Allow or Deny and never stands in front of another session.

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
WP-A3 changes wording only: the deny message, and "phone approval hook" to "approval hook" in
the lines the two installers print (three lines of `Installer.swift`, seven of
`CodexInstaller.swift`; listed in WP-A3).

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
  Allow `<tool>`? In `<cwd>`.", then the detail as text that reads every row, each escape
  spoken as "escaped character" and its code.
- Deny and Allow are buttons labelled with their request: "Allow Bash, `<first row>`". They are
  new elements for each request, so the VoiceOver cursor cannot stay on a button while the
  request behind it changes.
- When the card's request changes, VoiceOver focus moves to the card's text (the existing
  `MovesVoiceOverHere`) and the change is announced. That move is Bellhop's, not the user's, and
  is not an interaction for rule 5 of 5.5.
- An accessibility press of Allow or Deny is one of the three input kinds and goes through
  rules 1 to 4 of 5.5. This is the one place a target does not take K7's exemption. While
  unarmed the buttons carry the disabled trait.
- "Click to answer", a stub and "Answer in Terminal" are buttons.
- **Keyboard only, no VoiceOver.** The hot key opens the island. Down or Tab moves the highlight
  to the card, which is the first stop after any notice, and the card shows it (M11). After the
  arming second Command-Return allows and Command-D denies. Return on the card does nothing;
  Return on the session's row goes to its terminal and hands the request back. No pointer is
  needed at any step.
- **VoiceOver.** A press of Allow or Deny needs nothing but rules 1 to 4. The chords work as
  well once the user has moved the VoiceOver cursor onto the card or within it. The card's
  elements report the cursor through `AccessibilityFocusState`; the first report after
  Bellhop's own request, naming the element it asked for, is dropped, and every other arrival
  on a card element is the user's. That rule is sound only if a move Bellhop asks for is
  reported exactly once. Spike S12 checks that the island's panel reports the cursor at all,
  and that each of Bellhop's own moves produces exactly one report. If either fails, VoiceOver
  focus does not count toward rule 5, and a VoiceOver user decides by the button press or by
  the arrow keys, as above.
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
| L3 | A one-second arming delay per request, for every input kind; the decision is bound to the id that was armed. | T3, T9. |
| L4 | The card draws the whole request; what does not fit whole inside its box, by measured width, can be denied, not allowed. | T7; D1's "shows the exact command". |
| L5 | Everything that says what is allowed comes from the waiter's request line; the store supplies only the title and the mark. | T1: the event socket is not authenticated, and a decision must match what its own connection asked. |
| L6 | A request is offered only for a live session of that agent. | T1, and a card needs a session to name. |
| L7 | Shell commands, MCP tools and files outside the project are approvable locally. | 5.3. |
| L8 | A pinned card above the list, not a row that grows. | K8: rows are frozen under the pointer. A fixed place also makes arming a statement about one frame. |
| L9 | One open card; a queue per session, oldest first within it; other sessions as stubs the user opens. | 5.4. A single queue lets one request block every session. Opening another card is not a decision and re-arms. |
| L10 | Command-Return and Command-D, only with focus on the card after the pointer, the keyboard or VoiceOver moved in this open; plain Return never. | T8; 5.5 rules 3 and 5. Keyboard-only and VoiceOver users must be able to decide (decided in review). |
| L11 | "Deny" and "Allow". | The hooks' own words and the roadmap's; Deny sits left, Allow at the trailing edge as the primary button, as the kit's confirm lines do. |
| L12 | One neutral deny message for both channels. | 5.6; no third reply line on a protocol that is exact bytes. |
| L13 | After a decision the store is told, by tool name and age. | 5.6. |
| L14 | The setting lives in `UserDefaults`, behind closures. | 5.8. |
| L15 | `ApprovalHooks.sync` owns the waiter entry for both features. | Otherwise turning phone approval off would remove the entry local approval needs. |
| L16 | New audit events, same file and narrowing. | 5.9. |
| L17 | No auto-highlight, no auto-open and no sound of its own. | The existing peek, dot and sound already announce a waiting request. |
| L18 | Going to the terminal hands the session's requests back, for both agents. | 5.7. |
| L19 | An allowlist of characters, escape chips for the rest, rows forced left to right. | T7. A list of bad characters is never complete; a list of good ones is. |
| L20 | Every input key is printed, except `description` on a known tool. | T7: a flag the card leaves out is a flag the user did not approve. |

## 6. Mock-ups

ASCII at the island's proportions (560 pt wide). Everything is a `Theme` grey on black: titles
`text1`, activity `text2`, meta and hints `text3`; the card is a raised group (`fillRaised`), the
detail box is the black surface inside it, Deny is a `fillControl` button and Allow the kit's
small primary button (white, black text). An escape is a key-cap chip, written `[u+200B]` here.
The only hue is the amber state dot on the harness mark, written `(*)`, and the header's
needs-you dot. Builders' snapshots replace these.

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
|  |  | + static let dwell: TimeInterval = 0.08[u+200B]                |  |  |
|  |  +----------------------------------------------------------------+  |  |
```

**M7. Two in this session, and two other sessions waiting.** The count is this session's. Each
stub opens its session's card, which then arms afresh.

```
|  +----------------------------------------------------------------------+  |
|  | [C](*)  Fix flaky retry test   Claude Code . bellhop    1 of 2 . 12s |  |
|  |         Allow Bash?                                                  |  |
|  |         in ~/Projects/bellhop                                        |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  | npm test -- --filter RetryPolicy                               |  |  |
|  |  +----------------------------------------------------------------+  |  |
|  |  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  |  |
|  +----------------------------------------------------------------------+  |
|  [X](*)  Notch hover feels slow        Allow shell?                31s  >  |
|  [C](*)  Landing page hero animation   Allow Edit?                  4s  >  |
|                                                                            |
|  Needs you  3                                                              |
```

**M8. Codex.** The same card. For both agents the link hands the session's requests back, then
jumps.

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

**M11. The card with the highlight.** Reached with Down or Tab, or with the pointer on the
card. The card is one step lighter, as a highlighted row is: a `Theme` grey, no hue, written
`#` and `=` here. Command-Return and Command-D act only in this state (5.5 rule 5); Return
does nothing.

```
|  #======================================================================#  |
|  # [C](*)  Fix flaky retry test   Claude Code . bellhop             12s #  |
|  #         Allow Bash?                                                  #  |
|  #         in ~/Projects/bellhop                                        #  |
|  #  +----------------------------------------------------------------+  #  |
|  #  | npm test -- --filter RetryPolicy                               |  #  |
|  #  +----------------------------------------------------------------+  #  |
|  #  Answer in Terminal ->                    [ Deny ⌘D ]  [ Allow ⌘↩ ]  #  |
|  #======================================================================#  |
```

## 7. Interfaces between packages

Names and shapes the packages build against. Bodies are the builders'.

| Owner | Interface |
|---|---|
| WP-A1 | `struct ApprovalDetail { let question: [Run]; let directory: [[Run]]; let rows: [[Run]]; let complete: Bool }`, where `enum Run { case text(String), escape(UInt32) }`; `static func render(tool:input:cwd:oversize:) -> ApprovalDetail`; `static let font`, `static let boxWidth`, `static let maxRows`; `static let chipInset`, `static let chipGap` (the escape chip's padding, used by the measurement and by the view); `static func width(of: [Run]) -> CGFloat` (Core Text plus the chip padding, the same call the view's layout test uses). |
| WP-A1 | `struct LocalRequest: Identifiable, Equatable { id (the request id), agent, sessionID, agentID?, tool, cwd, detail, offeredAt; var canAllow: Bool }`. |
| WP-A1 | `enum LocalApprovalRules { static let excludedTools; static let sessionCap = 4; static func refusal(tool:sessionKnown:waitingInSession:) -> String? }` (the audit reason, or nil when offered). |
| WP-A1 | `enum ApprovalInput { case buttonClick, chord, accessibilityPress }`; `struct ApprovalArming` : pure; `mutating func shown(id:frame:at:)`, `mutating func opened(at:pointerOnScreen:)` (clears touch and focus, and keeps the pointer's screen position), `mutating func pointer(onScreen:insideIsland:)` (a touch only when inside and at a screen position other than the one kept at the open), `mutating func touched(at:)` (a click in the island, a key that moved the highlight, a VoiceOver move by the user), `mutating func focus(onCard: Bool)`, `func permits(id:input:at:) -> Bool`, `static let delay`. It never sees island coordinates. |
| WP-A1 | `struct ApprovalQueues` : pure; from `[LocalRequest]` and the session the user last opened, the open card, its position in its session's queue and the stubs. |
| WP-A1 | `struct LocalApprovals { var requests: () -> [LocalRequest]; var decide: (String, ReplyDecision) -> Bool; var handBack: (String) -> Void }` (`handBack` takes a session id) : the seam the island holds. Default: no requests, refuses everything. |
| WP-A2 | On `ApprovalCoordinator`: init gains `local: (String) -> Bool`, `sessionKnown: (String, String) -> Bool`, `onLocalChange: ([LocalRequest]) -> Void`, `onLocalDecision: (LocalRequest, ReplyDecision) -> Void`, each with a default that leaves today's behaviour. `var localRequests`, `func decideLocally(_:_:) -> Bool`, `func handBack(sessionID:)`, `func localSettingChanged()`, `func sessionMoved(agent:sessionID:agentID:event:tool:input:)`. |
| WP-A4 | `SessionStore.permissionAnswered(sessionID:agentID:transcriptPath:tool:)`. |
| WP-A7 | `Await.eventFields` gains `transcript_path`; `ApprovalCoordinator.Parsed` and `LocalRequest` gain `transcriptPath: String?`, which `onLocalDecision` hands to `permissionAnswered`. |
| WP-A5 | `IslandController.approvals: LocalApprovals`, `func approvalsChanged()`; target `IslandTarget.approval(ApprovalAction)` with `.allow(id)`, `.deny(id)`, `.claim`, `.terminal(sessionID)`, `.show(sessionID)`; `IslandTarget.approvalCard` (the card's keyboard stop: no session id, not `inList`, performs nothing); `KeyAction.allow`, `.deny`, `.tab(Int)`. |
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
| S11 | Codex: two tool calls in one turn that both need approval. Do two `PermissionRequest` hooks run at once or one after the other, and is each `allow` applied to its own call? | Recorded either way | None needed if they run in turn. If they run at once and an answer can land on the wrong call, 5.3 gains "one local request per Codex session" |
| S12 | VoiceOver on, a scratch SwiftUI view in a non-activating panel like the island's. (a) Does `AccessibilityFocusState` on the card's elements report the VoiceOver cursor arriving and leaving? (b) Over at least 20 moves the view asks for itself (on appear, and on a change of content): does each produce **exactly one** report, naming the element asked for, before any report of a user move? | (a) yes, and (b) exactly one every time | If (a) fails, or any one of Bellhop's own moves reports twice or not at all: VoiceOver focus does not count toward arming the chord (5.5 rule 5, 5.10), and A5 leaves the VoiceOver reports out. VoiceOver users keep the button press and the arrow keys |

### WP-A1: what a request shows (new files only)

- **Owns:** new `Sources/Bellhop/LocalApproval.swift`, new
  `Tests/BellhopTests/LocalApprovalTests.swift`.
- **Depends on:** nothing.
- **Spec.** Sections 5.3, 5.4 and rules 2 to 5 of 5.5, as the types of section 7. No I/O, no
  `UserDefaults`, no view; the only system call is Core Text measurement in `ApprovalDetail.font`.
  `render` never throws and never drops a field: input it cannot read as the known shape of its
  tool falls back to the escaped JSON form.
- **Tests.**
  - One case per tool family in 5.4's table, positive and malformed. For every known tool an
    extra, unknown key appears as `key: value`; `description` is absent for a known tool and
    present for an unknown one.
  - The allowlist, one case each, asserting an escape run and not text: ESC, CR, a tab, U+202E
    and U+2066 (bidirectional), U+200B and U+200D, U+FE0F and U+E0100 (variation selectors),
    U+034F, U+115F, U+1160, U+3164, U+FFA0, U+2800, U+00A0, U+2003, U+3000, U+2028, a curly
    quote, an emoji, a Hebrew and an Arabic letter, and the third combining mark on one letter.
    Kept as text: every printable ASCII character, `é` composed and as `e` plus one mark, a CJK
    letter. A literal backslash-u sequence typed in ASCII stays text and is a different run from
    an escape.
  - Measured wrapping, with the real font: U+FDFD, U+12219 and U+1242B are escaped by the
    allowlist; and when the same three are measured raw through `width(of:)` they are wider than
    two cells (the review measured 5.2, 6.5 and 7.5), so the test would fail under a
    count-the-characters rule. No row `render` returns measures wider than `boxWidth`, for a
    corpus that includes long ASCII lines, CJK lines and lines of escapes. A row handed to the
    completeness check wider than the box makes `complete` false. A 500-space run before a tail
    keeps the tail in the rows.
  - `complete` is false at 21 rows, for an oversize request and for a working directory longer
    than two lines, and true at 20.
  - `refusal` for each rule of 5.3 and for the fifth request of a session.
  - Arming: refused before the delay and permitted at it; restarted by a new id, a moved frame
    and a re-open; an id other than the armed one is refused; `chord` needs both `touched`
    and focus on the card: refused with a touch and no focus, refused with focus and no touch
    (the case of VoiceOver focus that Bellhop placed), permitted with both, refused again when
    focus leaves the card, and `opened` clears both; `buttonClick` and `accessibilityPress`
    need neither. The pointer: a sample inside the island at the screen position kept at the
    open is no touch, however many times it is repeated; a sample at another screen position
    but outside the island is no touch; one inside at another screen position is; `opened`
    with no pointer position (nil) followed by a first sample is no touch until a second
    sample differs from the first.
  - Chips: `width(of:)` for a row of one escape is its code's text width plus twice
    `chipInset + chipGap`; a row of escapes that fits by text width alone and not with the
    padding is wrapped, and is never returned wider than `boxWidth`.
  - Queues: one session with two requests gives its older as the open card and "1 of 2"; two
    sessions give the older head open and the other as a stub; choosing a stub's session opens
    its head; when the open request ends, the oldest remaining head opens.
- **Acceptance:** `scripts/test.sh unit --filter LocalApproval`.

### WP-A2: the shared waiter, the local channel, the end conditions, the audit events

- **Owns:** `Sources/Bellhop/ApprovalCoordinator.swift`, `Sources/Bellhop/RelayAudit.swift`,
  `Tests/BellhopTests/ApprovalCoordinatorTests.swift`, `Tests/BellhopTests/ApprovalFixtures.swift`,
  `Tests/BellhopTests/RelayAuditTests.swift`.
- **Depends on:** A1.
- **Spec.** Sections 5.1, 5.2 and 5.9. The new init parameters default to "local approval off",
  so `App.swift` compiles unchanged until A7. Every existing coordinator test passes with no
  change to what it expects: with the defaults the behaviour is today's, byte for byte except the end conditions of 5.2. The
  coordinator stays free of `UserDefaults`.
- **Tests** (injected clock and sleep; no wall-clock waits).
  - Local only, no pairing: a request is offered; `decideLocally` allow and deny each reach
    `finish` once; an unknown id, a second call and an allow on a request that cannot be allowed
    are refused and `finish` is not called.
  - Not offered: switch off, unknown session, each excluded tool, the fifth in a session; each
    ends unanswered with its audit reason.
  - Both channels: a phone reply removes the local request; each of pause, unpair, a changed
    record, a stream failure, a failed publish and a flood leaves a locally held waiter waiting
    and ends one that is not; the local switch going off leaves a phone-held waiter waiting.
  - **A reply after the phone channel closed, one test per close path**, each with a waiter the
    island still holds and each sending a valid signed `allow` afterwards: a card answer (allow
    and deny), a hand-back, each end condition of 5.2, expiry, Codex's presence return
    and a failed publish. In every one the reply reaches no `finish`, the local request is
    unchanged or already gone, and exactly one `late` acknowledgement is published. After an
    unpair, a pause, a changed record, a flood and a stream failure the reply is not read at all
    and nothing is decided.
  - Hand-back: `handBack(sessionID:)` ends every waiting request of that session, Claude and
    Codex, with `local_answer` and `handed_back`, and none of another session.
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

- **Owns:** `Sources/BellhopHook/Await.swift`, `Sources/BellhopHook/Installer.swift`,
  `Sources/BellhopHook/CodexInstaller.swift`, `scripts/test-hook.sh`, and the deny constant in
  `Tests/BellhopTests/ApprovalEndToEndTests.swift`.
- **Depends on:** nothing.
- **Spec.** The deny message reads "Denied in Bellhop" (`Await.swift:13`). Every printed line
  that says "phone approval hook" says "approval hook": `Installer.swift:525`, `:526` and `:546`
  (two strings on that line), and `CodexInstaller.swift:268`, `:284`, `:288`, `:299`, `:302`,
  `:305` and `:307`. Nothing else in the waiter or the installers changes: not the peer check,
  the reply rule, the alarms, the timeouts or any exit code.
- **Tests.** `scripts/test-hook.sh`: the exact new deny JSON for `await` and `codex-await`; every
  existing "no answer" mode still prints nothing; `approve-install` still writes `timeout` 320
  and 140 and leaves the fast-path entries byte-identical; the exit codes of `approve-install`
  and `approve-uninstall` for both agents are unchanged; no line either command prints contains
  "phone"; with `BELLHOP_AWAIT_ALARM` shortened, a waiter the fake app never answers exits 0
  with empty output for both agents.
- **Acceptance:** `swift build --product bellhop-hook && scripts/test-hook.sh`, and
  `scripts/test.sh unit --filter ApprovalEndToEnd`.

### WP-A4: the row after an answer

- **Owns:** `Sources/Bellhop/Session.swift`, `Sources/Bellhop/SessionStore.swift`, new
  `Tests/BellhopTests/PermissionAnsweredTests.swift`.
- **Depends on:** nothing.
- **Spec.** Section 5.6. `permissionAnswered` drops the oldest pending permission of that
  session and subagent whose tool has that name (or the oldest permission raised by a
  notification, which has no tool), then settles the phase. The subagent comes from the
  request's `agent_id` and `transcript_path` through the reducer's own `effectiveAgentID`, so a
  Codex worker is found by its thread. With nothing of its own, a subagent drops the main
  thread's notification permission. It reports a phase change through `onTransition` and
  touches nothing else: no tool receipt is recorded, so the real `PostToolUse` is applied as it
  is today.
- **Tests.** A waiting row returns to working; with two pending, one remains and the row still
  asks; another tool's name, another subagent and an unknown session change nothing; a question
  or a plan is never dropped; a later `PostToolUse` for the same call changes nothing further; a
  later `permission_prompt` notification raises the row again; a Codex worker's request is dropped
  by its thread; no receipt is recorded; a subagent falls back to the main thread's notification;
  a phase change reaches `onTransition`. Claude and Codex fixtures (Codex from the shared
  `codexTool`/`codexRequest` builders).
- **Acceptance:** `scripts/test.sh unit --filter 'PermissionAnswered|CodexPermissionMatchTests|AttentionTests|ReducerTests|StoreTests'`
  (the suites of `SessionTests.swift` and `StoreTests.swift` are `ReducerTests` and `StoreTests`).

### WP-A5: the card in the island

- **Owns:** new `Sources/Bellhop/ApprovalCardView.swift`, `Sources/Bellhop/IslandView.swift`,
  `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/Targets.swift`,
  `Sources/Bellhop/HotKey.swift`, `Sources/Bellhop/InteractionPolicy.swift`,
  `Sources/Bellhop/Motion.swift`, `Sources/Bellhop/Snapshot.swift`,
  `Tests/BellhopTests/InteractionPolicyTests.swift`, `Tests/BellhopTests/KeyboardTests.swift`,
  new `Tests/BellhopTests/ApprovalCardTests.swift`, `docs/screens/17-approval-*.png`.
- **Depends on:** A1.
- **Spec.** Sections 5.4 (the view), 5.5, 5.7's island column, 5.10 and mock-ups M1 to M9 and M11.
  - The card and its stubs sit between the status notices and the list, outside the scrolling
    list, and their height is one function in `Metrics` used by the view, the panel frame and
    the list's maximum. They are not drawn in settings, the finder or New Task.
  - The view draws each row from the runs A1 produced, with `ApprovalDetail.font`, one line per
    row, forced left to right, with no wrapping and no truncation of its own; an escape is a
    chip drawn with `ApprovalDetail.chipInset` and `chipGap`, no other padding. A test lays out
    sample rows in the view and checks, row by row, that the drawn width equals
    `ApprovalDetail.width(of:)` for that row to within half a point, and so that none is wider
    than the box.
  - The controller holds `approvals`, asks `ApprovalQueues` which card is open, tracks whether
    the island is the user's, feeds `ApprovalArming` (shown, touched, focus, opened), and runs one
    timer to redraw when the card arms.
  - `.approval(.allow)` and `.deny` call `decide` only through `ApprovalArming.permits`, which
    is passed the input kind: a click routed to the button, the chord, or the accessibility
    action. There is no other caller. **No `.approval(...)` target is ever added to
    `keyRows()`**, so `handle(.activate)`, `.space` and `.jumpIndex` cannot perform them whatever
    `ui.hovered` is. `.claim` promotes a hover-opened island as opening settings does today
    (`IslandController.swift:1595`). `.show` opens another session's card. `.terminal`, and a
    click on a row whose session has a waiting request, call `handBack` for that session and
    then jump, for both agents.
  - The card's keyboard stop: `keyRows()` gains `.approvalCard` after the notices' targets and
    before the sessions, only when a card is drawn with buttons (a user-opened island, list
    view, finder closed). The pointer over the card's body hits the same target. `perform` of
    it does nothing. The view draws the card one step lighter while `ui.hovered` is it (M11).
  - Keys: `KeyPolicy.action` maps Command-Return and Command-D, and Tab and Shift-Tab to
    `.tab(1)` and `.tab(-1)`, which `handle` treats as `.move` in the list view with the finder
    closed and ignores everywhere else. Nothing else changes meaning.
  - Interaction and focus (5.5 rule 5). On every open the controller hands
    `opened(at:pointerOnScreen:)` the value of its `pointerLocation` seam
    (`IslandController.swift:245`), which is a screen position, and on every pointer sample it
    hands `pointer(onScreen:insideIsland:)` the same seam's value before any conversion to
    island coordinates. **It does not use the `moved` flag of `pointer(_:)` (`:762-773`) for
    this**: that flag compares island coordinates and treats a nil `lastPointer` as a move, so
    an island that opens or resizes under a resting pointer would count as touched. The
    controller calls `touched` when a click lands in the island, when a `.move` or `.tab` key
    moves the highlight, and, if S12 passed, when the card view reports a VoiceOver move that
    was the user's (5.10). It calls `focus(onCard:)`
    whenever `ui.hovered` or the reported VoiceOver cursor changes: true while `ui.hovered` is
    `.approvalCard` or an `.approval` target of the open card, or the cursor is in the card.
    Every open clears both.
  - The peek for a session with a card: the band's hint, and the whole peek opens.
  - Snapshots: one per mock-up M1 to M9 and M11, plus a long session title, a real notch
    fixture, the menu-bar presentation (#42) and Increase Contrast for M1. No provider logos.
- **Tests.**
  - Policy (pure): Allow and Deny each perform only when user-opened and armed; not in a
    hover-opened island, a peek, the first second, after the request changed, after a stub was
    opened, after the frame moved, on a second click, on a key repeat, or for an id that is not
    the card's; a list row clicked inside the guard after the card's or the stubs' height
    changed does nothing.
  - **Plain Return cannot press a button.** With the island user-opened, the card armed and the
    pointer resting on Allow (`ui.hovered` is the allow target): Return, keypad Enter, Space and
    each digit call `decide` zero times. The same on Deny. `keyRows()` contains no
    `.approval(...)` target in any state, including the finder; `.approvalCard` is in it only
    in a user-opened island's list view that shows a card with buttons.
  - Keys: Command-Return and Command-D map to allow and deny; Return, Command-Delete, Option- and
    Control-Return, digits and letters do not; neither chord acts while the panel is not key,
    while settings, the finder or New Task is open, or while a text field has focus.
  - **The chord needs an interaction and the card's focus.** Each with a fake clock past the
    arming delay:
    - Hot key, then Command-Return at once: `decide` is not called. The same with the pointer
      resting, unmoved, where the card appeared, and with a VoiceOver report for the focus
      Bellhop itself asked for.
    - **A still pointer under a moving island.** The `pointerLocation` seam returns one screen
      point throughout, over where the card will be. Hot key; then the panel changes size and
      origin under it (a notice appears, a second request adds a stub, the card goes from 1
      row to 20), with `refreshPointer()` after each change so the island coordinates and
      `ui.hovered` change; then Command-Return: `decide` is not called, though the card has
      focus. The same starting from a controller whose `lastPointer` is nil. Then the seam
      returns a point one unit away, inside the island: the chord calls `decide` once.
    - **Keyboard only.** Hot key, Down (and, as a second case, Tab) until the highlight is on
      the card, Command-Return: `decide` is called once with `allow` and the card's id;
      Command-D gives `deny`. The test sends no pointer event. With a notice showing, the
      card is the second stop.
    - Focus elsewhere. Down once more onto a session row, Command-Return: not called. Up, back
      onto the card: called once.
    - Pointer. A move onto the card, then the chord: called once. A move onto a session row,
      then the chord: not called.
    - VoiceOver. A reported user move of the cursor onto a card element, then the chord:
      called once. The cursor reported outside the card: not called.
    - Closing and opening again with the hot key clears both.
  - **The highlighted card performs nothing.** With the highlight on the card: Return, keypad
    Enter and Space call `decide` zero times and jump nowhere; Delete removes no session; a
    digit still jumps to the nth session row, so the card does not shift the numbering.
  - Tab and Shift-Tab move the highlight as Down and Up do in the list view, and do nothing in
    settings, the finder and New Task.
  - Controller, with a fake `LocalApprovals`: a decision calls `decide` once with the card's id;
    a refused `decide` leaves the card; "Click to answer" claims and does not decide; a stub
    opens its session's card and does not decide; the accessibility action is refused while
    unarmed and accepted when armed with no interaction and no focus; "Answer in Terminal"
    and a row click call `handBack` with the session id and then jump, for a Claude and a
    Codex session; no card and no change in behaviour when `requests` is empty (the default
    seam), which every existing island test exercises.
  - Layout: the card's height for 1, 3 and 20 rows, for the too-long form and with 0, 1 and 3
    stubs; the panel frame and hit targets agree with it.
- **Acceptance:** `scripts/test.sh unit --filter 'ClickPolicyTests|KeyPolicyTests|ControllerKeyboardTests|SessionFinderKeyboardTests|ApprovalCard|PanelGeometryTests|MetaPlanTests|RowMeasureTests|ViewModelTests|Peek'`
  (`Peek` matches the peek suites: `PeekClockTests`, `PeekUrgencyTests`, `PeekFuseTests`,
  `PeekFreshnessTests`, `ReconcilePeekTests`, `JumpRecoveryPeekTests`, `PeekFuseScheduleTests`,
  `RemovePeekTests`; `RowLayoutTests.swift` holds `MetaPlanTests` and `RowMeasureTests`);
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
- **Tests.** Off by default and after an upgrade with no stored value. On: confirm, save, sync; a
  non-zero exit writes it back off and shows the failed row; a Cancel and a click inside the
  guard never write it on. Off: saved before the sync runs. With the agent's hooks off the switch
  is not a target. `sync` installs when hooks are on and local or phone is on, and uninstalls
  otherwise (all eight combinations). Codex's untrusted exit shows Repair. Tests run under
  `BELLHOP_HOME` and a private defaults suite and never touch the real config.
- **Acceptance:** `scripts/test.sh unit --filter 'LocalApprovalSettings|SettingsHooksTests|HookRowTests|HooksSummaryTests|TurnOffPromptTests|SettingsClickPolicyTests|SettingsClickGuardTests|SettingsKeyRowsTests|SettingsMenuControllerTests|SettingsMenuDrawingTests|SettingsRowsTests|SettingsMetricsTests'`;
  the Hooks shots rendered and looked at;
  `rg -n "UserDefaults" Sources/Bellhop/Relay*.swift Sources/Bellhop/Phone*.swift Sources/Bellhop/Approval*.swift Sources/Bellhop/DecisionServer.swift`
  prints nothing.

### WP-A7: wiring, end to end, docs

- **Owns:** `Sources/Bellhop/App.swift`, `Tests/BellhopTests/ApprovalEndToEndTests.swift`,
  `README.md`, `docs/TODO.md`, `AGENTS.md` (section 12, once the owner has approved the wording),
  and the path of a Codex worker's `transcript_path`: `Sources/BellhopHook/Await.swift`,
  `Sources/Bellhop/ApprovalCoordinator.swift`, `Sources/Bellhop/LocalApproval.swift`,
  `scripts/test-hook.sh` and the tests of those files.
- **Depends on:** A2, A3, A4, A5, A6.
- **Spec.** `makeApprovalPath` hands the coordinator the setting, the store's "live session of
  this agent" and the two callbacks; `onLocalChange` reaches the island, `onLocalDecision` reaches
  `permissionAnswered`, passing the request's `agent_id` and its `transcript_path`. A Codex
  worker sends no `agent_id`, and today its path never reaches the store: `Await.eventFields`
  does not send it, `ApprovalCoordinator`'s `Parsed` does not read it and `LocalRequest` has no
  field for it. A7 adds `transcript_path` to `Await.eventFields` (bounded by `fieldLimit`, like
  the other string fields), a `transcriptPath` to `Parsed` and to `LocalRequest`, and a
  `scripts/test-hook.sh` check that the request the hook sends carries it for `codex-await`;
  the event socket's handler also calls `sessionMoved`; the settings page
  gets `localSettingChanged`. README: a section "Allow and Deny in the notch" with how to turn it
  on, the keys, what is never done for you, the Codex sentence, and the limits in risks 2 and 6.
  `docs/TODO.md`: the on-device checks of 9.3.
- **Tests** (`ApprovalEndToEndTests`: the real `bellhop-hook` against the real `DecisionServer`
  built by `makeApprovalPath`, temp homes, `BELLHOP_AWAIT_ALARM` shortened). For `await` and
  `codex-await` each: local allow prints the exact allow JSON; local deny the exact deny JSON;
  hand-back (for both agents), each end condition, expiry, the switch going off and the app side
  stopping each print nothing and exit 0; a request that cannot be allowed prints nothing when
  allow is tried and the deny JSON when denied; with the switch off and no pairing the hook
  cannot connect; an excluded tool and an unknown session print nothing; the store is told after
  a decision and not after any other end; with both channels on, the first decision wins and the
  hook prints once.
- **Acceptance:** `scripts/test.sh unit --filter ApprovalEndToEnd`, then the full
  `scripts/test.sh` twice (A2 and A5 touch timing) and `scripts/gate.sh`.

### After the last package

One Opus reviewer who built none of it gets the diff, this plan and the playbook, with a security
brief: try to get `allow` to a hook without a click on Allow, an accessibility press of it, or
Command-Return with the card focused after an interaction, in a user-opened, armed island; try
through a hover, a peek, a double-click, a held key, plain Return or Space with the pointer on
Allow or the highlight on the card, the hot key followed by the chord with VoiceOver on and
off, the chord with the highlight on a session row, the chord after the island opened, grew or
moved under a pointer that never moved, a stub, a request that changed, a card
that moved, a stale id, an oversize or too-long request, an excluded tool and a switch that is
off; try to get a phone reply accepted
after any close of the phone channel; try to make the card show anything its own connection did
not send, or hide anything it did: a field left off, a character that draws blank, wide, right to
left or outside the box, a literal that looks like an escape; try to make the app write anything
to `decide.sock` but the two lines; try to get a command, a path or a title into the audit log;
try to end the wrong waiter, or the right one twice; and check that with both switches off
nothing listens and every existing test passes unchanged. No high finding may be open at merge
(D1).

## 9. Test plan

### 9.1 By output path

| Path | Positive | Negative |
|---|---|---|
| Claude, Allow | Click and Command-Return each send `allow`; the hook prints F1's JSON; the row returns to working | Every refusal in A5's policy tests; nothing is sent |
| Claude, Deny | Click and Command-D each send `deny` with "Denied in Bellhop" | The same refusals |
| Claude, no decision | Each end condition, expiry, the hook leaving, the switch off: empty output, exit 0 | An event for another session or tool ends nothing |
| Codex, Allow and Deny | The same through `codex-await`, bare shape only | No `updatedInput`, `updatedPermissions` or `interrupt` is ever written (the server has only two lines) |
| Hand back, both agents | Row click and "Answer in Terminal" end that session's requests unanswered, then jump | Another session's requests are untouched |
| Queues | One open card; a stub per other session; a stub opens its card | A stub never decides; a newly opened card is unarmed |
| Codex, presence | Away to present closes the phone channel | An island-held Codex waiter stays; a Claude waiter is untouched |
| Both channels | Local first: the phone reply is `late`. Phone first: the card leaves | Closing one channel does not end the other; a valid reply after each close path of the phone channel decides nothing and is acknowledged `late` once |
| Not offered | Each rule of 5.3, with its audit reason | A request for an agent whose switch is off never reaches the island |
| The card | Each tool family, every unused key printed, 1 to 20 rows, the queue count | 21 rows, oversize, a long directory and any row measured wider than the box offer no Allow |
| Characters | Printable ASCII, left-to-right letters and digits, up to two combining marks drawn as themselves | Every other scalar is an escape chip, the list in A1's tests included; U+FDFD, U+12219 and U+1242B cannot push text outside the box |
| Keys | Command-Return and Command-D with the card focused, reached by the pointer, by Down or Tab with no pointer event, and by a VoiceOver move | Plain Return, Space and digits with the pointer on a button; Return, Space and Delete on the highlighted card; the chord straight after a hot-key open; the chord after the island resized under a still pointer; the chord with focus on a session row; the chord on VoiceOver focus Bellhop placed; a held chord |
| Hover and peek | "Click to answer" claims; the peek opens | No button target exists before the claim |
| VoiceOver | Buttons named for the request; focus moves on change; a press when armed decides without a pointer; the chord decides after the user moves the cursor in the card | An accessibility press while unarmed is refused; the chord is refused while the only focus is the one Bellhop placed |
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

1. Claude: switch on, new session, a Bash request. Open the island with the hot key and press
   Command-Return at once: nothing happens. Without touching the pointer, press Down until the
   card is highlighted, wait for the buttons, Command-Return: the command runs and the pane
   says a hook allowed it. A second request: the same with the pointer moved onto the card,
   and with the pointer moved onto a session row the chord does nothing.
2. Claude: Deny from the island; the model is told "Denied in Bellhop".
3. Claude: answer in the terminal while the card is up; the card leaves when the tool finishes.
   "Answer in Terminal" removes a card at once and Claude's prompt is still there.
4. Codex: the same, and "Answer in Terminal" brings Codex's prompt back within a second.
5. Hover-open and a peek: no buttons until the card is clicked. With the pointer resting on
   Allow, plain Return does nothing.
6. Two sessions asking at once: one card, one stub; the stub opens the other card.
7. A command with a pasted right-to-left or zero-width character shows it as a chip.
8. VoiceOver: the card reads the whole command; Allow is refused in the first second; a second
   request is announced; a press of Allow works with no pointer. The hot key followed at once
   by Command-Return does nothing; after moving the VoiceOver cursor within the card it allows
   (if S12 passed).
9. Switch off: a new session's requests show no card.

## 10. Risks

| # | Risk | Handling |
|---|---|---|
| 1 | The coordinator is reviewed security code and A2 restructures it. | The defaults keep today's behaviour and every existing test must pass unchanged; the invariants of 5.1 each have a test; the security review reads A2 first. |
| 2 | **A stale Claude card.** After a terminal Allow of a long command, the card stays until the command ends or 300 s pass. A click then sends an answer Claude ignores (F2), the card leaves, and the log holds a `local_decision` the harness never used. A Deny there does not stop the running command. | Stated in the README. "Answer in Terminal" dismisses it without a decision, and it does not stand in front of another session's request. The card cannot affect any other request. S7 checks the deny case. No hook event exists between the terminal answer and the tool's end, so there is nothing sooner to end it on. |
| 3 | Codex hides its own prompt for up to 120 s while Bellhop holds a request; a user who did not see the island is stuck looking at "Running hook". | Off by default; stated beside the switch; the existing peek, dot and sound; one click hands back; quitting Bellhop hands back. |
| 4 | An end condition ends the wrong one of two same-tool requests. | Fails towards the terminal either way (5.2). |
| 5 | The arming second, the extra click from a hover, or the interaction and focus the chord needs, feels slow. | Each is decided here on the safe side. Loosening any is a Safety change and the owner's. |
| 13 | Closed in review as first written (no pointer and no VoiceOver meant no decision in the island): the keyboard highlight and the VoiceOver cursor now count, and the chord needs focus on the card (5.5 rule 5). What is left: VoiceOver focus counts only if the panel reports the cursor, and reports each of Bellhop's own moves exactly once (S12), and no test can drive real VoiceOver; the stubs and "Answer in Terminal" are not keyboard stops. | The keyboard-only path is unit-tested with no pointer event (A5) and checked on the owner's Mac (9.3, 1 and 8). If S12 fails, VoiceOver users keep the button press and the arrow keys. A keyboard user hands back with Return on the session's row, which also brings up the next request. The keys are named in the README. |
| 14 | Commands with non-ASCII punctuation, emoji or right-to-left text show many escape chips and may not fit 20 rows. | They can still be denied or answered in the terminal, which draws them natively. An allowlist that is too small fails towards the terminal. |
| 15 | The view draws a row differently from how A1 measured it (another font, a fallback face). | One font constant and one run type shared by both; A5's layout test measures drawn rows against the box. |
| 6 | The waiter entry is removed by hand, or its session predates the switch: the switch reads On and no card appears. | The terminal still asks, so nothing is lost. The footer says "sessions started from now on". Off and on restores the entry. A status check for the entry is a follow-up. |
| 7 | The card's height takes room from the list on a small or no-notch display. | The card is capped at 20 rows; A5 renders the menu-bar presentation and a long request. |
| 8 | A VoiceOver user cannot hear a long request within Codex's 120 s. | The request returns to Codex's own prompt undecided. Stated in the README. |
| 9 | `PermissionRequest` hooks now run for up to 300 s in every session of an agent whose switch is on, also when the user answers in the terminal. | S2 showed a waiting hook does not block Claude's turn; the end conditions release it at the session's next event. |
| 10 | A5 and A6 edit the most contended files in the repo while other work is open. | Sequenced through the feature branch and `main` (section 8); never built beside another package in the same files. |
| 11 | Main-actor tests starve under the full parallel run. | No wall-clock waits; the full gate twice, not a filtered run. |
| 12 | A newer Claude Code or Codex changes what S2 and S5 measured. | Every unknown falls to "no decision". The on-device checks of 9.3 are repeated when a harness's hook behaviour changes. |

## 11. Open decisions

Everything in section 5 is `architect decided` where marked.

| # | Decision | Marked |
|---|---|---|
| H1 | The wording of the new `AGENTS.md` Safety rule (section 12). Safety rules change only with the owner, and this one defines what "explicit" means for every later change to this feature. | **needs Hunter**. Recommended: the text in section 12 as written. Until it is approved, A7 leaves `AGENTS.md` alone and the feature does not merge. |
| H2 | Which release carries it. | **Decided by the host session (2026-12-08): it ships after 0.2.0.** That follows the owner's standing rule that 0.2.0 holds for the onboarding and install work. Cutting the release that carries it is still the owner's, after the checks of 9.3 on his Mac. |

## 12. The proposed `AGENTS.md` change

Not applied by this plan's PR. WP-A7 applies it in the feature's PR once H1 is decided.

```diff
 - **Phone approval is opt-in and never auto-allows.** It is off by default. Anything other than a
   verified, signed `allow` produces no decision, and shell commands are never approvable remotely.
+- **Local approval is opt-in and never auto-allows.** Allow and Deny in the island are off by
+  default, per agent. Bellhop sends `allow` to a hook only for a click on Allow, an accessibility
+  press of it, or Command-Return after the pointer, keyboard focus or VoiceOver focus has moved
+  to the card inside the island, and only in an island the user opened by a click or the hot
+  key, for a request whose tool, working directory and whole request as rendered have been on
+  screen and unmoved for a second. That move must be the user's own and made since the island
+  was last opened: opening the island, the island moving under a still pointer, and VoiceOver
+  focus that Bellhop placed are not moves. The decision is bound to the request id the card
+  was armed for. Only allowlisted characters are drawn as themselves; the rest are written as
+  escapes, and a request that cannot be rendered whole inside its box can be denied, never
+  allowed. No global shortcut, plain Return, hover, peek, timer, rule, default or remembered
+  answer ever decides. Bellhop sends only the bare `allow` or `deny`: never `updatedInput`,
+  `updatedPermissions` or `interrupt`. Every other end produces no decision and leaves the
+  request with the agent's own prompt. Shell commands are approvable here because the person is
+  at the Mac; they stay unapprovable from the phone.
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
- **Every close of the phone channel consumes its entry** (5.1), including a pause and Codex's
  presence return while the island still holds the waiter, so a later signed reply is `late`.
- **Acknowledgements are otherwise unchanged.** A request ended at the Mac is not announced to
  the phone; a reply that arrives afterwards gets its one `late`, as today. Whether the phone
  page should be told sooner stays R7-3's question.
