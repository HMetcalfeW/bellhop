# Bellhop roadmap, December 2026

What Bellhop does today, what comes next and why, and the decisions only the owner can make.
Written on `main` at `86c53e4` (#43 merged). The first new feature, choosing the model when
starting a session, has its own buildable plan: `docs/plans/bellhop-model-picker.md`.

## 0. How to read this

**North star (owner, 2026-12-07):** the experience of one developer running many agents. Install
and first-run friction comes before internal work. No release for one feature.

**Ranking.** Items are ordered inside each horizon by two things: how directly they serve that
developer, and how strong the evidence is. Work that is already half built ranks above new work of
equal value, because finishing is cheaper than starting.

**Each item gives** the user value in one line, the evidence, a size, what it depends on, and the
signal that says it worked.

**Sizes.** S: one small PR. M: one PR of two or three packages. L: its own plan and four or more
packages.

**Evidence codes** (section 7 has the sources):

- `T1` to `T8`: demand themes from public issue trackers and launches, strongest first.
- `C`: a competitor ships it (section 7.2).
- `Q`: an entry in the project's work queue or a merged PR's review.
- `CR`: the independent code review of 2026-12-06 and its release order.
- `A`: the install and first-run audit done before 0.2.0 (finding numbers `F1` to `F12`, `O1` to `O8`).

Every open decision is marked `needs Hunter` (section 5) or `architect decided` with the reason.

## 1. Shipped: what Bellhop does today

From the git log, #1 to #47.

- **An island in the notch for Claude Code and Codex.** Collapsed wings with one dot per session,
  a peek when a session needs you or finishes, and an expanded list. Colour appears only in the
  state dot: needs you, your turn, working, error, ready. Rows show the title, the question or the
  exact command being asked, running subagents, and the agent's own icon (#3, #10, #15).
- **Jump to the session.** A click brings the right terminal tab forward, for Claude Code and for
  Codex, with a recovery notice when the tab is gone or Automation is denied (#4, #8, #13, #21, #38).
- **Every waiting request is kept.** Overlapping permission requests from subagents each stay
  listed, an answered Codex permission clears once its tool runs, and Ctrl-Opt-J cycles through
  waiting sessions in a stable order (#38, #47).
- **Where each session is working.** Worktree, branch and open pull request on the row; folders
  with the same name stay distinct (#22, #29, #34).
- **Find and resume.** Recent sessions, a session finder, resume for closed Codex terminals, and
  Codex sessions found from the process before their first event (#5, #16, #27, #46).
- **Start a task.** New Task picks Claude or Codex, a folder and a prompt, and opens an ordinary
  interactive session in Terminal. A failed start keeps the draft (#16, #38).
- **Usage at a glance.** Each harness's limit windows and reset times, read only from files the
  harnesses write locally, with a switch per harness (#16, #37).
- **Settings inside the island**, in the System Settings idiom: Sounds (built-in sounds, your
  files, clips from your music library), Hooks, General, About (#7, #11, #17, #19, #26).
- **Phone alerts.** Opt-in push notifications with QR pairing (#32). The approval path behind them
  (signed decisions, coordinator, decision server) is merged and off by default (#6, #12, #14, #36, #39).
- **First run and install.** A guided first run with a proven Connected state, Open at Login,
  notices for an update or a failed socket or hot key, a menu bar item on Macs without a notch,
  hooks that survive an uninstall, and a user-first README (#28, #42, #43, #44, #45).
- **Distribution.** Signed and notarized releases, a Homebrew tap, 0.1.0 published (#25, #30, #31, #40).
- **Under the hood.** Smart-title classifier core, not yet user-visible (#41). macOS CI on every
  PR, a merge gate, shared agent rules (#9, #20, #24, #33, #35).

## 2. Where the inputs were out of date

Two inputs to this roadmap described work as open that `main` already contains. The roadmap ranks
what is left, not what was listed.

| Input said | On `main` | What is left |
|---|---|---|
| CR finding 1: two subagents asking at once, one request disappears | Fixed by #38 (a waiting list per request) | The #38 review's medium note: a denial may leave a row waiting. Verify on a live session (N3). |
| CR finding 2: a Codex jump picks the newer process when two terminals share a checkout | Fixed by #38 | A check at the desk that the right tab comes forward (N3). |
| CR finding 3: the empty island sends a Codex user to Claude-only setup | Fixed by #38 and #43 | Nothing in code. Covered by the first-run check in N1. |
| CR finding 4: a failed launch loses the prompt | Fixed by #38: the launcher reports back and the draft is kept (`README.md`, "Start a task") | One case: the CLI starts and exits at once. It closes with the model picker (N4), which makes that case likelier. |
| CR release order step 2: a "jump to next waiting" shortcut | Shipped in #38 as Ctrl-Opt-J | Making the shortcut configurable (X6). |
| Onboarding (#43) waiting on CI | Merged | 0.2.0's hold condition is now met except for the release checks in N1. |

## 3. Now: the next one to two weeks

In order.

### N1. Ship 0.2.0

- **Value:** people installing Bellhop get the guided first run, the install fixes and the last
  week's features, instead of a 0.1.0 that predates the finder, New Task and phone alerts.
- **Evidence:** owner rule (hold 0.2.0 until onboarding and the install fixes land: they have).
  `A` F5, F6, O3. `CR` release order step 3.
- **Size:** S of agent work, then the owner's release.
- **Work:** the cask caveat text and a regenerated tap; confirm that #45's notice covers "an
  upgrade leaves the old version running" (`A` F5) and fix it if not; the two tests owed from
  #43's merge checks (uninstall clears the outdated flags; a notice and the setup guide shown
  together); release notes that lead with the install command; verify the public ZIP on a clean
  account.
- **Depends on:** N2 far enough that CI is green without reruns. Release tooling (#40) is merged.
- **Signal:** a Claude-only user and a Codex-only user each install from the tap and reach a first
  live session without help, in under five minutes (`CR`'s own acceptance for step 3).
- `needs Hunter` D5: cutting the release.

### N2. CI you can trust

- **Value:** a red check means a real bug. Today it often means a slow runner, and every merge
  waits on a rerun.
- **Evidence:** `Q`: on 2026-12-07 the hosted check failed on #38 (three times), #42, #43 and #48
  for load-sensitive tests, none a product bug.
- **Size:** M.
- **Work:** replace the wall-clock "under 100 ms" check in `scripts/test-hook.sh`; fix the
  oversize-body transport timeout; give the hook-process tests a production seam instead of real
  waits; settle the remaining approval, usage and follow-up flakes; add the missing lint gate.
- **Depends on:** nothing. In flight on `fix/ci-flakes`.
- **Signal:** twenty consecutive green runs of the required check on `main` and PR heads, with no
  reruns.

### N3. Check the core loop at the desk

- **Value:** the two things Bellhop must never get wrong, showing every request and jumping to the
  right tab, are confirmed on a real desktop and not only in tests.
- **Evidence:** `CR` release order step 1 ("Protect the core loop"). `Q`: the Codex terminal-focus
  item is merged with its desktop check outstanding; the #38 review's medium note on denials.
- **Size:** S. Mostly the owner's ten minutes; a fix only if a check fails.
- **Depends on:** the installed build from `main`.
- **Signal:** with two Codex terminals in one checkout, a click on each row fronts its own tab;
  two subagents asking at once both stay listed until answered; a denied request leaves no row
  stuck on "needs you".

### N4. Choose the model and effort in New Task

- **Value:** start a session on the right model without typing `/model` after it opens.
- **Evidence:** owner request (2026-12-07). `C`: the first-party agent view dispatches with
  `--model` and `--effort`; Claude Squad sets a program per session. `T1`: with limits the loudest
  complaint, choosing a cheaper model per task is the user's main lever.
- **Scope note:** the Codex list in this version is the catalog built into the installed Codex,
  read offline, plus a custom ID. The account's own list is D10.
- **Size:** L. Four packages; see `docs/plans/bellhop-model-picker.md`.
- **Depends on:** nothing merged. It does not wait for #49: whichever of the two lands second
  merges `main`. Both edit `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/Snapshot.swift`,
  `Sources/Bellhop/App.swift`, `Sources/BellhopHook/main.swift`, `scripts/test-hook.sh` and
  `README.md`; #49 also changes `scripts/test.sh` and `Tests/BellhopTests/PanelGeometryTests.swift`,
  which the picker's acceptance runs rely on.
- **Signal:** a session launched with Opus and high effort shows "Claude Code · Opus …" on its row
  at its first event; no permission flag appears in any command Bellhop builds; a CLI that exits at
  once leaves the draft in the panel.

### N5. Land what is in flight

- **Value:** finished work reaches the installed app, and review attention is not spread over
  half-done branches.
- **Evidence:** `Q`. `T2` for both: the subagent tree shows which agent is waiting, smart titles
  say what a session is about.
- **Size:** #49 Codex subagent tree: M to finish (conflicts with `main`, worker-state findings,
  the owner's VoiceOver check). #48 smart titles WP2: waiting on CI. Then smart titles WP4 (the
  service, cache, limits and Recents override), M, and WP5 (the settings pages, docs and the
  credentials clause in `AGENTS.md`), L.
- **Depends on:** N2 for green CI. WP5 depends on WP4. Users cannot turn smart titles on until
  WP5 lands, so WP4 without WP5 ships nothing.
- **Signal:** a Codex session's subagents are named and clickable; a user can switch smart titles
  on in Settings and see a session titled by what it is doing.

## 4. Next and Later

### Next: the month after

In order.

**X1. Answer in the notch: Allow and Deny.**
- Value: answer a permission request where you see it, without switching windows.
- Evidence: `T3`, the clearest gap. Every notch competitor ships it (`C`: Vibe Island, Perch), and
  one charges for it. `T2`: users report missing prompts for ten minutes or more.
- Size: L, its own plan and a security review.
- Depends on: the approval coordinator's end conditions (X2, first package). `needs Hunter` D1.
- Signal: Allow or Deny on a waiting Claude or Codex row resolves the request in under a second,
  the harness proceeds, and nothing is ever allowed without an explicit click or key in the open
  island.
- Answering a multiple-choice question with 1 to 4 is a second step, after a spike shows whether a
  hook can carry the answer. Typing into the terminal on the user's behalf is not the plan.

**X2. Phone approvals, finished.**
- Value: approve a safe request from your phone when you are away from the Mac.
- Evidence: `T4` (remote and phone control). `Q`: pairing (R7-1) and docs (R7-2) are reviewed;
  R7-3 (page services, phone approval hooks, coordinator), R7-4 (pairing flow, Phone page), R7-5
  (Approve from Phone, hook entries, README) and the new end conditions are unbuilt. `CR` release
  order step 4.
- Size: four packages of M.
- Depends on: nothing new. The coordinator work in R7-3 comes first because X1 uses it.
- Signal: a paired phone approves a file edit; a shell command cannot be approved remotely; a
  request ends on the phone when the session moves on or the owner returns to the Mac.

**X3. Limits before they bite: a usage forecast from local data.**
- Value: know that a session is near its context limit, or that the five-hour window is nearly
  spent, before work stops.
- Evidence: `T1`, the strongest theme by a wide margin (public issues with 1,505, 887 and 630
  comments). `C`: Vibe Island tracks quota for five providers.
- Size: M.
- Work: context percentage and cost on the row, a countdown to reset, and a peek at a threshold,
  all from the status line data Claude Code already hands Bellhop and the files Codex writes.
- Depends on: the usage switches (#37). No account endpoint (D2).
- Signal: a row shows context used; the island peeks once when a window passes a threshold the
  user can set.

**X4. Say why it is waiting.**
- Value: the row and the phone push say what the agent needs, not "waiting for your input".
- Evidence: `T2` (cmux's founders name this exact gap). `C`: cmux's attention rings.
- Size: M.
- Work: take the hook events Bellhop does not yet use (agent needs input, elicitation, permission
  denied, after compaction) and show their reason; smart question summaries arrive with N5.
- Depends on: N5 for summaries. `needs Hunter` D6: new events mean one more change to the user's
  hook configuration.
- Signal: each waiting row states the reason in the agent's words or a summary of them.

**X5. Updates without Homebrew.**
- Value: Bellhop updates itself, and an update never leaves the old version running.
- Evidence: north star (install friction). `A` F5. `Q`: the release-updates item.
- Size: L.
- Depends on: `needs Hunter` D7 (a public appcast URL and a signing key). N1.
- Signal: an installed 0.2.x offers the next version and restarts into it with hooks intact.

**X6. Small UX wins, batched into two PRs.**
- Value: fewer rough edges in daily use.
- Evidence: `Q`, `A`, `C`.
- Size: S each.
- Work, user-facing first: the live model on the row when it changes mid-session (the model-switch
  hook) and the effort beside it; a configurable waiting-session shortcut; no sound when the
  session's own terminal is already in front (`C`: Notchi); exact-tab jumps in Ghostty 1.4; an
  explanation for sessions that never show (`A` F8); whatever #43 and #45 left of the silent
  failures in `A` F9;
  minimum CLI versions stated (`A` O7); the cask name in the README (`A` F11).
- Then hygiene: honour the test home in the hooks check, recycled process IDs in liveness, Codex
  spool ordering, sweep metadata, escaped rollout paths, keep the newest three backups (`A` F10),
  the #16 follow-ups.
- Depends on: N4 for the model items.
- Signal: each has a test; none needs a design.

**X7. A pilot with six Mac developers.**
- Value: evidence from people who are not the author about where waiting time goes.
- Evidence: `CR` (measure blocked-wait time before and after).
- Size: S of engineering, the rest is the owner's time.
- Depends on: N1 (a release to install), ideally X1.
- Signal: a before and after number for time blocked per day, and the top three complaints.
- `needs Hunter` D8.

### Later

Not ordered beyond the first three.

**L1. Background sessions.** Show sessions started with `claude --bg`, which are invisible today,
with their state and an attach on click. Evidence: `C` (first-party agent view), `T2`. M after a
spike. `needs Hunter` D3.

**L2. "Where was I."** One card on unlock or return: what finished, what waits and why. The same
context in the phone push. Evidence: `T2`, `C` (Perch). M. Depends on X4.

**L3. A worktree per task from New Task.** Start the session in a fresh worktree so two agents
never collide. Evidence: `T5`, `C` (Conductor, Claude Squad, agent view; Codex has a `--worktree`
flag). M. Depends on N4.

**L4. Usage history.** A thirty-day view of cost and tokens from local data. Evidence: `T1`,
`C` (Notchi). M. Depends on X3.

**L5. More terminals and agents.** Warp, cmux and others for jump; other agents through the
existing socket envelope. Evidence: `T8`. S to M each, on demand from the pilot.

**L6. Library sounds from Spotify.** L, and it needs the owner's Spotify app registration. No
demand evidence. `needs Hunter` D9; the recommendation is to drop it.

**L7. A decision relay and the Drydock items.** Blocked on Drydock itself. Revisit when it is live.

## 5. Decisions for Hunter

Each is `needs Hunter`. None blocks N1 to N5 except D5.

| # | Decision | Why it is the owner's | Recommendation |
|---|---|---|---|
| D1 | **Allow and Deny in the notch** (X1) | Local approval is not remote approval, so the rule "shell commands are never approvable remotely" does not cover it. But it is the same reviewed security path, and `AGENTS.md` has no rule for it yet. | **Yes, as its own plan.** Off by default. A decision needs an explicit click or key while the island is open and shows the exact command; no global shortcut approves; nothing is remembered or auto-allowed; shell commands are approvable locally because the person is at the Mac. Add a "Local approval" rule to `AGENTS.md` in the same PR, and require the security review the phone path had. |
| D2 | **Reading account usage and rate-limit endpoints** | `AGENTS.md` forbids usage and OAuth endpoints. Codex's app-server offers `account/rateLimits/read` and `account/usage/read` without Bellhop touching a credential. | **Keep the ban.** Build X3 from local data only. Revisit only if local readings prove too stale to forecast from, and then only through Codex's own app-server, never an OAuth call. |
| D3 | **`claude --bg` and `claude agents --json`** (L1) | Reading `claude agents --json` is a local command that returns state and no credentials. Dispatching background sessions is different: the first-party dispatch defaults include `--permission-mode`, which `AGENTS.md` bans. | **Show, do not dispatch.** Allow the read-only command after a spike. Bellhop does not start background sessions until there is a way to do it with only `--model` and `--effort`. |
| D4 | **Multiple accounts** | Demand is real (`T7`, 274 comments on one issue). Switching accounts means handling credentials. | **No.** Bellhop does not hold or switch credentials. If a harness writes the active account to a local file, showing its name on the row is fine. |
| D5 | **Cut 0.2.0** | Releases are the owner's. | **Cut it when N1's checks pass and CI has been green twice in a row.** The model picker rides the next release with the rest of N5. |
| D6 | **New hook events** (X4, X6) | Each new event is another entry Bellhop writes into the user's hook configuration, and existing users must update. | **Yes, once.** Add all the new events in one installer change, so users see one Update prompt and not five. |
| D7 | **In-app updates** (X5) | Needs a public appcast URL and an update-signing key that only the owner can create and keep. | **Yes, after 0.2.0.** It removes the upgrade friction the audit found. |
| D8 | **The pilot** (X7) | The owner's time and contacts. | **Run it after 0.2.0**, with X1 in the build if it is ready. |
| D9 | **Spotify sounds** (L6) | Needs the owner's developer registration. | **Drop it** unless the owner wants it for themselves. |
| D10 | **The account's Codex model list, through `model/list` on Codex's app-server** (N4) | It would show exactly the models the signed-in account can use. When Bellhop runs it, the app-server may refresh its model list online with the user's sign-in, and it writes thousands of files into the Codex home. Bellhop reads no credential, but `AGENTS.md` does not name the call either way. | **Not in the first version.** The picker ships with the catalog built into the installed Codex, read offline, plus a custom ID. Approve this only if that catalog proves wrong in daily use. If approved, add one sentence to `AGENTS.md` Safety in the same PR: `model/list` is allowed; the two account usage calls are not. |

## 6. Out of scope, and why

Things competitors do that Bellhop should not.

| They do | Who | Why not Bellhop |
|---|---|---|
| Full session control from a phone or browser | Happy, VibeTunnel | Bellhop's phone path is alerts and narrow, signed approvals. A remote terminal is a far larger attack surface and a different product. |
| A diff pane with inline comments, stage and revert | Codex app, Conductor | Bellhop points you at the session; the editor and the harness own review. A link to the open pull request is already on the row. |
| Keep or discard a task's changes | Conductor, Claude Squad | Destructive git actions from a notch are one stray click from lost work. L3 creates worktrees; it never deletes them. |
| "Always allow" rules and auto-approval | Several | A wrong rule approves silently forever. Permission policy belongs to the harness's own settings. |
| Typing a free-text reply into the terminal from the notch | Perch | It means injecting keystrokes into another app. X1 answers through the hook's own decision channel or not at all. |
| Monitoring agents on remote hosts over SSH | Vibe Island | It needs stored host access. Bellhop holds no credentials. Revisit if the pilot asks. |
| Thirty agents | Vibe Island | Two done well beats thirty done thinly. Other agents can already send the socket envelope (L5). |
| Reading quota from provider accounts | Vibe Island | See D2. |
| Paid tiers for approvals and jump | Vibe Island | Bellhop is MIT-licensed and free. |

## 7. Evidence

Public sources, gathered 2026-12-07.

### 7.1 Demand themes, strongest first

| # | Theme | Evidence |
|---|---|---|
| T1 | Usage drain and limits | claude-code issues #16157 (1,505 comments) and #38335 (887); codex issues #14593 (630), #28879 (211), #23794 (172) |
| T2 | Which agent needs me, and why | reports of missed prompts for ten minutes or more; cmux's launch notes that the harness's own notification says only "waiting for your input" |
| T3 | Act without switching windows | every notch competitor ships approve and answer |
| T4 | Remote, phone and multi-machine | codex issues #10450 (179) and #9224 (59); Happy and VibeTunnel exist for this alone |
| T5 | Worktree collisions | Conductor, Claude Squad and the first-party agent view all create a worktree per task |
| T6 | Review flow | diff, keep or discard in the Codex app and Conductor |
| T7 | Multiple accounts | claude-code issue #18435 (274); codex issue #20500 (35) |
| T8 | Agent and terminal breadth | competitors list up to thirty agents and six terminals |

### 7.2 Competitors

| Tool | What it does that Bellhop does not |
|---|---|
| Vibe Island (paid) | Allow and Deny, answers and plan review in the notch; thirty agents; SSH hosts; quota for five providers |
| Perch (MIT) | Approve and answer keys; read and reply from the notch; a "Where was I" card; more terminals |
| Notchi | A thirty-day cost and token view; no sound when the terminal is focused |
| Claude Code agent view (first-party) | Background sessions you can peek at and reply to; dispatch with a model and effort; a worktree and draft PR per task |
| Codex app | Automations feeding a review queue; a diff pane |
| Conductor, Claude Squad | A worktree per task, then diff, checks, keep or discard |
| cmux | Attention rings that carry the reason a session waits |
| Happy, VibeTunnel | Full session control from a phone or browser |

### 7.3 Working documents

The code review (`CR`), the install audit (`A`) and the work queue (`Q`) are local working
documents and are not in this repository. This roadmap restates what it uses from them.
