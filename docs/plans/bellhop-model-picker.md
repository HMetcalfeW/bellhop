# Bellhop: choose the model and effort in New Task

A buildable plan: four work packages that own disjoint files, three in parallel and then one.
`AGENTS.md` binds every builder (safety rules, tests for the positive and the negative case, render
and look, one worktree per builder, and the run limits in section 6). Read
`docs/plans/bellhop-apple-settings.md` for the design rules this follows.

Line numbers are for `main` at `86c53e4`.

## 0. Decisions on record

Owner: "I like being able to start sessions but it would be nice to select the model."

`needs Hunter`. It does not block the build: v1 ships without it.

| # | Question | Recommendation |
|---|---|---|
| H3 | **The account's own Codex model list, through `model/list` on `codex app-server`.** It would show exactly the models the signed-in account can use. What Codex does when Bellhop runs it, as the review of this plan found: the app-server may refresh its model list online using the user's sign-in, and it writes thousands of files into the Codex home. Bellhop itself would read no credential, but `AGENTS.md` does not name the call either way. | **Not in v1.** v1 reads only the catalog built into the installed Codex, offline (M5). Approve this later only if that catalog proves wrong in daily use (models missing, or listed but refused). If approved it is a follow-up package (section 11), with one sentence added to `AGENTS.md` Safety in the same PR: `model/list` is allowed; `account/rateLimits/read` and `account/usage/read` stay forbidden. |

Decided. `host decided` rows were settled by the lead session after the plan's review; the rest are
`architect decided`.

| # | Decision | Why |
|---|---|---|
| H1 | `host decided`: **the list opens in place.** A pop-up button in System Settings' style opens a ticked list where the folder rows are (M2). | The settings plan's S14 allows "a switch, a segmented control or a page of ticked rows" and never an `NSMenu`. The floating menu first asked for was designed and dropped (5.7). |
| H2 | `host decided`: **project-level Claude settings are read**, read-only, the same three keys: the chosen folder's `.claude/settings.local.json` and `.claude/settings.json`, ahead of the user's file. | A project can set `model` and override the user's file, so "Default · Fable" would be wrong inside it. |
| M1 | **The Model row sits directly under the harness tiles**, above Folder. | The model list belongs to the harness and changes with it. Reading order becomes who, which model, where, what, go. The panel keeps its 363 pt height: with five recent folders the content is 353 pt (5.7). |
| M2 | **The list opens in place of the folder rows**, as ticked rows in up to three columns. Prompt and Launch stay visible. | The island routes clicks through its own target frames, and the prompt is a real AppKit text field. A floating menu would overlap live targets and that field, and a long Codex list would need a scrolling region inside it. Replacing the folder rows has nothing beneath it to mis-click, needs no scrolling, and reuses the panel's existing "ticked row" look for recent folders. |
| M3 | **Remember the last choice per harness, not per folder.** Saved when a launch is confirmed. | The choice follows the task more than the folder. Per-folder memory would change the Model button when you pick a folder, after you had already set it. If the owner wants it later it is a key change in one file. |
| M4 | **"Default" passes no flag.** For Claude it reads "Default · Fable" when the settings name a model. For Codex it reads "Default". | Passing nothing lets each CLI apply its own precedence (environment, project, profile). Codex's default depends on `config.toml` layers and profiles that Bellhop does not parse; a guessed name would be wrong some of the time. |
| M5 | **The Codex list is the catalog built into the user's own Codex**, read with `codex debug models --bundled`, plus Custom…. It is not a list compiled into Bellhop, and in v1 it is not the app-server's (H3). If the command fails, the list is Default and Custom…. | A list compiled into Bellhop is stale the week after a model ships. The bundled catalog is offline, needs no sign-in, and always matches the installed CLI. Verified on codex-cli 0.174.0 (section 3). It can name a model the account cannot use; the CLI then says so in the session (R3), and Custom… covers a model it lacks. |
| M6 | **Claude's policy filter is a courtesy, not a control.** Bellhop hides what `availableModels` and `deniedModels` rule out; the CLI still enforces its own policy, including managed settings Bellhop does not read. | Bellhop cannot see every settings layer. Hiding what will fail is good manners; claiming to enforce policy would be false. |
| M7 | **A launch that dies at once is detected by the app on its own clock**, through a second write-once file beside the receipt. The panel waits up to one second after "started" before it closes. | See 5.6. The alternative, a timer inside the helper, puts a wall-clock wait in the path the hook tests run, which `AGENTS.md` forbids. The cost is that the panel stays up to a second longer on every launch; Terminal is already in front by then. |
| M8 | **No effort on the row, and no placeholder row before the first event.** | The row's model comes from the session's own first event, about a second after launch (5.5). Hook payloads carry no effort. A placeholder row would be state Bellhop invented. The live effort is a roadmap item (X6). |
| M9 | **Claude effort values offered are `low`, `medium`, `high`, `xhigh`, `max`.** | That is the set the installed CLI (2.1.337) lists for `--effort`. A value its help does not list would fail the launch. |
| M10 | **No CLI version probing.** | An older CLI that lacks `--effort` or an alias exits with its own message in Terminal, and M7 keeps the draft. |
| M11 | **One PR** for all four packages, on `feat/model-picker`. | Owner rule: fold related work into one PR. |
| M12 | `host decided`: **the picker does not wait for #49.** Whichever of #49 and `feat/model-picker` lands second merges `main`. | The two share eight files (R1) but no behaviour; holding either one costs more than one merge. |
| M13 | `owner decided`: **Codex's Default follows the account's answer.** When the account's own list answers, Default reads "Default · <default model name>" and Effort is enabled with that model's efforts. On the built-in catalog, Default reads "Default", Effort is disabled and reads "Default", and the list says "Built-in list. Your account's models didn't load." | `model/list` marks the account's default model and its efforts (H3 is approved); the built-in catalog does not say which model the user's configuration selects, so nothing can be guessed there. |

## 1. Goal

In New Task, pick the model and the effort for the session about to start, for Claude and for
Codex. Bellhop passes that choice to the CLI and nothing else, remembers it per harness, and keeps
the whole draft if the CLI dies on the way up.

## 2. Non-goals

- Any permission, sandbox, approval or profile flag. Bellhop adds `--model`, `--effort`, `-m` and
  one `-c model_reasoning_effort=…`, and no other option, ever.
- Reading `~/.codex/auth.json`, the Keychain or any token; calling `account/rateLimits/read`,
  `account/usage/read` or any OAuth endpoint.
- Starting `codex app-server` for this feature, or calling `model/list` (H3; section 11).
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
| `codex debug models --bundled` prints `{models: [{slug, display_name, visibility, priority, default_reasoning_level, supported_reasoning_levels: [{effort, description}]}]}`; its help says it skips the refresh and dumps only the catalog shipped in the binary. The output is about 920 KB, because each entry carries its full instructions | run locally |
| For the gated follow-up only (section 11): `model/list` takes `{cursor, limit, includeHidden, modelProvider}` and returns `{data: [Model], nextCursor}`; a `Model` has `model`, `displayName`, `hidden`, `isDefault`, `supportedReasoningEfforts` | `codex app-server generate-json-schema` |
| Codex effort values vary by model (the bundled catalog includes `ultra` on some) | same output |

To verify before coding (each is a few minutes; record the result in the PR):

- **V1.** From the Claude Code model configuration page: which effort values each current alias accepts, Haiku in particular. Adjust the one table in 5.2.
- **V2.** From the same page: the value shape of `availableModels` and `deniedModels` (arrays of aliases, full IDs or both). Adjust the matching rule in 5.2 if it differs.
- **V3.** `bellhop-hook codex-models` against the real Codex on the dev Mac prints the bundled list in well under five seconds, and leaves the Codex home untouched: compare a recursive file listing of it before and after. Repeat with a temp `CODEX_HOME` that has no sign-in; the output is the same.
- **V4.** After install, the owner launches once with Opus and once with a Codex model: the row shows the model at the first event (5.5).

## 4. What exists today

| Concern | Where | Note |
|---|---|---|
| The launch request | `Sources/BellhopSupport/TaskLaunch.swift:10` | `harness`, `cwd`, `prompt`; `validate()` at `:42`; `arguments` at `:50` is the one place a command is built |
| The helper | `Sources/BellhopHook/TaskCommand.swift` | consumes the request, spawns the CLI with `posix_spawn` (no shell), writes the `started` receipt at `:33`, then waits for the child |
| The app side | `Sources/Bellhop/TaskLauncher.swift` | publishes the request, asks Terminal to run `bellhop-hook launch <uuid>`, polls for the receipt on an injected clock (`:72`) |
| The form | `Sources/Bellhop/NewTaskModel.swift`, `NewTaskView.swift` | 363 pt panel; the prompt is cleared only when the launch reports success (`NewTaskModel.swift:100`) |
| Routing and keys | `Sources/Bellhop/IslandController.swift:1565` (`performNewTask`), `:1806` (`handleNewTaskKey`), `:1672` (`keyGoesToField`) | |
| Running hook subcommands from the app | `Sources/Bellhop/CodexHooks.swift:58` | an injectable runner; `CodexModelCatalog` copies its shape. The app-server client (`Sources/BellhopHook/CodexRPC.swift`) is not used by this plan |
| Tests | `Tests/BellhopTests/TaskLaunchTests.swift`, `scripts/test-task-hook.py`, the fake `codex` in `scripts/test-hook.sh:444` | |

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
- A bad model or effort throws a new `Failure.choice`, and each side handles it by name:
  - The helper (WP1) adds `.choice` to the catch at `TaskCommand.swift:22` that writes the
    `request` receipt. Without that it would fall to the catch-all below it, which writes no
    receipt, and the form would wait out the whole timeout. The CLI is never run.
  - The form (WP4) gives `.choice` its own branch in the catch at `NewTaskModel.swift:85-89`,
    with the message "That model or effort can't be used. Choose another." Without it the
    catch-all there would tell the user their prompt is too long.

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

enum ClaudeModelCatalog {
    struct Options: Equatable {
        let models: [TaskModelOption]   // Default first, then what policy allows, then the kept custom ID
        let offersCustom: Bool          // false under an allow-list
    }
    static func options(_ settings: ClaudeModelSettings, custom: String?) -> Options
    static func efforts(for id: String?, settings: ClaudeModelSettings) -> [String]
    static func allowsCustom(_ id: String, settings: ClaudeModelSettings) -> Bool
    static func settingsFiles(folder: String?, environment: [String: String], home: URL) -> [URL]
}
```

**Reading.** `read` decodes each file through a private `Decodable` type that has only `model`,
`availableModels` and `deniedModels`. Nothing else in the file (an `env` block can hold keys) is
ever held, logged or stored. A missing file, invalid JSON, a file over 1 MB, or a key of the wrong
type counts as absent. `model` and `available` come from the first file that has them; `denied`
is the union.

**Which files.** `settingsFiles(folder:environment:home:)` returns, highest precedence first: the
chosen folder's `.claude/settings.local.json`, its `.claude/settings.json`, then the user's
`.claude/settings.json` (H2). With no folder it returns the user's file alone. The user's file is
under `environment["BELLHOP_HOME"]` when that is set and not empty, else under `home`. That is the
hook installer's rule, written again here: the installer's copy lives in the hook target, which
the app cannot import. `BELLHOP_HOME` is the only key read from the environment. The form reads
the files again when the panel opens and when the folder changes.

**Options.** `options(_:custom:)` returns `Options`: `models` holds, in order, Default, Opus,
Sonnet, Haiku, Fable and the kept custom ID if any, each with its efforts; `offersCustom` says
whether the list ends with Custom….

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

**Effort.** `efforts(for:settings:)` is the one table. Aliases and unknown IDs get `low`,
`medium`, `high`, `xhigh`, `max`. An Opus or Sonnet ID at version 4.6 gets the list without
`xhigh`. Default (`nil`) uses the list for `settings.model`, or the full list when there is none.
V1 may shorten a row; the doc URL goes in a comment beside the table.

### 5.3 Codex: the list

v1 has one source, the catalog built into the installed Codex. No app-server is started (H3).

**In the hook binary.** New subcommand `bellhop-hook codex-models`, in a new
`Sources/BellhopHook/CodexModels.swift`.

1. Find Codex with `CodexInstaller.locateCodex` and the same home rule `codex-status` uses.
2. Run `codex debug models --bundled` with the allow-listed environment
   (`ChildEnvironment.codexAppServer`) and a five-second limit, after which the child is killed.
3. **Read the child's stdout while it runs**, on its own queue, and stop at a 2 MB cap. The output
   is about 920 KB, far more than a pipe holds, so a reader that waits for the exit first would
   deadlock against a child blocked on a full pipe. Output past the cap, or the limit passing,
   is a failure. Stderr goes to the null device.
4. Keep entries whose `visibility` is `list`, ordered by `priority`. Print one JSON object on
   stdout and exit 0. If the command fails, its output does not parse, or there is no Codex,
   print nothing and exit 4.

```json
{"v": 1, "source": "bundled",
 "models": [{"id": "gpt-6.2-sol", "name": "GPT-6.2-Sol", "efforts": ["low", "medium", "high"]}]}
```

`id` is the value for `-m` (the catalog's `slug`), `name` its `display_name`, `efforts` the
`effort` of each supported level. `source` is always `bundled` in v1; the field is there so the
follow-up in section 11 needs no new version. The catalog marks no model as the user's default,
and the contract carries none (M13). The subcommand opens no file in the Codex home and writes
nothing anywhere.

**In the app.** In `TaskModelCatalog.swift`, shaped like `CodexHooks`: an injectable runner and
clock, a generation counter so a slow old reply cannot replace a newer one, results on the main queue.

```swift
struct CodexModel: Equatable { let id: String; let name: String; let efforts: [String] }

final class CodexModelCatalog {
    typealias Runner = (_ executable: String, _ args: [String],
                        _ completion: @escaping (Int32, String) -> Void) -> Void   // as CodexHooks.Runner
    enum State: Equatable { case idle, loading, loaded, failed }

    private(set) var state: State = .idle
    private(set) var models: [CodexModel] = []   // the last good list; kept through a refresh or a failure
    var onChange: (() -> Void)?                  // after `state` or `models` changes

    init(binary: String, runner: @escaping Runner, now: @escaping () -> Date = Date.init)
    func refresh(force: Bool = false)            // runs `<binary> codex-models` unless the cache is fresh
    static func decode(_ output: String) -> [CodexModel]?   // nil: not version 1, or does not parse
}
```

- Cache, in memory: a loaded list is reused for 10 minutes (it changes only when the CLI is
  updated); a failure is retried after 1 minute; "Try Again" calls `refresh(force: true)`.
- The form refreshes when the panel opens with Codex selected, and when Codex is selected.
- Exit 4, any other non-zero exit, or output `decode` refuses, sets `failed`.

### 5.4 What is remembered

New file `Sources/Bellhop/TaskChoiceMemory.swift`: a small store over one JSON file,
`new-task.json` in Bellhop's support folder, mode 0600, written atomically.

```swift
struct TaskChoice: Codable, Equatable { var model: String?; var effort: String? }

struct TaskChoiceMemory {
    init(file: URL)
    func load() -> [TaskHarness: TaskChoice]                 // empty when the file is missing or unreadable
    func save(_ choice: TaskChoice, for harness: TaskHarness)  // keeps the other harness's entry
}
```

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
  custom entry, with its remembered effort. The catalog is not the account's list; the CLI is the judge.
- **R4.** With the model on Default: Claude's efforts are those of the settings model, or the full
  list. For Codex they are the account default model's, and with no account default (the built-in list, or none loaded) the Effort button is disabled and reads "Default", and no `-c` is passed (M13).
  A Codex custom ID that the catalog does not list offers Default only, plus its remembered effort if any.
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
When a status line is needed (loading or failed) it takes the sixth line and columns hold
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
| Failed | Couldn't load Codex's model list. |
| Retry | Try Again |
| Too many to show | Showing 15 of 22. Use Custom… for the rest. |
| Invalid custom ID | Enter a model ID: no spaces, no leading dash. |
| Denied custom ID | That model is turned off in your Claude settings. |
| A choice refused at launch | That model or effort can't be used. Choose another. |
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

B. Default. Codex selected. With the account's list: the default model is named and Effort is
   enabled. On the built-in list (or before it loads): "Default", and Effort is disabled.
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default · GPT-6.2-Sol ⌃⌄ ]     Effort  [ Default ⌃⌄ ]             │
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

I. Codex list, from the catalog built into the installed Codex. Twelve entries make two columns;
   up to eighteen fit in three.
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

J. Codex list loading (first open, nothing cached). Launch is never blocked. Effort stays on
   Default while the model is Default.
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

K. The catalog could not be read (no Codex CLI, or the command failed).
┌────────────────────────────────────────────────────────────────────────────┐
│ ⋮  header and tiles as in A, Codex ticked                                  │
│ Model  [ Default ⌃⌄ ]     Effort  [ Default ⌃⌄ ]                           │
│   ✓ Default                                                                │
│     Custom…                                                                │
│                                                                            │
│                                                                            │
│                                                                            │
│   Couldn’t load Codex’s model list.   [ Try Again ]                        │
│ Prompt  [ Fix the mobile pricing table.                                  ] │
│ [ Launch in Codex ]                                                        │
└────────────────────────────────────────────────────────────────────────────┘

L. The CLI started and exited at once. The prompt, the model and the effort are all kept.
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

WP1, WP2 and WP3 run in parallel. WP4 follows all three. Each builder works in its own worktree.

**Run limits.** The Mac's per-user process limit is shared by every session. A focused run
(`scripts/test.sh unit --filter …`, `scripts/test.sh hook`) may run at most two at once across
all builders. A full run (`scripts/test.sh` with no filter, `scripts/gate.sh`) goes only through
the lead's shared full-run lock script, which holds one of two machine-wide slots; its path is in
the queue item, not here. Builders run their focused commands; the lead runs the full gate once
on the integrated branch.

### WP1. The launch request, the command and the exit channel (M)

- **Files:** `Sources/BellhopSupport/TaskLaunch.swift`, `Sources/BellhopHook/TaskCommand.swift`,
  `Sources/Bellhop/TaskLauncher.swift`, `Tests/BellhopTests/TaskLaunchTests.swift`,
  `Tests/BellhopTests/TaskLaunchChoiceTests.swift` (new), `scripts/test-task-hook.py`.
- **Spec:** 5.1 and 5.6. `TaskLaunch.init` keeps its current call sites compiling (new parameters
  default to `nil`). `Failure.choice` joins the catch at `TaskCommand.swift:22` that writes the
  `request` receipt. `TaskLauncher.start` gains `settle:` beside `timeout:`. The existing launcher
  tests move their clock past the settle window where they expect success.
- **Depends on:** nothing.
- **Acceptance:** `scripts/test.sh unit --filter TaskLaunch` and
  `swift build --product bellhop-hook && python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook`.

### WP2. `bellhop-hook codex-models` (S)

- **Files:** `Sources/BellhopHook/CodexModels.swift` (new), `Sources/BellhopHook/main.swift`,
  `scripts/test-hook.sh`.
- **Spec:** 5.3, "In the hook binary": the bundled catalog only, read concurrently under the 2 MB
  cap and the five-second limit. No app-server, and `CodexRPC.swift` is not touched. Add the
  subcommand to the help text. Extend the existing fake `codex` in `scripts/test-hook.sh` to
  answer `debug models --bundled`, using the real command syntax; do not build a second fake.
- **Depends on:** nothing.
- **Acceptance:** `scripts/test.sh hook`.

### WP3. The catalogs and the memory (M)

- **Files:** `Sources/Bellhop/TaskModelCatalog.swift` (new), `Sources/Bellhop/TaskChoiceMemory.swift`
  (new), `Tests/BellhopTests/TaskModelCatalogTests.swift` (new),
  `Tests/BellhopTests/TaskChoiceMemoryTests.swift` (new).
- **Spec:** 5.2, 5.3 "In the app", 5.4's store, with the signatures pinned in those sections:
  `ClaudeModelSettings.read`, `ClaudeModelCatalog.options`, `efforts`, `allowsCustom` and
  `settingsFiles`, `CodexModelCatalog` and `TaskChoiceMemory`. WP4 is written against them, so a
  change to one is a deviation to report. The `BELLHOP_HOME` rule is reimplemented in
  `settingsFiles` (5.2); nothing here imports the hook target. Nothing here calls into WP1 or
  WP2: the JSON contract in 5.3 is the interface, and the form (WP4) applies WP1's validators.
  Start with V1 and V2.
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
  - `Failure.choice` gets its own branch in the catch at `NewTaskModel.swift:85-89`, with its
    own message (5.1).
  - The Claude settings are read again when the panel opens and when the folder changes (5.2).
  - `NewTaskModel.launch` builds the request with the choice, saves memory on success only, and
    on failure keeps prompt, model and effort.
- **Depends on:** WP1, WP2, WP3.
- **Acceptance:**
  `scripts/test.sh unit --filter 'NewTaskPicker|TaskLaunch|PanelGeometry|ForwardFeature|MergedKeysAndHeader|WaitingShortcut|UsageSettings|StatusItem'`
  (the last four build a controller or route keys through it, so they catch a regression in
  `IslandController.swift` and `App.swift`); the snapshots in section 8 rendered and opened (the
  `bellhop-snapshots` skill); then the lead runs the full gate twice on the integrated branch
  through the full-run lock (the launcher's timing changed).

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
| 6 | A request file with a bad model, and one with a bad effort, reaches the helper: the receipt is `request` (not empty, which would mean the catch-all took it), and the CLI is never run. | negative | WP1 (script) |
| 7 | An old-shape request (no model, no effort) still decodes and launches. | positive | WP1 |
| 8 | Exit channel: reserved at publish; written once; not created if missing; symlinks and loose modes refused; removed by `discard` and `removeExpired`. | both | WP1 |
| 9 | Launcher: `started`, then the clock passes the settle window: success. `started`, then an exit status inside the window: failure naming the harness. Clock frozen after `started`: still pending. | both | WP1 |
| 10 | Helper: a fake CLI that exits 3 leaves `3` in the exit file and returns 3; one that exits 0 leaves it empty; with the file already discarded nothing is created. | both | WP1 (script) |
| 11 | `codex-models` against the fake `codex`: hidden entries dropped, order by `priority`, exact JSON, `source` `bundled`, exit 0. | positive | WP2 |
| 12 | A catalog of realistic size (about 1 MB, larger than a pipe buffer) is read whole. One past the 2 MB cap fails with exit 4. | both | WP2 |
| 13 | **The source fails:** the command exits non-zero, prints junk, or no Codex is found: exit 4, empty stdout. A fake that never exits is killed at the limit; the test waits on the helper's exit status, not on a clock of its own. | negative, failure path | WP2 |
| 14 | The child gets the allow-listed environment (a secret-looking variable is absent). The subcommand starts no `app-server` (the fake records its arguments). No file under `Sources/` names `auth.json`. | negative | WP2 |
| 15 | Settings reader: alias and full-ID `model`; missing file; invalid JSON; wrong types; a file with an `env` block holding a fake secret yields a value whose description does not contain it. Precedence over three files: the project's local file beats the project's, which beats the user's; `denied` is their union. `settingsFiles`: `BELLHOP_HOME` set, empty and absent; with and without a folder. | both | WP3 |
| 16 | **Denied models hidden:** a denied alias; a denied full ID hides its family; an allow-list shows only its entries and no Custom…; deny wins over allow; a denied custom ID is refused. No policy: all five entries and Custom…. | both | WP3 |
| 17 | Default's name: "Default · Fable", "Default · Opus 5.5", "Default". | positive | WP3 |
| 18 | Effort table: aliases; a 4.6 ID without `xhigh`; Default following the settings model. | both | WP3 |
| 19 | Codex catalog: `decode` of the contract; a wrong version or junk is `nil`; exit 4 sets `failed`; cache reuse inside 10 minutes and refresh after, on a manual clock; a failure keeps the last list and retries after a minute; a stale reply is ignored; forced refresh. | both | WP3 |
| 20 | Memory: round trip; mode 0600; a corrupt file is empty. | both | WP3 |
| 21 | Form rules R1 to R5, each with its positive and negative case; hostile remembered values dropped on load. Codex on Default disables Effort and passes no `-c`. Changing the folder re-reads the settings and can change Default's name. | both | WP4 |
| 22 | Lists: one open at a time; closed by a choice, a tile, the other button, Esc; Esc closes a list before the panel (through the controller). Arrow keys and Return choose. | both | WP4 |
| 23 | Custom ID: valid kept and listed; invalid and denied refused with their messages; Esc restores the previous choice; focus moving between the two fields keeps the hold. | both | WP4 |
| 24 | Codex states: loading, loaded and failed each give the right entries and status line; a launch while loading passes no `-m`; an option with an invalid ID is not shown. | both, every list path | WP4 |
| 25 | **Draft kept on failure:** a failed launch (any error, including "exited right away") keeps the prompt, the model and the effort and saves no memory; a success clears the prompt and saves. A request that fails with `Failure.choice` shows the choice message, not the prompt-length one. | both | WP4 |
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
| `13-new-task-codex-loading` | Effort disabled on Default (J) |
| `13-new-task-codex-failed` | (K) |
| `13-new-task-exited` | "exited right away" with the draft kept (L) |

Fixtures use model names already in the repository's tests. No vendor logo is rendered.

## 9. Risks

| # | Risk | Handling |
|---|---|---|
| R1 | **Files shared with the open subagent-tree PR (#49).** Edited by both: `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/Snapshot.swift`, `Sources/Bellhop/App.swift`, `Sources/BellhopHook/main.swift`, `scripts/test-hook.sh`, `README.md`. Changed by #49 and relied on by this plan's acceptance runs, though not edited here: `scripts/test.sh`, `Tests/BellhopTests/PanelGeometryTests.swift`. | The picker does not wait for #49 (M12). Whichever lands second merges `main` (never a rebase), resolves these files, re-renders every shot, and re-runs the acceptance filters and the full gate before it is marked ready. |
| R2 | The one-second settle makes every launch feel slower. | Terminal is in front for that second. If the renders or daily use say otherwise, the constant is one line; zero restores today's behaviour without removing the protocol. |
| R3 | A CLI that rejects a model inside the session, not at startup, is not caught. The bundled Codex catalog makes this likelier: it can list a model the account cannot use. | Nothing is lost: the session is open with the prompt in it, and the user switches model there. If it happens often, that is the evidence H3 asks for. |
| R4 | `codex debug models` is a debug command; its output or its name may change. | The list then reads Default and Custom…, which still launches. Test 13 covers it. |
| R5 | The catalog is about 920 KB and grows with each release. | Read concurrently under a 2 MB cap and a five-second limit (5.3, test 12). Past the cap the list is Default and Custom…; raise the cap then. |
| R6 | The "Default · <name>" label is wrong when an environment variable or managed settings override the files Bellhop reads. | Project files are read (H2). The row shows the real model at the first event. |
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
- The owner has seen the renders and run V4.

## 11. Gated follow-up: the account's Codex list (H3)

Not built until the owner approves H3. Recorded so the decision has a shape.

- **What it adds:** `codex-models` first asks `codex app-server` for `model/list` (`limit` 100,
  `includeHidden` false, following `nextCursor`), on a short deadline, and falls back to the
  bundled catalog. The contract's `source` becomes `account`, and the panel says when it is
  showing the bundled list instead.
- **What Codex does when it runs:** the app-server may refresh its model list online with the
  user's sign-in, and it writes thousands of files into the Codex home. Bellhop reads no
  credential in either case.
- **Before building:** measure both on the dev Mac with a scratch `CODEX_HOME` (files written,
  connections opened), and put the numbers in front of the owner.
- **Files:** `Sources/BellhopHook/CodexRPC.swift`, `Sources/BellhopHook/CodexModels.swift`, the
  fake app-server in `scripts/test-hook.sh`, the status line in `NewTaskModel.swift`, and one
  sentence in `AGENTS.md` Safety.
