# Bellhop: the first run, and a README for users

Three work packages: two in parallel, then one. One branch, one PR. `AGENTS.md` binds every
builder (commit with `--signoff`, draft PR, tests for the positive and the negative case, render
and look). The user-level playbook (`~/.claude/skills/playbook/SKILL.md`) applies where
`AGENTS.md` is silent.

The new README is drafted in full in `docs/plans/bellhop-onboarding-README-draft.md`.

Positions: **x** is measured from the island body's left edge (560 pt wide), as in
`docs/plans/bellhop-apple-settings.md` (the "settings plan"), whose kit, tokens and colour rule
this plan reuses unchanged.

## 0. Decisions on record

Owner, 2026-12-07: "We should improve the user UX here and the ReadMe for users." The brief fixes
the wording ("Connect", not "hooks"; "hooks" stays in advanced copy), the five states, and that
the guidance goes away once a first session appears.

**Needs Hunter.** Each has a default, so no builder waits; each is one rule to reverse.

| # | Question | Default built | Why it is the owner's call |
|---|---|---|---|
| H1 | Should the island open by itself at launch while Bellhop is not set up and no agent is connected? | Yes | It is the only thing a new user sees: Bellhop has no Dock icon, no window and no menu-bar item, and with no sessions the collapsed island is the bare notch (`docs/screens/0-idle-notch.png`). But it is an app opening UI unasked, at every launch until something is connected. One click anywhere closes it. If no: delete the call in `show()` and change one README sentence (section 7). |
| H2 | When a set-up user later disconnects every agent, should the Connect card come back? | Yes | The brief says the guidance "goes away for good". Read strictly, a user with nothing connected would get an empty island with no hint, which is the report this plan answers. Built: the welcome, the waiting state and the first-session peek never return; the Connect card returns only while no agent is connected. It replaces today's `hooks: not installed · Install` row, which did the same job. |
| H3 | When does the next release ship? | Not decided here | Homebrew installs 0.1.0 until a release is cut, and 0.1.0 has no Connect button. The README draft carries one sentence for 0.1.0 users. Releases are the owner's (`AGENTS.md`, Safety). |

**Architect decided.**

| # | Decision | Why |
|---|---|---|
| A1 | **One component, the setup guide, in the session list's empty state.** A lead line, one row per agent in an inset group, a footer line. No window, no sheet, no stepper. | The island is the app. The group is the settings plan's Hooks group (S1, S9), so "Connect" here and the switch there look like the same thing, which they are. |
| A2 | **The guide draws real hook state, never its own memory of a click.** The controller holds one copy of the hook state and feeds both the guide and Settings → Hooks. Every entry point runs through one function. | The report was a click with no visible result. A guide that remembers "clicked" can disagree with the file; one that reads the file cannot. It also keeps the guide, the Hooks page, the right-click menu and the CLI in step (section 5). |
| A3 | **The main message is the lead line, 13 pt primary**, not the row's 11 pt status. | Rendered both ways (`variant-C-next-step-in-row`): "Start a new claude session" at 11 pt under the row's name is the quietest text on the card. The lead is the first line read. |
| A4 | **Detection is a hint, never a gate.** A detected agent gets the white Connect button, an undetected one the grey Connect button and "Not found on this Mac". | Detection can miss a custom install. A card with no button for a missed agent is a dead end in the first minute. |
| A5 | **Claude Code is detected by `~/.claude/` or a `claude` executable in `CodexLocator`'s bin directories, not by `Marks`.** Codex by `CodexLocator.resolve()` or its home directory. | `AgentIcon.order(agent: "claude")` (`Marks.swift:36`) matches the Claude desktop app and the editor extension. A CLI-only user would read "Not found", and a desktop-app-only user "Found". `Marks` stays the icon source. |
| A6 | **"Already open" sessions get static copy for Claude, and the existing check for Codex.** | Measured on a Mac with the native installer: a running `claude` has the process name `2.1.337` (its version; the binary is `~/.local/share/claude/versions/<version>`), an npm install runs as `node`, and the editor extension bundles its own binary. A name match on the process table finds none of them; a correct check reads the arguments or the path of every user process and knows each install layout. That is not cheap, and a miss would print "none open", which is worse than a sentence that is always true. Codex is different: `codex-install` already exits 3 when a `codex` process started before `hooks.json` changed (`CodexInstaller.hasStaleHost`), so "Restart Codex" appears exactly when it is needed, at no new cost. |
| A7 | **The first session ever seen peeks once.** | A session that has started and not yet been prompted is "ready", and the quiet rule (`RowText.isQuiet`, `RowText.swift:397`) hides the wings for it: the collapsed island stays a bare notch (`setup-5-first-session-collapsed.png`). "It appears here" would be false until the first prompt. The existing peek draws it with no new view (`setup-5-first-session-peek.png`). |
| A8 | **An upgrade never sees the guide.** `setupDone` is decided once, at the first launch that has no stored value: done if a hook is already present, otherwise not. | The user who reported this has hooks installed and sessions showing. A welcome card on their next upgrade would be noise. |
| A9 | **No permission is explained in the guide.** Automation, Apple Music and the login item keep their own in-context prompts; the README gains a Permissions list. | Each prompt already follows a click that explains it, with a usage string (`Resources/Info.plist:27-30`), and each denial already has a recovery in place: the island's "Allow Bellhop to control your terminal in Automation settings." with its button (`Jumper.swift:132`), the Apple Music tab's own message. The login item is off until the user switches it on. A warning about a prompt that may come later is one more thing to read on the one screen with a single job. |
| A10 | **The header reads "Welcome to Bellhop" until setup is done**, then "No sessions" as today. | Rendered three ways (`variant-A`, `variant-B`). "No sessions" over a welcome card repeats the complaint; "Set up Bellhop" is wrong once an agent is connected. |
| A11 | **"Details" and "Troubleshooting" open two README anchors in the browser**, both compile-time constants built on `AboutInfo.repositoryURL`. | The same class as the About page's GitHub row (settings plan 8.7): never a URL from data, so the allow-list is not involved. Explaining it in the island would be a second page. |
| A12 | **Settings keeps the word "Hooks"**; the right-click menu keeps its items (settings plan S16). | The brief keeps "hooks" for advanced copy, and the owner approved that page on 2026-12-06. The README says once that Connect and the switches are the same thing. |
| A13 | **Only the button is a target; the row is not.** | Settings plan S9: a stray click on a 540 pt row must not edit `~/.claude/settings.json`. |
| A14 | **The README draft is its own file**, not an appendix. | It is 520 lines; the plan stays reviewable. |
| A15 | **No "Connect all", no "Not now", no detection of other agents.** | Two rows. A dismiss button needs its own state and a way back. |

## 1. Goal

A user who runs `brew install --cask hmetcalfew/bellhop/bellhop` and opens Bellhop is told, in the
island, which agents were found, connects one with a click, sees that it worked and what to do
next, and sees their first session arrive. The README says the same in its first screen.

## 2. Non-goals

- **Hook logic.** `bellhop-hook` and everything in `Sources/BellhopHook` are not edited: the same
  commands, files, backups and exit codes. `CodexHooks.swift` is not edited either.
- **Settings.** The Hooks page, its switches, its confirm line, its copy, the root's Hooks value.
  No row is renamed.
- **The right-click menu's items and titles** (its handlers change which function they call, A2).
- **The session list with sessions in it**, the peek's look, the quiet rule, the collapsed island.
- **Permissions**: no usage string, prompt or recovery changes (A9).
- **Detecting running Claude sessions** (A6), a dismiss button, a "Connect all" button, other
  agents, a tutorial for the rest of the app.
- **Phone approval**, which the README does not describe today. Documenting it is a separate change.
- **A release** (H3), the cask, the tap.
- Deferred item F7 (hooks under `BELLHOP_HOME` in the app): the app's file checks get a test seam
  here (section 6), not a redirect.

## 3. What was verified

| Fact | Where |
|---|---|
| The reported prompt is the mono row `hooks: not installed · Install`; the click ran `install` and then only re-read a Bool, so the row vanished with no other change. | `IslandView.swift:896-913`, `IslandController.swift:912-914` |
| With no session the collapsed island is the bare notch; the app is `LSUIElement`. | `IslandView.swift:280`, `Resources/Info.plist:23` |
| An island opened without the pointer in it stays open until the pointer enters and leaves, a click elsewhere, or the hot key. | `IslandController.swift:616-628`, `:453-456` |
| The cask is `bellhop` in `HMetcalfeW/homebrew-bellhop`: `brew install --cask hmetcalfew/bellhop/bellhop`, into `/Applications`, macOS 14 or later. The published 0.1.0 cask has no `uninstall quit`, so "quit Bellhop first" stands. | the tap's `Casks/bellhop.rb`; `scripts/update-homebrew-cask.py:49-67` |
| `bellhop-hook status` prints `Bellhop hooks: n/13 events installed` and exits 0 only at 13 of 13, else 1. | `Installer.swift:97-106` |
| `codex-status` exits 0 trusted, 1 not or not fully installed, 2 untrusted, 3 trusted but a running Codex (VS Code or a terminal session) needs a restart, 4 trust unknown, 5 `hooks.json` unreadable or unwritable. The README's "3 reload VS Code" is out of date. | `CodexInstaller.swift:7-8`, `:251-270`; `main.swift:51-53` |
| Claude install: a backup `settings.json.bellhop-backup-<time>` beside the file, then only Bellhop's entries change. Failures print `Could not parse …; not touching it.` or `Could not write …` and exit 1. | `Installer.swift:173-222` |
| Codex install also has Codex record trust in `config.toml`, through `codex app-server`, after backing it up. So "nothing else" needs that clause for Codex. | `CodexRPC.swift:175-196`, `CodexInstaller.swift:136-152` |
| The app's Claude check is a text search of the real `~/.claude/settings.json`, called from six places. | `IslandController.swift:1540-1545` |
| The settings state is built on the first gear press, and today's hook plumbing writes only into it. | `IslandController.swift:331-361`, `:1014-1056` |
| PR #37 (draft, `feat/usage-settings`) edits `IslandView.swift`, `IslandController.swift`, `Snapshot.swift`, `SystemSettings.swift`, `SettingsMenuView.swift`, `SettingsModel.swift`, `SettingsTypes.swift`, `App.swift`, `README.md` and four test files. | `gh pr diff 37 --name-only` |

## 4. The first run

### 4.1 When the guide shows

`setupDone` is a stored Bool with three readings: absent, false, true (`UserDefaults`, key
`setupDone`).

| Moment | Rule |
|---|---|
| Launch, value absent | Stored as `true` when a hook is already present (either file mentions `bellhop-hook`) or a session was restored from the spool; otherwise `false` (A8). |
| Launch, `false`, no hook present, no session | The island opens expanded, without taking the keyboard (H1). |
| Empty session list | The guide shows when `setupDone` is false, or when no hook is present (H2). Otherwise today's "No active sessions" line, unchanged. |
| The first session enters the store | `setupDone` becomes true. If the island is collapsed it peeks that session once, for the usual duration of its state (A7). If it is open, the guide gives way to the session's row. |
| After that | No welcome header, no waiting state, no peek for being first. The Connect card alone can return (H2). |

"A hook is present" is the free check both files already get: `Hooks.isInstalled()` and
`CodexHooks.mentionsHook(at:)`. No process is started for it.

### 4.2 Layout (`setup-1-not-connected.png`)

Inside the list's 10 pt side padding, top to bottom:

| Block | Height | Content |
|---|---|---|
| Lead | 28 | One line at x 20, 13 regular primary. The word `claude` is `Theme.mono(12)`. |
| Group | 48 per row | `SettingsRow`, x 10 to 550, hairline from x 56. Icon 24 pt at x 20: `HarnessIcon` when an icon is found, else `SettingsTile` with the fallback glyph on `fillTile` (as the Hooks page). Name 13 regular primary at x 56; under it the status, 11 regular, tertiary or secondary, after an optional 6 pt dot. The control ends at x 540. |
| Footer | 24 | 11 regular at x 20, 6 pt under the group: tertiary, or secondary when it says what to try. Then the link, 8 pt after the text: 11 regular secondary with `arrow.up.right` 8 semibold; primary under the pointer. |
| History | 32, only with history | Today's notice row with nothing but "Show history" / "Hide history" at its trailing end. |

The guide is 148 pt; the island is 213 pt tall without history and 245 with (notch 37).

Controls: **Connect** is `SettingsSmallPrimaryButton` for a detected agent and
`SettingsGroupButton` for an undetected one. **Try Again** is the primary form, **Repair** the
group form. While a command runs the button stays at 40 % and is not a target. Connected is
`checkmark` 10 bold and "Connected" 12 medium, both secondary: no hue, because nothing is green
for being fine (settings plan S2). Hue appears only in the amber and red dots and in real provider
icons.

### 4.3 States and copy

The five states of the brief, and what decides each:

| State | When | Render |
|---|---|---|
| not-connected | no agent connected, nothing running, nothing failed | `setup-1-*` |
| connecting | a command is running | `setup-2-connecting` |
| connected-waiting | at least one agent connected, no session yet | `setup-3-*` |
| failed | a command failed, or Codex did not trust the hooks | `setup-4-*` |
| first-session-seen | a session entered the store: no guide | `setup-5-*` |

The lead, the rows and the footer are each chosen by their own rule, so a card can show one agent
connected and the other failed (`setup-4-failed-codex-untrusted.png`).

**Header.** "Welcome to Bellhop" while `setupDone` is false; otherwise today's "No sessions".

**Lead** (first match):

| Condition | Lead |
|---|---|
| Claude Code and Codex connected, Codex needs a restart | Connected. Start a new `claude` session, or restart Codex, and it appears here. |
| Both connected | Connected. Start a new `claude` or Codex session and it appears here. |
| Claude Code connected | Connected. Start a new `claude` session in a terminal and it appears here. |
| Codex connected, needs a restart | Connected. Restart Codex and its sessions appear here. |
| Codex connected | Connected. Start a new Codex session and it appears here. |
| A status not read yet | Checking for Claude Code and Codex… |
| `setupDone` (the card has returned) | No agent is connected. Connect one to see its sessions here. |
| Both found | Found Claude Code and Codex on this Mac. Connect the ones you use. |
| One found | Found Claude Code on this Mac. Connect it to see its sessions here. (or Codex) |
| None found | No agent found on this Mac. Install Claude Code or Codex, then connect it. |

"Connected" means: Claude Code with every event installed (`isComplete`); Codex `active` or
`needsReload`. Codex `trustUnknown` (no `codex` found, no answer), `untrusted` and `error` are not
Connected: they are the failed state, with Try Again.

**Rows.**

| Agent state | Status line | Dot | Control |
|---|---|---|---|
| Either, not read yet | Checking… | | none |
| Claude Code, none installed, found | Adds Bellhop’s hooks to ~/.claude/settings.json | | Connect |
| Codex `notInstalled`, found | Adds Bellhop’s hooks to ~/.codex/hooks.json and has Codex trust them | | Connect |
| Either, none installed, not found | Not found on this Mac | | Connect (grey) |
| Either, installing | Connecting… | | Connect at 40 % |
| Either, removing | Disconnecting… | | none |
| Claude Code, all events | Waiting for the first event… (Receiving events once one came) | | Connected |
| Claude Code, some events | Some hooks are missing | amber | Repair |
| Claude Code, a command exited non-zero | Couldn’t update ~/.claude/settings.json | red | Try Again |
| Claude Code, `status` unreadable | Couldn’t read ~/.claude/settings.json | red | Try Again |
| Codex `active` | Waiting for the first event… (Receiving events once one came) | | Connected |
| Codex `needsReload` | Restart Codex to load the hooks | amber | Connected |
| Codex `trustUnknown` | Couldn’t confirm Codex trusts the hooks | amber | Try Again |
| Codex `untrusted` | Codex hasn’t trusted the hooks yet | amber | Try Again |
| Codex `error` | Couldn’t update ~/.codex/hooks.json | red | Try Again |

A status with a dot is secondary; the others are tertiary. The Codex path shown is
`CodexHooks.defaultHooksURL()` with the home directory written as `~`, so `CODEX_HOME` shows.
Connect, Try Again and Repair all run the install command, as Repair does on the Hooks page.

**Footer** (first match), with its link:

| Condition | Footer | Link |
|---|---|---|
| Claude Code failed, output has `Could not parse` | The file isn’t valid JSON, so Bellhop left it untouched. Fix it, then try again. | Troubleshooting |
| Claude Code failed, output has `Could not write` | Bellhop couldn’t write the file. Check its permissions, then try again. | Troubleshooting |
| Claude Code failed otherwise | Try again. If it keeps failing, Troubleshooting has a command that shows why. | Troubleshooting |
| Codex `error` | Check that ~/.codex/hooks.json is valid JSON and writable, then try again. | Troubleshooting |
| Codex `untrusted` | Try again. If it stays untrusted, Troubleshooting has a command that shows why. | Troubleshooting |
| An agent is connected | Sessions that were already open won’t show until you restart them. | Details |
| Otherwise | Bellhop saves a backup first and changes nothing else. | Details |

Links: Details opens `https://github.com/HMetcalfeW/bellhop#what-connect-changes`;
Troubleshooting opens `…#nothing-showing`. Both headings are in the README draft.

Every lead and footer fits one line: at most 520 pt at its size. A test measures each string.

### 4.4 Keyboard and accessibility

- With the island key (a click or the hot key; an island opened at launch never is), the arrows
  reach the guide's live buttons top to bottom, then "Show history". Return presses. The links are
  reached by pointer and by accessibility, as in settings.
- The click guard that drops a click just after the island opens applies to the buttons, as it did
  to Install.
- Each button is its own element: "Connect Claude Code", "Try again, Codex", "Repair Claude Code".
  A row's name and status are one element, and a connected row's value is "Connected". The lead is
  text; when it changes after a command, VoiceOver is moved to it. A dot never carries meaning
  alone.
- Increase Contrast and Reduce Motion: nothing new. The guide uses `Theme` levels and no motion of
  its own.

## 5. One state, four entry points

| Entry point | Today | After |
|---|---|---|
| The empty island | `installHooks()`: runs `install`, re-reads a Bool | Connect: `runHook(agent, .installing)` |
| Settings → Hooks | `runHook`, result written to the settings model only | The same function; the result goes to the shared state |
| Right-click menu | Its own calls; Settings is not told | The same function |
| `bellhop-hook install` in a terminal | Seen when the island next opens | Seen when the island next opens: the guide reads `status` on every open while it is live |

The controller keeps one hook state: Claude's `ClaudeHookStatus`, Codex's `CodexHookState`, the
command running for each agent, and the reason of Claude's last failure. One function changes it,
then copies it to the settings model when there is one and rebuilds `ui.setup`. `runHook` marks
the command running, runs it, and ends in a status read whether or not settings were ever opened.

While the guide is live, each time the island opens expanded (and at launch) the controller runs
`status` and `codexHooks.refresh()`. Before the first answer Claude is seeded from the free check:
no mention of the hook is "none installed", a mention is "not read yet". When the guide is not
live nothing new runs.

## 6. Work packages

Order: **WP1 and WP2 in parallel** (disjoint files), **then WP3**. One branch, `feat/onboarding`,
one draft PR (`AGENTS.md`: fold related work into one PR).

**Base for all three: `main` after PR #37 has merged.** WP1 touches only new files and may start
earlier; WP2 and WP3 edit files #37 edits. Before WP2 or WP3 starts:

```sh
git fetch origin
git show origin/main:README.md | rg -n "Show Claude usage"     # one line: #37 is in
```

No output: stop and report; do not build on #37's branch.

**Reference, not a base.** The mock-up code is static (`ProtoSetup.swift`, literal data, a global);
none of it ships. Paths in section 9.

### WP1: the setup model (no views)

**Files owned:** new `Sources/Bellhop/Setup.swift`, new `Tests/BellhopTests/SetupTests.swift`.
Nothing else.

**Spec.** Pure values and functions; nothing reads a file except `AgentDetection`, through
closures.

- `SetupAction` (`connect(HookAgent)`, `openDetails`, `openTroubleshooting`), `Hashable`.
- `ConnectFailure`: `invalidFile`, `notWritable`, `other`, from an install's output (4.3's footer
  table).
- `SetupInputs`: Claude status, Codex state, running commands, Claude's failure, which agents were
  found, `setupDone`, the Codex hooks path as shown.
- `SetupGuide(_ inputs:)`: the header, the lead as pieces (text, mono or not), two `SetupRow`s
  (agent, name, status, dot, level, control), the footer, whether the footer is a problem, the
  link, and the state of 4.3's first table. 4.3's tables are the spec, word for word.
- `SetupLayout`: 28, 48, 24 and the guide's height.
- `SetupPolicy`: `doneAtFirstLaunch(stored:hookPresent:hasSessions:)`,
  `showsGuide(done:hookPresent:)`, `opensAtLaunch(done:hookPresent:hasSessions:)`,
  `peeksFirstSession(done:collapsed:)` (4.1).
- `AgentDetection.found(home:environment:fileExists:isExecutable:)` (A5). It reuses
  `CodexLocator.systemBinDirs`, `homeBinDirs` and `resolve`.
- `SetupLinks.details`, `SetupLinks.troubleshooting`: `AboutInfo.repositoryURL` with the fragments
  `what-connect-changes` and `nothing-showing`.
- Named demo inputs, one per render in WP3's table.

**Tests.** Positive: every row of 4.3's lead, row and footer tables, one case each; every policy
row of 4.1; detection finds Claude Code by `~/.claude/` alone and by `~/.local/bin/claude` alone,
and Codex by a located binary and by its home directory alone, all in a temp home; both links are
https, host `github.com`, with their fragment. Negative: the Claude desktop app's presence does
not make Claude Code found; an empty temp home finds nothing; an undetected agent still has a
Connect control; a running command leaves no live control on its row; Codex `untrusted` and
`error` are not "connected" and never produce a "Connected." lead; a Claude failure wins the
footer over a connected Codex; `Could not parse` output is `invalidFile`, empty output and a crash
are `other`; `showsGuide` is false when done with a hook present; `opensAtLaunch` is false with a
hook present, with a session, and when done; `peeksFirstSession` is false when done or when the
island is open; no lead or footer contains the word "hook" except the row statuses and the
"Bellhop’s hooks" clause (the brief's wording rule, pinned by listing the allowed strings); every
lead measures at most 520 pt at 13 pt and every footer with its link at most 520 pt at 11 pt.
Output paths: both agents by every state; found and not found; `setupDone` false and true.

**Acceptance**

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh unit --filter Setup       # a non-zero test count, all passing
git status --short                        # exactly the two new files
```

**Suggested line:** `feat(setup): setup guide state, copy and launch policy`.

### WP2: the README

**Files owned:** `README.md`. Nothing else.

**Spec.** Replace `README.md` with the draft, from below its first rule. Section 7 lists what
moved and what was corrected. If `main` changed the README after `3a2401a` and #37, carry that
change into the matching section. Do not add features the app does not have.

**Acceptance**

```sh
rg -n "^## Quick start$|^## Nothing showing\?$|^### What Connect changes$" README.md      # three lines
rg -c "brew install --cask hmetcalfew/bellhop/bellhop" README.md                          # 1
rg -n "reload VS Code, 4" README.md                                                       # no output
git show origin/main:README.md > "$SCRATCH/old.md"
python3 - "$SCRATCH/old.md" README.md <<'EOF'
import sys
old = [l.rstrip() for l in open(sys.argv[1])]
new = {l.rstrip() for l in open(sys.argv[2])}
for n, line in enumerate(old, 1):
    if line.strip() and line not in new:
        print(n, line)
EOF
```

The last command prints the old lines that are not in the new file word for word. Every line it
prints must be one of section 7's rewordings; anything else was dropped and goes back in. Open the
rendered README on GitHub's preview of the branch and click both anchors.

**Suggested line:** `docs(readme): quick start and troubleshooting first`.

### WP3: the guide in the island (after WP1 and WP2)

**Files owned**

- New `Sources/Bellhop/SetupView.swift`: the guide's view (4.2), built from `SettingsKit` pieces.
- `Sources/Bellhop/IslandView.swift`, only: `IslandUI.hooksInstalled` becomes
  `IslandUI.setup: SetupGuide?`; `EmptyLine` (the mono hooks row goes; the guide and the history
  row come); `Metrics.hooksRow` goes and `contentHeight` / `listHeight` take the guide in place of
  the Bool; `HeaderBar`'s title.
- `Sources/Bellhop/Targets.swift`: `.installHooks` becomes `.setup(SetupAction)`, in the list.
  `Sources/Bellhop/Jumper.swift`: the one `JumpLog.describe` case.
- `Sources/Bellhop/IslandController.swift`: section 5's shared state and `runHook`; `.setup`
  actions; the launch rule and `Opener.launch`; the first-session rule; `keyRows`; the menu
  handlers; three seams with live defaults (hook presence, agent detection, the stored
  `setupDone`); `openExternal`'s comment. `Hooks.isInstalled()` stays, behind the seam.
- `Sources/Bellhop/SessionStore.swift`, only: an `onAdd` callback, called when `ingest` first
  stores a session that is not a replay.
- `Sources/Bellhop/Snapshot.swift`: the shots below; `5-empty-no-hooks.png` joins the list of old
  files removed.
- Tests: new `SetupViewTests.swift`, `SetupFlowTests.swift`; the mechanical renames in
  `ViewModelTests.swift`, `RowLayoutTests.swift`, `KeyboardTests.swift`, `SettingsSeamTests.swift`,
  `SettingsServicesTests.swift`, `InteractionPolicyTests.swift` (`hooksInstalled:`,
  `.installHooks`, `installHooks()`, `Metrics.hooksRow`), and whatever #37 added that uses them:
  `rg -l "hooksInstalled|installHooks|hooksRow" Tests` lists them.
- `docs/screens/5-setup-*.png` (new), `docs/screens/5-empty-no-hooks.png` (removed), and any other
  shot that changed.

Not `Sources/BellhopHook`, `CodexHooks.swift`, `SettingsMenuView.swift`, `SettingsModel.swift`,
`SystemSettings.swift`, `Marks.swift`, `Theme.swift`, `README.md`.

**Spec:** sections 4 and 5. The view draws `ui.setup` and nothing else. The controller is the
only writer of `ui.setup` and of `setupDone`. `KeyPolicy.canBeKey` is not edited: it already
refuses every opener but a click and the hot key. The settings model still marks a command running
for its own page; `runHook` records it in the shared state as well, and the guide's Connect sets
both.

**Tests.** No test reads the real `~/.claude` or `~/.codex` or writes `UserDefaults.standard`:
each controller under test gets the three seams, and the stubbed `runHooks` and `CodexHooks`
runner that exist today.

Positive: at launch with no stored value, no hook and no session, `setupDone` is stored false and
the island is expanded with the panel not key; the guide's Connect runs `install` once and the row
reads "Connecting…" until the stub answers; a `13/13` answer gives the connected lead of 4.3 and
the restart footer, with the settings model never built; the same click with settings already
built also turns the Hooks page's switch on; Codex's Connect calls `codex-install`, and exit 0, 3
and 4 give their three rows; a Hooks-page switch and a right-click Install each change the guide
the next time the list shows; an install done outside the app is seen on the next open (the stub
answers `status` with `13/13`); the first non-replay session stores `setupDone` true and, with the
island collapsed, shows a peek of that session with its fuse armed; with the island open the list
shows the row and no guide; the header reads "Welcome to Bellhop" before and "No sessions" after;
a done user whose hooks are both absent sees the card with the returning lead and no welcome
header; Details and Troubleshooting each open their constant through `openExternal`; the arrows
visit Connect (Claude Code), Connect (Codex), then the history toggle, and Return runs the
install; the guide's height in `contentHeight` equals `SetupLayout`'s, with and without history,
and the registered button rects lie inside the group; the rendered card has its group fill from
x 10 to 550 and no hue anywhere in the not-connected, connecting and connected renders.

Negative: a click on a row away from its button runs nothing and sets no highlight; a second
Connect while one runs starts nothing; exit 1 with `Could not parse` gives the red row, the JSON
footer and Try Again, and `setupDone` stays false; exit 5 from `codex-install` gives Codex's red
row while a connected Claude row is unchanged; an upgrade (no stored value, a hook present) stores
true, shows no guide and does not open at launch; launch with a restored session does not open,
does not peek and stores true; launch with `setupDone` false and a hook present shows the waiting
guide and does not open; a second session never peeks for being new; a replayed event never
triggers the first-session rule; a first session that arrives while the island is open causes no
peek; after `setupDone` no state shows the welcome header; with the guide not live, opening the
island starts no `status` process; an island opened at launch ignores the arrows and Return; a
click inside the click-guard interval after the launch open does not run Connect; the failed
render's only hue is one red dot, and the needs-restart render's only hue is one amber dot;
`SettingsServices.open` still refuses `https://github.com/…`; a test reads `README.md` and finds
the two headings the links point at.

Output paths: both agents by every row of 4.3; detected and not; history and none; `setupDone`
absent, false and true; pointer and keyboard; normal and Increase Contrast; every entry point of
section 5; the snapshot twin and the live hosted view.

**Renders** (`.build/release/Bellhop --snapshot docs/screens`; open each one):

| Shot | Must show |
|---|---|
| `5-setup-not-connected`, `-hover` | "Welcome to Bellhop"; the both-found lead; two white Connect buttons; the backup footer and Details; "Show history" alone on its row. |
| `5-setup-one-found`, `5-setup-none-found` | The matching lead; "Not found on this Mac" with a grey Connect; the second without history, 213 pt tall. |
| `5-setup-connecting` | "Connecting…" and a dimmed button on one row only. |
| `5-setup-connected`, `5-setup-connected-both` | The brief's sentence with `claude` in mono; a check and "Connected" with no hue; the restart footer; in the second, one amber dot beside "Restart Codex to load the hooks". |
| `5-setup-failed`, `5-setup-failed-codex` | One red (or amber) dot, the reason, Try Again, the what-to-try footer and Troubleshooting. |
| `5-setup-returning` | "No sessions", the returning lead, the card. |
| `5-setup-first-session-peek` | The peek of a ready session. |
| `4-empty-history`, `3-expanded` and the rest | Unchanged. |

No lead or footer may be truncated; compare each with section 9's mock-up of the same state.

**Acceptance**

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh
rg -n "ProtoSetup|hooksInstalled|installHooks\b|hooksRow" Sources Tests        # no output
rg -n "Color\(hex:|\.white\.opacity\(|Gradient" Sources/Bellhop -g '!Theme.swift' -g '!Snapshot.swift'   # no output
git diff --stat origin/main -- Sources/BellhopHook Sources/Bellhop/CodexHooks.swift Sources/Bellhop/SettingsMenuView.swift   # no output
.build/release/Bellhop --snapshot docs/screens
git status --short
```

Never run the binary with anything but `--snapshot <dir>`, and never pass `--local-icons`.

**Suggested line:** `feat(island): a first-run guide that connects agents and says what happens next`.

## 7. The README

Order: what it is and a screenshot; **Quick start** (with "What Connect changes"); **Nothing
showing?** (with the permissions list); Features (sessions and states, settings, phone alerts,
sounds, keyboard, pull requests, find, start a task); Updating; Uninstalling; Other ways to
install (Homebrew in another folder, a release, source, stable code signing); Command line; How it
works; Develop; Package a release; Known limits; License.

Every fact of today's README is kept. Some lines are reworded, and WP2's last acceptance command
must print only lines this table covers (twenty against `3a2401a`; fewer once #37's paragraph is
on `main`):

| Today | Draft | Why |
|---|---|---|
| "## States", "## Install", "### With Homebrew" headings; the sentences that introduce the brew commands | New headings; the same commands | The reorder. |
| `codex-status` "3 reload VS Code"; "reload the VS Code window … exits 3 until you do" | "3 restart Codex"; reload the window or reopen the terminal session; exit 1 covers a partial install; exit 4 explained | Wrong today: exit 3 is any stale Codex process (section 3). |
| "install from the island itself (click it with no sessions, or right-click → Install)" | Connect in the empty island, the Hooks switches, or right-click → Install | The row it describes is gone. |
| "check … hook status in the island's right-click menu" | "in **Settings → Hooks** or the island's right-click menu" | The page exists now. |
| "Stable code signing (recommended)" | "(recommended for source builds)" | It does not apply to a Homebrew install. |
| `scripts/test.sh # unit tests, then the hook end-to-end script` | "Swift tests, then the hook, release, cask and helper-script checks" | What the script runs (`scripts/test.sh:2-7`). |
| The Claude usage paragraph | #37's text | #37 merges first. |
| The opening paragraph | The same, plus "It follows Claude Code and Codex." | A reader should know in one paragraph whether it is for them. |

New text, each fact checked in section 3: the four quick-start steps, "What Connect changes", the
troubleshooting list, the permissions list, `bellhop-hook status` and its exit codes, the two
install paths of `bellhop-hook`, and one sentence for 0.1.0.

Two sentences depend on open decisions: "The first time it runs, the island opens by itself" (H1;
if no: "Click the notch to open the island.") and the 0.1.0 sentence (H3; delete it once a release
with Connect is the cask's version).

## 8. Risks

- **R1. The base moves.** #37 edits six of WP3's files. WP3 starts from the merged result; its
  renames must also cover whatever #37 added.
- **R2. Opening at launch is unverified on a device.** Agents may only run `--snapshot`. The owner
  checks on the Mac: the first frame after `show()`, the island left open over a full-screen app,
  a launch at login, and that one click elsewhere closes it (H1).
- **R3. The mock-ups are static.** They were drawn from literal data with fallback glyphs. Real
  provider icons at 24 pt beside a white button, Increase Contrast, and the states not rendered
  (Checking…, Repair, Codex `error`, `trustUnknown`, Disconnecting…) are specified by rule; WP3's
  renders are the first.
- **R4. Two white buttons.** One primary action per view is the system's habit; here each row has
  its own, as an App Store list does. If it reads as heavy on the device, the second row's button
  takes the group form: one line.
- **R5. Detection misses.** A Claude Code installed somewhere unusual, with no `~/.claude/` yet,
  reads "Not found". The button still works (A4).
- **R6. "Sessions that were already open" is shown even when none were** (A6). It is true and
  short; a precise count is the feature that was not cheap.
- **R7. Hook plumbing is rewired.** `readClaudeStatus`, `hookFinished` and the menu handlers move
  onto shared state. The Hooks page's tests are the regression net and must pass unchanged in
  meaning; a difference there is a finding, not a test to rewrite.
- **R8. The in-app links point at README headings.** Renaming "Nothing showing?" or "What Connect
  changes" breaks them silently on GitHub; WP3's test reads the README for both.
- **R9. The README is ahead of the installed app** until a release ships (H3).
- **R10. The stored flag has no reset in the app.** To see the first run again:
  `defaults delete dev.bellhop.app setupDone`, with the hooks switched off.
- **R11. Codex's Connect takes seconds**: it starts `codex app-server` to record trust, up to its
  20 s limit. "Connecting…" is the only feedback; no progress bar is planned.
- **R12. A partial Codex install reads as not installed** (settings plan R-F4). Here that is a
  Connect button, and Connect repairs it.

## 9. Evidence

Under `/private/tmp/claude-501/s/244453768034/scratchpad/` (not durable):

- `onboarding-mockups/`: `setup-1-not-connected`, `-hover`, `-no-history`, `-one-found`,
  `-none-found`; `setup-2-connecting`; `setup-3-connected-waiting`,
  `-both-codex-restart`, `-codex-only`; `setup-4-failed`, `-failed-unknown`,
  `-failed-codex-untrusted`; `setup-5-first-session-peek`, `-expanded`, `-collapsed` (the bare
  notch of A7); `setup-6-returning-nothing-connected`; `variant-A-header-no-sessions`,
  `variant-B-header-set-up`, `variant-C-next-step-in-row` (all `.png`).
- `onboarding-work/prototype.patch` and `onboarding-work/ProtoSetup.swift`: the mock-up code,
  against `origin/main` at `3a2401a`.
- Rendered with one release build of a detached scratch worktree, since removed with
  `scripts/worktree.sh clean`. Not run: the test suite against the prototype.

## Lead decisions (2026-12-07 10:11)
- H1 yes: the island opens itself at launch while nothing is connected.
- H2 yes: the Connect card returns if every agent is later disconnected.
- H3 (release timing) is the owner's; keep the one 0.1.0 sentence in the README.
