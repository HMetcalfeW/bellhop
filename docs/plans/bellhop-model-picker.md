# Bellhop: choose the model and effort in New Task

A buildable plan: four work packages that own disjoint files, three in parallel and then one.
`AGENTS.md` binds every builder (safety rules, tests for the positive and the negative case, render
and look, one worktree per builder, at most two test runs at once on the Mac). Read
`docs/plans/bellhop-apple-settings.md` for the design rules this follows.

Line numbers are for `main` at `86c53e4`.

## 0. Decisions on record

Owner: "I like being able to start sessions but it would be nice to select the model."

`needs Hunter`. None blocks the build; each has a default the builders follow until it is answered.

| # | Question | Recommendation and the default built |
|---|---|---|
| H1 | **How the list opens.** The settings plan's S14 says a choice from a short set is "a switch, a segmented control or a page of ticked rows", never an `NSMenu`. The request for this feature asked for pop-up menus like System Settings. | **A pop-up button that opens a ticked list in place** (M2 below): the button looks like System Settings', and the list is S14's ticked rows, drawn in the panel where the folder rows are. A floating menu was designed first and dropped (section 5.7). The renders in the build PR are where this is confirmed. |
| H2 | **Project-level Claude settings.** A project's `.claude/settings.json` or `.claude/settings.local.json` can set `model` and override the user's file, so "Default · Fable" can be wrong inside such a project. Reading them was not part of what was cleared for this feature (the user's own `~/.claude/settings.json` was). | **Yes, read them, same three keys only.** Until approved, v1 reads the user's file only. Approval is a two-line change: the reader already takes a list of files (5.2). |
| H3 | **`AGENTS.md` wording.** The Codex list comes from `model/list` on Codex's own app-server. Codex holds the sign-in and Bellhop reads no credential, but the safety rules do not name the call. | **Add one sentence to Safety**: `model/list` is allowed; `account/rateLimits/read` and `account/usage/read` stay forbidden. Not part of these packages unless approved. |

`architect decided`:

| # | Decision | Why |
|---|---|---|
| M1 | **The Model row sits directly under the harness tiles**, above Folder. | The model list belongs to the harness and changes with it. Reading order becomes who, which model, where, what, go. The panel keeps its 363 pt height: with five recent folders the content is 353 pt (5.7). |
| M2 | **The list opens in place of the folder rows**, as ticked rows in up to three columns. Prompt and Launch stay visible. | The island routes clicks through its own target frames, and the prompt is a real AppKit text field. A floating menu would overlap live targets and that field, and a long Codex list would need a scrolling region inside it. Replacing the folder rows has nothing beneath it to mis-click, needs no scrolling, and reuses the panel's existing "ticked row" look for recent folders. |
| M3 | **Remember the last choice per harness, not per folder.** Saved when a launch is confirmed. | The choice follows the task more than the folder. Per-folder memory would change the Model button when you pick a folder, after you had already set it. If the owner wants it later it is a key change in one file. |
| M4 | **"Default" passes no flag.** For Claude it reads "Default · Fable" when the settings name a model. For Codex it reads "Default". | Passing nothing lets each CLI apply its own precedence (environment, project, profile). Codex's default depends on `config.toml` layers and profiles that Bellhop does not parse; a guessed name would be wrong some of the time. |
| M5 | **The Codex fallback list is the catalog built into the user's own Codex**, read with `codex debug models --bundled`, not a list compiled into Bellhop. If that fails too, the list is Default and Custom…. | A list compiled into Bellhop is stale the week after a model ships. The bundled catalog is offline, needs no sign-in, and always matches the installed CLI. Verified on codex-cli 0.174.0 (section 3). |
| M6 | **Claude's policy filter is a courtesy, not a control.** Bellhop hides what `availableModels` and `deniedModels` rule out; the CLI still enforces its own policy, including managed settings Bellhop does not read. | Bellhop cannot see every settings layer. Hiding what will fail is good manners; claiming to enforce policy would be false. |
| M7 | **A launch that dies at once is detected by the app on its own clock**, through a second write-once file beside the receipt. The panel waits up to one second after "started" before it closes. | See 5.6. The alternative, a timer inside the helper, puts a wall-clock wait in the path the hook tests run, which `AGENTS.md` forbids. The cost is that the panel stays up to a second longer on every launch; Terminal is already in front by then. |
| M8 | **No effort on the row, and no placeholder row before the first event.** | The row's model comes from the session's own first event, about a second after launch (5.5). Hook payloads carry no effort. A placeholder row would be state Bellhop invented. The live effort is a roadmap item (X6). |
| M9 | **Claude effort values offered are `low`, `medium`, `high`, `xhigh`, `max`.** | That is the set the installed CLI (2.1.337) lists for `--effort`. A value its help does not list would fail the launch. |
| M10 | **No CLI version probing.** | An older CLI that lacks `--effort` or an alias exits with its own message in Terminal, and M7 keeps the draft. |
| M11 | **One PR** for all four packages, on `feat/model-picker`. | Owner rule: fold related work into one PR. |

## 1. Goal

In New Task, pick the model and the effort for the session about to start, for Claude and for
Codex. Bellhop passes that choice to the CLI and nothing else, remembers it per harness, and keeps
the whole draft if the CLI dies on the way up.

## 2. Non-goals

- Any permission, sandbox, approval or profile flag. Bellhop adds `--model`, `--effort`, `-m` and
  one `-c model_reasoning_effort=…`, and no other option, ever.
- Reading `~/.codex/auth.json`, the Keychain or any token; calling `account/rateLimits/read`,
  `account/usage/read` or any OAuth endpoint.
- Editing `~/.claude/settings.json`, `~/.codex/config.toml` or any project file. This feature only reads.
- Changing the model of a running session, or showing effort on a row (roadmap X6).
- Codex profiles (`-p`), service tiers, `opusplan` or 1M-context variants as menu entries (they can be typed as a custom ID).
- Parsing Codex's `config.toml`, Claude's managed settings or environment variables to resolve a default.
- Keyboard reach for the tiles, the folder rows or the two buttons (the panel has none today); keys work inside an open list only.
- Persisting the prompt draft across an app restart.
- A new settings page. There is nothing to configure.

## 3. Facts this design rests on

Checked on 2026-12-07 against Claude Code 2.1.337 and codex-cli 0.174.0, from help text and
offline tooling only. No session was started and no account call was made.

| Fact | How it was checked |
|---|---|
| `claude --model <alias or full ID>`; `claude --effort <low\|medium\|high\|xhigh\|max>` | `claude --help` |
| Aliases `opus`, `sonnet`, `haiku`, `fable`; `fable` needs 2.1.321 or later; Opus 4.6 and Sonnet 4.6 lack `xhigh` | Claude Code model configuration docs (not re-checked here: V1) |
| Precedence: `/model`, then `--model`, then `ANTHROPIC_MODEL`, then the settings `model` | same docs |
| Settings keys `model`, `availableModels`, `deniedModels` exist | same docs; value shapes not re-checked (V2) |
| There is no list-models command for Claude accounts | same docs |
| `codex -m <model>`; `codex -c key=value`, value parsed as TOML | `codex --help` |
| `model/list` takes `{cursor, limit, includeHidden, modelProvider}` and returns `{data: [Model], nextCursor}`; a `Model` has `id`, `model`, `displayName`, `hidden`, `isDefault`, `defaultReasoningEffort`, `supportedReasoningEfforts: [{reasoningEffort, description}]` | `codex app-server generate-json-schema` |
| `codex debug models --bundled` prints `{models: [{slug, display_name, visibility, priority, default_reasoning_level, supported_reasoning_levels: [{effort, description}]}]}` with no network | run locally |
| Codex effort values vary by model (the bundled catalog includes `ultra` on some) | same output |

To verify before coding (each is a few minutes; record the result in the PR):

- **V1.** From the Claude Code model configuration page: which effort values each current alias accepts, Haiku in particular. Adjust the one table in 5.2.
- **V2.** From the same page: the value shape of `availableModels` and `deniedModels` (arrays of aliases, full IDs or both). Adjust the matching rule in 5.2 if it differs.
- **V3.** `bellhop-hook codex-models` against the real Codex on the dev Mac returns in under six seconds, and what it returns with a temp `CODEX_HOME` that has no sign-in (expected: the built-in list).
- **V4.** After install, the owner launches once with Opus and once with a Codex model: the row shows the model at the first event (5.5).

## 4. What exists today

| Concern | Where | Note |
|---|---|---|
| The launch request | `Sources/BellhopSupport/TaskLaunch.swift:10` | `harness`, `cwd`, `prompt`; `validate()` at `:42`; `arguments` at `:50` is the one place a command is built |
| The helper | `Sources/BellhopHook/TaskCommand.swift` | consumes the request, spawns the CLI with `posix_spawn` (no shell), writes the `started` receipt at `:33`, then waits for the child |
| The app side | `Sources/Bellhop/TaskLauncher.swift` | publishes the request, asks Terminal to run `bellhop-hook launch <uuid>`, polls for the receipt on an injected clock (`:72`) |
| The form | `Sources/Bellhop/NewTaskModel.swift`, `NewTaskView.swift` | 363 pt panel; the prompt is cleared only when the launch reports success (`NewTaskModel.swift:100`) |
| Routing and keys | `Sources/Bellhop/IslandController.swift:1565` (`performNewTask`), `:1806` (`handleNewTaskKey`), `:1672` (`keyGoesToField`) | |
| App-server client | `Sources/BellhopHook/CodexRPC.swift` | lives in the hook binary; the app runs hook subcommands through an injectable runner (`Sources/Bellhop/CodexHooks.swift:58`) |
| Tests | `Tests/BellhopTests/TaskLaunchTests.swift`, `scripts/test-task-hook.py`, the fake app-server in `scripts/test-hook.sh:444` | |

**Where a row's model comes from.** `AgentSession.model` (`Sources/Bellhop/Session.swift:154`)
is set from the `model` field of any hook event (`Session.swift:395`); both harnesses send it on
`SessionStart`. When no event has carried one, `SessionStore` looks it up off the main thread
(`TitleLookup.details`, `Sources/Bellhop/TitleLookup.swift:41`): for Claude the newest assistant
message in the transcript tail (`Transcript.lastModel`, `Transcript.swift:57`), for Codex the
thread's row in Codex's local database (`CodexHistory.details`, `CodexHistory.swift:92`).
`ModelNames.display` turns `claude-opus-5-5` into "Opus 5.5" and `opus` into "Opus", and
`RowText.harnessText` (`RowText.swift:185`) writes "Claude Code · Opus 5.5".

**The draft-loss finding is mostly fixed already.** The code review's finding 4 (a failed launch
loses the prompt) was written before #38. On `main` the helper reports a missing CLI, a bad
folder, an unreadable request or a failed spawn back to the form, the form shows it, and the
prompt stays (`TaskLaunchTests.launchUsesManualHarnessAndFolderAndKeepsDraftOnFailure`). One case
is left: the CLI starts and exits at once. The helper has already written `started`, so the form
clears the prompt and closes. This plan makes that case likelier, since a CLI can now reject a
flag or a value, so the fix belongs here (5.6).

## 5. Design

### 5.1 The launch request and the command

`TaskLaunch` gains two optional fields, `model: String?` and `effort: String?`, with `nil`
defaults in `init`. The version stays 1: the app and the helper ship in one bundle, and a request
without the fields decodes as it does today.

Validation, in `TaskLaunch.validate()`, so the helper re-checks a request file it did not write:

- `TaskLaunch.isModelID(_:)`: 1 to 128 ASCII characters; the first is a letter or a digit; the
  rest are letters, digits or one of `. _ - : / @ [ ]`. This admits `opus`, `claude-opus-5-5`,
  `opus[1m]`, `gpt-6.2-sol` and cloud-provider IDs, and refuses anything with a leading dash,
  whitespace, a quote or a control character.
- `TaskLaunch.isEffort(_:for:)`: for Claude, exactly one of `low`, `medium`, `high`, `xhigh`,
  `max`. For Codex, 1 to 16 lowercase ASCII letters, because the values come from Codex's own list.
- A bad model or effort throws a new `Failure.choice`. The form shows it before publishing; the
  helper answers it with the existing `request` receipt and never runs the CLI.

`TaskLaunch.arguments` stays the only place a command is built:

| Harness | Arguments, in order |
|---|---|
| Claude | `claude`, then `--model` and the ID when set, then `--effort` and the value when set, then the prompt when not empty |
| Codex | `codex`, then `-m` and the ID when set, then `-c` and `model_reasoning_effort="<value>"` when set, then the prompt when not empty |

Each is a separate `argv` element handed to `posix_spawn`; nothing passes through a shell. The
prompt rule (a single word gets a leading space; a leading dash is refused) is unchanged. The
effort value is quoted as a TOML string, and its character set makes that quoting safe.

`-c` is a general override: with another key it could set Codex's approval policy. So the tests
pin that Bellhop emits `-c` at most once and only with the key `model_reasoning_effort`.

### 5.2 Claude: the choices

New file `Sources/Bellhop/TaskModelCatalog.swift`. Pure functions and one small reader.

```swift
struct TaskModelOption: Equatable {
    let id: String?        // nil is Default: no flag is passed
    let name: String       // "Default · Fable", "Opus", "GPT-6.2-Sol", or the ID itself
    let efforts: [String]  // valid values for this model, in order; empty disables Effort
}

struct ClaudeModelSettings: Equatable {
    var model: String?
    var available: [String]?   // nil: no allow-list
    var denied: [String] = []
    static func read(_ files: [URL]) -> ClaudeModelSettings   // highest precedence first
}
```

**Reading.** `read` decodes each file through a private `Decodable` type that has only `model`,
`availableModels` and `deniedModels`. Nothing else in the file (an `env` block can hold keys) is
ever held, logged or stored. A missing file, invalid JSON, a file over 1 MB, or a key of the wrong
type counts as absent. `model` and `available` come from the first file that has them; `denied`
is the union. v1 passes one file: `.claude/settings.json` under `BELLHOP_HOME` when set, else
under the user's home, the same rule the hook installer uses (H2 would add two project files).

**Options.** `ClaudeModelCatalog.options(_:custom:)` returns, in order: Default, Opus, Sonnet,
Haiku, Fable, the kept custom ID if any, then whether Custom… is offered.

- Default is always offered. Its name is "Default · " plus `ModelNames.display(settings.model)`
  when `model` is set, else "Default".
- Matching normalises an entry to lower case and drops a `[1m]` suffix. An entry's family is the
  alias itself, or the family in a `claude-<family>-…` ID.
- `deniedModels`: an alias is hidden when any entry equals it or is a full ID of its family.
  Bellhop cannot know which version an alias resolves to, so denying any Opus hides "Opus". A
  custom ID is refused when an entry equals it or names its family alias.
- `availableModels`, when present: an alias is offered only if an entry equals it. Each full-ID
  entry is offered as its own row, named by `ModelNames.display`. Custom… is not offered.
- Deny wins over allow.

**Effort.** `ClaudeModelCatalog.efforts(for:)` is the one table. Aliases and unknown IDs get
`low`, `medium`, `high`, `xhigh`, `max`. An Opus or Sonnet ID at version 4.6 gets the list
without `xhigh`. Default uses the list for `settings.model`, or the full list when there is none.
V1 may shorten a row; the doc URL goes in a comment beside the table.

### 5.3 Codex: the list

**In the hook binary.** New subcommand `bellhop-hook codex-models`, in a new
`Sources/BellhopHook/CodexModels.swift`, with one new method `CodexRPC.listModels()`.

1. Find Codex with `CodexInstaller.locateCodex` and the same home rule `codex-status` uses.
2. Ask the app-server: handshake, then `model/list` with `{"limit": 100, "includeHidden": false}`,
   following `nextCursor` for at most five pages, on a six-second overall deadline
   (`CodexRPC(overall: 6)`). Drop entries with `hidden: true`.
3. If any of that fails, run `codex debug models --bundled` with the same allow-listed
   environment (`ChildEnvironment.codexAppServer`) and a five-second limit; keep entries whose
   `visibility` is `list`, ordered by `priority`.
4. Print one JSON object on stdout and exit 0. If both sources fail, or there is no Codex, print
   nothing and exit 4.

```json
{"v": 1, "source": "account",
 "models": [{"id": "gpt-6.2-sol", "name": "GPT-6.2-Sol", "isDefault": true,
             "defaultEffort": "medium", "efforts": ["low", "medium", "high"]}]}
```

`id` is the value for `-m` (`Model.model`, or `slug`). `source` is `account` or `bundled`. The
subcommand opens no file in the Codex home. It writes nothing anywhere.

**In the app.** `CodexModelCatalog` in `TaskModelCatalog.swift`, shaped like `CodexHooks`: an
injectable runner and clock, a generation counter so a slow old reply cannot replace a newer one,
and results on the main queue.

- State: `idle`, `loading`, `loaded(models, builtIn)`, `failed`. The last good list is kept while
  a refresh runs.
- Cache, in memory: an account list is reused for 10 minutes; a built-in list or a failure is
  retried after 1 minute; "Try Again" forces a refresh.
- Refreshed when the panel opens with Codex selected, and when Codex is selected.
- A reply that is not version 1, or does not parse, counts as a failure.

### 5.4 What is remembered

New file `Sources/Bellhop/TaskChoiceMemory.swift`: a small store over one JSON file,
`new-task.json` in Bellhop's support folder, mode 0600, written atomically.

```json
{"v": 1, "choices": {"claude": {"model": "opus", "effort": "high"}, "codex": {"model": "gpt-6.2-sol"}}}
```

- Saved when a launch is confirmed, with the choice that launched. Browsing the lists saves nothing.
- Loaded once when the form is created. A missing or unreadable file means Default.
- The form checks loaded values with `TaskLaunch.isModelID` and `isEffort` and drops any that fail.

Rules the form applies:

- **R1.** Picking a model keeps the effort if the new model lists it; otherwise effort returns to Default.
- **R2.** A remembered Claude model that policy now hides falls back to Default.
- **R3.** A remembered Codex model missing from the loaded list is kept and shown by its ID, as a
  custom entry. The list may be the built-in one; the CLI is the judge.
- **R4.** With the model on Default: Claude's efforts are those of the settings model, or the full
  list. Codex's are those of the list's `isDefault` model; with no list, the Effort button is
  disabled and reads "Default".
- **R5.** Each harness keeps its own current choice while the app runs; switching tiles switches choices.

### 5.5 The row

No change to rows. A session Bellhop launches fires `SessionStart` when the CLI is up, that event
carries `model`, and the row shows it through the path in section 4. Whether Claude reports the
alias or the resolved ID, `ModelNames.display` shows a sensible name ("Opus" or "Opus 5.5").
`ModelHarnessTests` already covers both. V4 confirms it on a real launch. There is no row before
that first event, by decision M8.

### 5.6 A CLI that starts and exits at once

Today's protocol has one write-once receipt per launch. This adds a second write-once file,
`<id>.exit`, and moves "did it stay up?" onto the app's injected clock.

- `TaskLaunch.publish` reserves `<id>.exit` (empty, 0600, exclusive create) together with the receipt.
- The helper is unchanged up to and including the `started` receipt. When the child later exits
  with a non-zero status, it calls `TaskLaunch.acknowledgeExit(status, for:in:)`, which writes the
  status once if the reserved file still exists and is empty, under the same guards as
  `acknowledge` (no symlinks, owner and mode checked, never created). The helper has no timer.
- `TaskLauncher`: on `started` the launch enters a settle window of `TaskLauncher.settle` (one
  second) on the injected clock instead of finishing. If `TaskLaunch.takeExit` returns a status
  inside the window, the launch fails with "<Harness> exited right away. Check Terminal."
  Otherwise it succeeds when the window ends. Either way `discard` removes all three files, so
  an exit an hour later finds no file and writes nothing.
- `removeExpired` and `discard` learn the `.exit` suffix.

The form already keeps the prompt on any failure; it now also keeps the model and the effort,
and saves nothing to memory.

### 5.7 The panel

Positions: **x** from the island body's left edge (560 pt wide), **y** from the bottom of the
notch band. The panel body stays 363 pt tall.

| Element | Position | Look |
|---|---|---|
| Harness tiles | y 6 to 87 | unchanged |
| **Model row** | y 97 to 121 | "Model" label (11 pt semibold, `text2`) at x 20; the model button after it; "Effort" label 16 pt after that; the effort button |
| Folder section, **or the open list** | y 131 to 277 | six 24 pt lines |
| Prompt, Launch | bottom 72 pt | unchanged |

With five recent folders the content is 6 + 81 + 10 + 24 + 10 + 146 + 4 + 28 + 32 + 12 = 353 pt,
inside 363.

**The buttons** follow the panel's existing "Choose…" button: `fillRaised`, 6 pt radius, 24 pt
tall, 11 pt semibold `text1`, `fillStrong` on hover, plus System Settings' pop-up glyph
(`chevron.up.chevron.down`, 8 pt, `text3`) at the trailing edge. The model button is at most
232 pt wide and cuts a long name in the middle (`RowText.truncateMiddle`). A disabled button
drops to `text3` and is not a target. No hue anywhere: the tick, the glyphs and the labels are
`Theme` greys.

**The list** replaces the folder section while it is open, in the same style as the recent-folder
rows: 24 pt rows, a tick in the leading column on the current choice, the hover fill on the row
under the pointer. Rows fill column by column, six to a column, up to three columns (18 entries).
When a status line is needed (loading, failed, built-in) it takes the sixth line and columns hold
five. A list longer than the space ends with a status line "Showing 15 of 22. Use Custom… for the
rest." Order: Default first, Custom… last, the kept custom ID just before it.

**Opening and closing.** A click on a button opens its list; a second click, a choice, Esc, the
other button, a harness tile or Back closes it. One list at a time. An open list does not hold
the island open by itself.

**Custom….** Choosing it closes the list and turns the model button into a text field of the
same size (the panel's `SearchField`, placeholder "Model ID"), focused. Return keeps a valid ID
and restores the button showing it. Esc restores the previous choice. An invalid or denied ID
leaves the field open with a message in the launch row. The form tracks which of its two fields
has focus, so a blur from the one that lost focus cannot release the hold of the one that gained it.

**Keys**, only while a list is open: Up and Down move the highlight in list order, Return or
Space chooses, Esc closes the list and nothing else. With no list open the keys do what they do today.

**Accessibility.** Each button is labelled "Model" or "Effort" with its value; list rows carry
their name and the selected trait; the status line updates politely.

**Copy.**

| Where | Text |
|---|---|
| Labels | Model, Effort |
| Default | Default, or Default · <name> |
| Effort names | Default, Low, Medium, High, Extra high (`xhigh`), Max; any other value capitalised as it is |
| Custom entry | Custom… |
| Field placeholder | Model ID |
| Loading | Loading models… |
| Built-in list | Built-in list. Your account's models didn't load. |
| Failed | Couldn't load models. |
| Retry | Try Again |
| Invalid custom ID | Enter a model ID: no spaces, no leading dash. |
| Denied custom ID | That model is turned off in your Claude settings. |
| Exited at once | <Harness> exited right away. Check Terminal. |

**Mock-ups.** Not to scale; `[ … ⌃⌄ ]` is a pop-up button. A is the whole panel, the rest show
it from the Model row down.

```
A. Default. Claude selected; the user's settings.json has "model": "fable".
┌────────────────────────────────────────────────────────────────────────────┐
│ ‹ New task                     ▁▁▁▁ camera ▁▁▁▁                            │
│ ┌───────────────────────────────────┐ ┌──────────────────────────────────┐ │
│ │ Claude ✓                          │ │ Codex              More headroom │ │
│ │ 5h 22% left · resets in 2h 25m    │ │ 5h 64% left · resets in 2h 25m   │ │
│ │ Week 61% left · resets in 2d 8h   │ │ Week 82% left · resets in 2d 8h  │ │
│ │ Read 2m ago                       │ │ Read 2m ago                      │ │
│ └───────────────────────────────────┘ └──────────────────────────────────┘ │
│ Model  [ Default · Fable ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                   │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

B. Default. Codex selected (Codex's own default is not resolved, so it reads Default).
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                           │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

C. Model list open (Claude). The list takes the folder rows' place; Prompt and Launch stay.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ Default · Fable ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                   │
│   ✓ Default · Fable                                                        │
│     Opus                                                                   │
│     Sonnet        ◂ pointer here                                           │
│     Haiku                                                                  │
│     Fable                                                                  │
│     Custom…                                                                │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

D. Model list under a policy: availableModels ["sonnet","haiku"], or deniedModels
   ["opus","fable"]. Hidden models are absent, not greyed. An allow-list also removes Custom….
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ Default · Fable ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                   │
│   ✓ Default · Fable                                                        │
│     Sonnet                                                                 │
│     Haiku                                                                  │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

E. Effort list open (Claude, Opus chosen).
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ Opus ⌃⌄ ]     Effort  [ High ⌃⌄ ]                                 │
│     Default                                                                │
│     Low                                                                    │
│     Medium                                                                 │
│   ✓ High                                                                   │
│     Extra high                                                             │
│     Max                                                                    │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

F. Custom ID, typing. The field takes the button's place. Return keeps it, Esc cancels.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ claude-opus-5-5▏               ]     Effort  [ Default ⌃⌄ ]       │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

G. Custom ID kept. A long ID is cut in the middle; the list shows it ticked, above Custom….
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ us.anthropic.cla…-5-5-v1:0 ⌃⌄ ]     Effort  [ Default ⌃⌄ ]        │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]                                                       │
└────────────────────────────────────────────────────────────────────────────┘

H. Custom ID refused. The field stays open with what was typed.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ --permission-mode▏             ]     Effort  [ Default ⌃⌄ ]       │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]   Enter a model ID: no spaces, no leading dash.       │
└────────────────────────────────────────────────────────────────────────────┘

I. Codex list loaded from model/list. Twelve entries make two columns; up to eighteen fit in three.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ GPT-6.2-Sol ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                       │
│     Default                           GPT-6-Sol                            │
│   ✓ GPT-6.2-Sol                       GPT-6-Luna                           │
│     GPT-6.2-Astra                     GPT-5.6-Sol                          │
│     GPT-6.1 Terra                     GPT-5.6-Terra                        │
│     GPT-6.1-Sol                       GPT-5.6-Luna                         │
│     GPT-6-Astra                       Custom…                              │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

J. Codex list loading (first open, nothing cached). Launch is never blocked.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                           │
│   ✓ Default                                                                │
│     Custom…                                                                │
│                                                                            │
│                                                                            │
│                                                                            │
│   Loading models…                                                          │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

K. model/list failed. The list built into the installed Codex is shown, and says so.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                           │
│   ✓ Default                GPT-6-Astra            GPT-5.6-Luna             │
│     GPT-6.2-Sol            GPT-6-Sol              Custom…                  │
│     GPT-6.2-Astra          GPT-6-Luna                                      │
│     GPT-6.1 Terra          GPT-5.6-Sol                                     │
│     GPT-6.1-Sol            GPT-5.6-Terra                                   │
│   Built-in list. Your account’s models didn’t load.   [ Try Again ]        │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

L. Both sources failed (no Codex CLI, or it would not answer).
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                           │
│   ✓ Default                                                                │
│     Custom…                                                                │
│                                                                            │
│                                                                            │
│                                                                            │
│   Couldn’t load models.   [ Try Again ]                                    │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

M. The CLI started and exited at once. The prompt, the model and the effort are all kept.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Claude ticked                                 │
│ Model  [ Fable ⌃⌄ ]     Effort  [ Max ⌃⌄ ]                                 │
│ Folder  ~/work/site                                           [ Choose… ]  │
│   ✓ ~/work/site                                                            │
│   ▫ ~/work/atlas                                                           │
│                                                                            │
│                                                                            │
│                                                                            │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Claude ]   Claude exited right away. Check Terminal.           │
└────────────────────────────────────────────────────────────────────────────┘
```

**Considered and dropped.** A floating menu under the button (overlaps live targets and the
AppKit prompt field, and needs a scrolling region for Codex). A separate page with a back disc
(two extra clicks, and it hides the prompt you are choosing a model for). A segmented control
(seven Claude entries and a dozen Codex ones do not fit). An `NSMenu` (S14).

## 6. Work packages

WP1, WP2 and WP3 run in parallel. WP4 follows all three. Each builder works in its own worktree
and runs only its focused commands; the lead runs the full gate once on the integrated branch.

### WP1. The launch request, the command and the exit channel (M)

- **Files:** `Sources/BellhopSupport/TaskLaunch.swift`, `Sources/BellhopHook/TaskCommand.swift`,
  `Sources/Bellhop/TaskLauncher.swift`, `Tests/BellhopTests/TaskLaunchTests.swift`,
  `Tests/BellhopTests/TaskLaunchChoiceTests.swift` (new), `scripts/test-task-hook.py`.
- **Spec:** 5.1 and 5.6. `TaskLaunch.init` keeps its current call sites compiling (new parameters
  default to `nil`). `TaskLauncher.start` gains `settle:` beside `timeout:`. The existing launcher
  tests move their clock past the settle window where they expect success.
- **Depends on:** nothing.
- **Acceptance:** `scripts/test.sh unit --filter TaskLaunch` and
  `swift build --product bellhop-hook && python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook`.

### WP2. `bellhop-hook codex-models` (S)

- **Files:** `Sources/BellhopHook/CodexModels.swift` (new), `Sources/BellhopHook/CodexRPC.swift`,
  `Sources/BellhopHook/main.swift`, `scripts/test-hook.sh`.
- **Spec:** 5.3, "In the hook binary". Add the subcommand to the help text. Extend the existing
  fake app-server to answer `model/list` and the fake `codex` to answer `debug models --bundled`;
  do not build a second fake.
- **Depends on:** nothing.
- **Acceptance:** `scripts/test.sh hook`.

### WP3. The catalogs and the memory (M)

- **Files:** `Sources/Bellhop/TaskModelCatalog.swift` (new), `Sources/Bellhop/TaskChoiceMemory.swift`
  (new), `Tests/BellhopTests/TaskModelCatalogTests.swift` (new),
  `Tests/BellhopTests/TaskChoiceMemoryTests.swift` (new).
- **Spec:** 5.2, 5.3 "In the app", 5.4's store. Nothing here calls into WP1 or WP2: the JSON
  contract in 5.3 is the interface, and the form (WP4) applies WP1's validators. Start with V1 and V2.
- **Depends on:** nothing.
- **Acceptance:** `scripts/test.sh unit --filter 'TaskModelCatalog|TaskChoiceMemory'`.

### WP4. The panel (L)

- **Files:** `Sources/Bellhop/NewTaskModel.swift`, `Sources/Bellhop/NewTaskView.swift`,
  `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/App.swift`,
  `Sources/Bellhop/Snapshot.swift`, `Tests/BellhopTests/NewTaskPickerTests.swift` (new),
  `docs/screens/13-new-task*.png`, `README.md` ("Start a task").
- **Spec:** 5.4's rules, 5.5, 5.7, section 8.
  - `NewTaskAction` gains `modelList`, `effortList`, `pickModel(Int)`, `pickEffort(Int)`,
    `commitCustom`, `retryModels`. `IslandController.performNewTask` hands them to the form;
    `handleNewTaskKey` asks the form to close a list or a custom field before it closes the panel,
    and routes Up, Down, Return and Space to an open list.
  - **The form's sources are inert by default.** `NewTaskModel()` reads no settings file, runs no
    subcommand and writes no memory, so every test and snapshot that builds a form or a controller
    stays away from the real home. `App.swift` installs the live sources (the settings reader, the
    `codex-models` runner, the memory file) once at launch.
  - Codex options whose ID or efforts fail WP1's validators are dropped before they are shown.
  - `NewTaskModel.launch` builds the request with the choice, saves memory on success only, and
    on failure keeps prompt, model and effort.
- **Depends on:** WP1, WP2, WP3.
- **Acceptance:** `scripts/test.sh unit --filter 'NewTaskPicker|TaskLaunch|PanelGeometry|ForwardFeature'`;
  the snapshots in section 8 rendered and opened (the `bellhop-snapshots` skill); then
  `scripts/gate.sh --runs 2` on the integrated branch (the launcher's timing changed).

## 7. Test plan

Every row is a test that fails without the change. No test waits on the wall clock: launcher
tests move the injected clock, hook tests wait on a file or an exit status.

| # | What | Kind | Package |
|---|---|---|---|
| 1 | The command for each harness with: no choice; model only; effort only; both; with and without a prompt; a single-word prompt. Exact `argv` asserted. | positive | WP1 |
| 2 | The same through the real helper: a request file with model and effort reaches a fake `claude` and a fake `codex` as exactly those arguments. | positive, both output paths | WP1 (script) |
| 3 | **No forbidden flag, ever.** Over a generated matrix of harness × model (none, each alias, full IDs, hostile strings) × effort × prompt: every request that validates yields arguments that contain none of `--dangerously-skip-permissions`, `--permission-mode`, `--dangerously-bypass-approvals-and-sandbox`, `-a`, `--ask-for-approval`, `-s`, `--sandbox`, `-p`, `--profile`, `--full-auto`; every option present is one of `--model`, `--effort` (Claude) or `-m`, `-c` (Codex); `-c` appears at most once and its value starts with `model_reasoning_effort="`. | negative | WP1 |
| 4 | Hostile model IDs are refused by `validate`: a leading dash, an embedded space or newline, a quote, a semicolon, `$(…)`, non-ASCII, empty, 129 characters. | negative | WP1 |
| 5 | Hostile efforts are refused: an unknown word for Claude, upper case, a value with a quote or a newline that would add a TOML key, empty, 17 letters. | negative | WP1 |
| 6 | A request file with a bad model reaches the helper: receipt `request`, the CLI is never run. | negative | WP1 (script) |
| 7 | An old-shape request (no model, no effort) still decodes and launches. | positive | WP1 |
| 8 | Exit channel: reserved at publish; written once; not created if missing; symlinks and loose modes refused; removed by `discard` and `removeExpired`. | both | WP1 |
| 9 | Launcher: `started`, then the clock passes the settle window: success. `started`, then an exit status inside the window: failure naming the harness. Clock frozen after `started`: still pending. | both | WP1 |
| 10 | Helper: a fake CLI that exits 3 leaves `3` in the exit file and returns 3; one that exits 0 leaves it empty; with the file already discarded nothing is created. | both | WP1 (script) |
| 11 | `codex-models` from `model/list`: two pages, one hidden model dropped, exact JSON, `source` `account`, exit 0. | positive | WP2 |
| 12 | **App-server failure fallback:** `model/list` answers with an error, closes the connection, or sends malformed JSON: the built-in catalog is printed with `source` `bundled`. | negative, fallback path | WP2 |
| 13 | Both sources fail, or no Codex is found: exit 4, empty stdout. | negative | WP2 |
| 14 | Both children get the allow-listed environment (a secret-looking variable is absent). No file under `Sources/` names `auth.json`. | negative | WP2 |
| 15 | Settings reader: alias and full-ID `model`; missing file; invalid JSON; wrong types; a file with an `env` block holding a fake secret yields a value whose description does not contain it. | both | WP3 |
| 16 | **Denied models hidden:** a denied alias; a denied full ID hides its family; an allow-list shows only its entries and no Custom…; deny wins over allow; a denied custom ID is refused. No policy: all five entries and Custom…. | both | WP3 |
| 17 | Default's name: "Default · Fable", "Default · Opus 5.5", "Default". | positive | WP3 |
| 18 | Effort table: aliases; a 4.6 ID without `xhigh`; Default following the settings model. | both | WP3 |
| 19 | Codex catalog: decode of both sources; a wrong version or junk is a failure; cache reuse inside 10 minutes and refresh after, on a manual clock; a failure keeps the last list and retries after a minute; a stale reply is ignored; forced refresh. | both | WP3 |
| 20 | Memory: round trip; mode 0600; a corrupt file is empty. | both | WP3 |
| 21 | Form rules R1 to R5, each with its positive and negative case; hostile remembered values dropped on load. | both | WP4 |
| 22 | Lists: one open at a time; closed by a choice, a tile, the other button, Esc; Esc closes a list before the panel (through the controller). Arrow keys and Return choose. | both | WP4 |
| 23 | Custom ID: valid kept and listed; invalid and denied refused with their messages; Esc restores the previous choice; focus moving between the two fields keeps the hold. | both | WP4 |
| 24 | Codex states: loading, loaded, built-in and failed each give the right entries and status line; a launch while loading passes no `-m`; an option with an invalid ID is not shown. | both, every list path | WP4 |
| 25 | **Draft kept on failure:** a failed launch (any error, including "exited right away") keeps the prompt, the model and the effort and saves no memory; a success clears the prompt and saves. | both | WP4 |
| 26 | End to end through the controller: Opus and High with a prompt yields `["claude", "--model", "opus", "--effort", "high", "<prompt>"]`; every entry of every list fixture passes row 3's check. | both | WP4 |
| 27 | Geometry: five recent folders plus the Model row fit 363 pt; 18 entries fit the list; a nineteenth produces the "Showing…" line. | both | WP4 |
| 28 | Existing New Task tests pass unchanged (inert sources). | regression | WP4 |

The row's model is already covered by `ModelHarnessTests`; V4 is the live check.

## 8. Snapshots

`NewTaskModel.demo` takes a state. Every shot below is added to `Snapshot.swift`, rendered,
opened and committed to `docs/screens/`. The three existing `13-new-task*` shots change (they gain
the Model row) and are re-rendered.

| Shot | State (mock-up) |
|---|---|
| `13-new-task` | Codex, Default (B) |
| `13-new-task-model-claude` | Claude, "Default · Fable", five recent folders: the tightest fit (A) |
| `13-new-task-model-list` | Claude list open, pointer on Sonnet (C) |
| `13-new-task-model-policy` | Claude list under an allow-list (D) |
| `13-new-task-effort-list` | Effort list open, High ticked (E) |
| `13-new-task-model-custom` | custom field with text (F) |
| `13-new-task-model-custom-long` | a 40-character ID kept, cut in the middle (G) |
| `13-new-task-model-invalid` | refused ID with its message (H) |
| `13-new-task-codex-list` | twelve entries, two columns (I) |
| `13-new-task-codex-list-full` | eighteen entries with long names, three columns |
| `13-new-task-codex-loading` | (J) |
| `13-new-task-codex-builtin` | built-in list with its status line (K) |
| `13-new-task-codex-failed` | (L) |
| `13-new-task-exited` | "exited right away" with the draft kept (M) |

Fixtures use model names already in the repository's tests. No vendor logo is rendered.

## 9. Risks

| # | Risk | Handling |
|---|---|---|
| R1 | `IslandController.swift` and `Snapshot.swift` are also changed by the open subagent-tree PR (#49). | Land in sequence. Whichever is second merges `main` and re-renders. |
| R2 | The one-second settle makes every launch feel slower. | Terminal is in front for that second. If the renders or daily use say otherwise, the constant is one line; zero restores today's behaviour without removing the protocol. |
| R3 | A CLI that rejects a model inside the session, not at startup, is not caught. | Nothing is lost: the session is open with the prompt in it, and the user switches model there. |
| R4 | `codex debug models` is a debug command and may change. | The fallback then yields Default and Custom…, which still launches. Test 13 covers it. |
| R5 | `model/list` is slow or needs the network. | The list never blocks launching; the button works from memory; six-second limit, then the built-in list. |
| R6 | The "Default · <name>" label is wrong when a project, an environment variable or managed settings override the user's file. | H2 covers projects. The row shows the real model at the first event. |
| R7 | The policy filter hides more than the CLI would (a denied old Opus hides the alias). | Deliberate: Bellhop cannot resolve an alias. The user can still pick Default. |
| R8 | An older Claude Code without `--effort` or `fable`. | It exits with its own message; the draft is kept (5.6). |
| R9 | The request file gains fields a stale helper would ignore. | App and helper ship in one bundle; the update notice (#45) already asks for a restart after an update. |
| R10 | V1 or V2 contradict the tables in 5.2. | Each is one function with its own tests; the builder corrects the table and cites the doc. |

## 10. Done when

- All four packages are integrated on `feat/model-picker` and `scripts/gate.sh --runs 2` is green.
- `swift build -c release` has zero warnings.
- Every shot in section 8 is rendered, opened and committed.
- An independent review finds no high finding; the reviewer checks test 3 by trying to add a
  forbidden flag and watching it fail.
- The owner has seen the renders (H1) and run V4.
