# Bellhop: worktree, branch and pull request on every live row

Three work packages for Sonnet builders: one, then two in parallel. The playbook
(`~/.claude/skills/playbook/SKILL.md`) binds every builder: stage only, never commit, tests for
the positive and the negative case, no files outside the package. Design direction:
`docs/plans/bellhop-apple-settings.md` (colour is never decoration; settings are rows in groups).

Base: `main` at `7d7d3fe`, branch `feat/git-context`. All three packages ship in one PR.

## 0. Decisions on record

Owner: "I need to know what git PR/git branch the various agents are working on because I'm
losing track of the worktrees." The owner runs 30 or more worktrees per repository, many of them
detached, with Claude and Codex sessions in them.

Lead decisions (claude-lead, delegated by the owner; binding, not reopened here):

| # | Decision |
|---|---|
| L1 | The branch is read live from disk: walk up from the session's cwd to `.git`, follow a `gitdir:` file, read `HEAD`. No subprocess. Cache by `HEAD`'s modification date. Refresh on the liveness sweep's cadence. Fall back to the transcript's or Codex's recorded branch when the cwd cannot be read. |
| L2 | In a linked worktree the folder label is the worktree root's directory name. #29's uniqueness rules stay. |
| L3 | Pull requests come from the GitHub CLI: `gh pr list --state open --json … --limit 100`, once per repository, at most every 2 minutes, only while the island is expanded or a row was just added; an allow-listed environment (`HOME`, `PATH`), a 10 s timeout, never on the main thread. Bellhop never reads gh's tokens or config. A missing, signed-out or offline gh means no numbers and no error UI. A General switch, "Show pull requests (uses GitHub CLI)", on by default when gh is found, stops every gh call when off. |
| L4 | Meta reads `harness · model · worktree-or-folder · branch #27`; a draft is `#27 draft`; detached is `detached 1a2b3c4`. Plain text in the meta style: no new colour, no pill. When space is short the model goes first, then the branch is cut in its middle, then the folder compacts. `main` and `master` stay hidden unless a pull request exists for them. |
| L5 | The row's context menu gets "Open Pull Request #27" and "Copy Branch Name". The finder matches `#27`, `27` and branch names. |
| L6 | Nothing new in the expanded header. |

Architect decisions. Every row is `architect decided`; none needs Hunter.

| # | Decision | Why |
|---|---|---|
| A1 | **Reuse `Git.checkout(for:)`; it stays in `SessionStore.swift`.** | It already does L1's walk, `gitdir:` file and `commondir` (`SessionStore.swift:487-505`), and the live row's branch already comes from it (`:164-176`), not from the transcript. What is missing is the sweep, the detached marker, the fallback and the cache. Moving the enum to its own file would be a refactor with no buyer. |
| A2 | **`Git.Head` is an enum: `.branch(name)` or `.detached(short)`.** `AgentSession.branch` holds a branch name only. | Today a detached `HEAD` is returned as a 7-character "branch" (`SessionStore.swift:516`), so nothing downstream can tell `1a2b3c4` from a branch of that name, and a PR lookup would be made for it. |
| A3 | **The cache holds parsed `HEAD` files only, as a value passed in and handed back** (the shape of `ScanCache`, `History.swift:51-58,142`). The `.git` pointer and `commondir` are re-read on every sweep. | A moved main repository rewrites `commondir` without touching `HEAD` (pinned by `SessionFinderTests.swift:93-99`); caching the whole checkout by `HEAD`'s date would freeze the old repository. The two files are under 200 bytes. A value needs no lock and drops unused entries by construction. |
| A4 | **The event-driven refresh stays; the sweep is added beside it.** | `SessionStart`, `Stop` and a cwd change update the row at once (`SessionStore.swift:125`); the sweep catches a `git switch` that no hook reports. |
| A5 | **The recorded branch arrives through `TitleLookup.Details`** and is kept on the session as `recordedBranch`. | The details lookup already reads the transcript and Codex's database on the metadata queue with the transcript path in hand; the sweep has no transcript path. A stored field makes the rule one line: live when readable, recorded when not. |
| A6 | **The pull request is a stored field of `AgentSession`, derived by the store** from per-repository lists. | `RowLabels(sessions)`, `SessionMatch.find` and the menu all take sessions; a second store would have to be threaded through five `RowLabels(` call sites and every `Metrics` height function. |
| A7 | **Repositories are keyed by `Git.Checkout.repository`, spelled as found (no symlink resolution).** | It is derived one-to-one from the common directory. A repository reached through two spellings costs one extra gh call; resolving would change values existing tests pin. |
| A8 | **CHANGED from L3: the field list adds `isCrossRepository`, and cross-repository pull requests are ignored.** | A fork's pull request has head `main` (or `patch-1`); matched by name alone it would put `#45` on every row sitting on `main`. The owner's branches live in the repository itself. |
| A9 | **A failed fetch clears that repository's numbers.** | L3: no gh, no numbers. A number on screen is then never older than the last successful fetch, and a merged PR cannot linger as "open". |
| A10 | **One gh process at a time; the 2-minute floor counts attempts, not successes.** | Thirty repositories cannot start thirty processes, and a signed-out gh is not retried every 4 s. |
| A11 | **The child's `PATH` is fixed: gh's own directory, then `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`.** It is not the app's `PATH`. | gh shells out to `git` to read the remotes; a GUI app's `PATH` has no Homebrew. A fixed list behaves the same from Finder and from a terminal. |
| A12 | **`Run.detached` gains four defaulted parameters** (`environment`, `directory`, `timeout`, `discardStderr`). | L3 asks for the existing helper. It merges stderr into the capture (`Run.swift:18-19`), which would corrupt the JSON; it has no environment, directory or deadline. Defaults keep every existing call site as it is. |
| A13 | **A pull request's URL is validated when parsed and opened through its own seam.** | `openExternal` is documented as "never a URL from data" (`IslandController.swift:157`); that promise stays true. |
| A14 | **A linked worktree's name is never hidden by the common-folder rule and never dropped.** | The rule hides the folder most rows share (`Session.swift:727,783`); two agents in one worktree would both lose its name, which is the thing the owner asked to see. |
| A15 | **L4's drop order applies only to a row that has a branch or PR to protect.** A row with neither keeps today's rules unchanged. | The model yields to the branch, not to nothing. Every existing no-branch layout test keeps its meaning. |
| A16 | **A cut branch keeps at least 16 characters** (`RowText.branchFloor`). | `detached 1a2b3c4` is 16 characters, so the one constant also means a detached label is never cut. |
| A17 | **A detached row has no "Copy Branch Name".** | There is no branch; the short commit is on screen. |
| A18 | **Numbers appear on live rows only**, not on Recent rows or history results in the finder. | Lists are fetched for repositories that have a live session (L3's triggers). |
| A19 | **The switch is the fourth row of General's first group, with L3's title as written; the page stays 216 pt.** | A group of its own with a footer would need a third page height, against the settings plan's S6. Measured on today's render, the content ends about 204 pt down with the row added: a 12 pt foot. |
| A20 | **With no gh installed the row is dimmed, reads off and is not a target.** | L3's "on when gh is found"; the title already says what it needs. |
| A21 | **A peek is not "expanded".** It shows what is cached. | L3 names the expanded island; a 3 s peek should not start a network call. |
| A22 | **Two open PRs from one head branch: the higher number wins.** | Deterministic, and the newer one is the one being worked on. |
| A23 | **Turning the switch on forgets the 2-minute floor.** | It is the user's own action; numbers that take two minutes to return look broken. |
| A24 | **The right-click menu gets no toggle for this.** | Settings plan S16: that menu is left as it is. |

## 1. Goal

Every live Claude or Codex row names the worktree it runs in, the branch or detached commit that
is checked out there now, and the open pull request for that branch, and offers that pull request
and branch name from its context menu and to the finder.

## 2. Non-goals

- GitLab, Bitbucket or any host gh does not serve. CI or review status. Closed or merged PRs.
- Claude Code subagents: they are not sessions and get no row.
- Writing to git or to GitHub. Bellhop reads three small files and runs one read-only gh command.
- Reading gh's config, hosts file, Keychain item or any token; calling the GitHub API directly.
- Pull requests on Recent rows and history results (A18); matching a detached commit to a PR's
  head; the branch being rebased while `HEAD` is detached mid-rebase (the row reads `detached …`
  until the rebase ends).
- Packed refs, `refs/` and the index: `HEAD` alone names the branch.
- The expanded header (L6), the right-click menu's toggles (A24), a third settings page height.
- A cwd inside a bare repository: it is not a checkout.

## 3. What exists

| Where | What |
|---|---|
| `SessionStore.swift:468-518` | `enum Git`: `Checkout(path, repository, branch)`, `root(for:)`, `checkout(for:)`, a private `branch(in:)` that returns a detached `HEAD` as its first 7 characters (`:516`). |
| `SessionStore.swift:125,153-206` | The live branch and checkout are read on the metadata queue on `SessionStart`, `Stop` and a cwd change, and applied under a request token (`:174-177`). A cwd change clears both (`:121-124`). `branchLookup` (`:57,166`) lets tests and snapshots replace the branch. |
| `SessionStore.swift:257-262` | The housekeeping timer: every 4 s, `prune()` and `sweepCodexTerminals()`. |
| `Transcript.swift:21-39`, `CodexHistory.swift:48,75-79`, `History.swift:186-192` | The transcript's first `gitBranch` and Codex's `git_branch` column. They feed `HistoryEntry.branch` only; no live row reads them today. |
| `TitleLookup.swift:28-61` | `Details(model, originator, launchCwd)` for a live session, from the transcript tail or Codex's database. |
| `Session.swift:681-780` | `SessionLabels.meta`: the folder label (shortest unique suffix, `first/…/last` compact form), the common folder hidden, `main`/`master` hidden (`:725`). |
| `RowText.swift:201-252` | `MetaPlan` and `metaPlan`: branch dropped first, then the folder, then the meta moves under the title. |
| `IslandView.swift:207-208,686-694,1076-1096` | Text columns (400 pt expanded, 396 pt in a peek), `RowMeasure.plan`, `MetaText`. |
| `SessionFinder.swift:17-48` | `SessionMatch`: `branch ?? checkout?.branch`, the searchable strings, `context`. |
| `IslandController.swift:1297-1356` | The right-click menu; a live row's starts with "Remove session" (`:1321-1327`). |
| `IslandController.swift:882-922,1394-1426` | Settings effects, `readGeneral()`, `Prefs`, `GeneralControls`. |
| `Run.swift:9-33` | `Run.detached`: no environment, directory or timeout; stdout and stderr share one capture. |
| `CodexLocator.swift:15,24-44` | The pattern for finding a CLI a GUI app's `PATH` lacks. |
| `Snapshot.swift:43-70,229-338` | The shot list and demo stores. `demoStore` runs metadata synchronously (`:232`); `demoLongTitleStore` does not, so its fake `.git` (`:317-319`) never reaches the render. |

## 4. Design

### 4.1 Types

In `SessionStore.swift`, inside `enum Git`:

```swift
/// What HEAD points at.
enum Head: Equatable {
    case branch(String)      // `ref: refs/heads/<name>`
    case detached(String)    // the commit's first 7 hex digits
    var branch: String?      // the name, nil when detached
    var label: String        // the name, or "detached 1a2b3c4"
}

struct Checkout: Equatable {
    let path: String         // the working tree's root: the directory that holds `.git`
    let repository: String   // the main working tree's root, or the bare repository; `path` outside a linked worktree
    let head: Head
    var branch: String? { head.branch }
    var isLinked: Bool { path != repository }
}

/// HEAD files already parsed, by path, with the modification date each was read at.
struct HeadCache { /* [String: (modified: Date, head: Head?)] */ }

static func checkout(for cwd: String) -> Checkout?                 // uncached; History and tests
static func checkouts(for cwds: Set<String>, cache: HeadCache)
    -> (found: [String: Checkout], cache: HeadCache)                // the returned cache holds only what this call used
```

In a new `Sources/Bellhop/PullRequests.swift`:

```swift
struct PullRequest: Equatable {
    let number: Int
    let isDraft: Bool
    let url: URL
    var label: String        // "#27" or "#27 draft"
    /// gh's JSON to open, same-repository pull requests by head branch. Anything malformed is skipped.
    static func parse(_ data: Data) -> [String: PullRequest]
}

/// The GitHub CLI as Bellhop uses it. Tests replace both closures.
struct GitHubCLI {
    var isInstalled: () -> Bool
    /// Lists `directory`'s open pull requests; `completion` runs on the main queue with gh's
    /// standard output, or nil when gh is missing, exits non-zero or runs out of time.
    var list: (_ directory: String, _ completion: @escaping (Data?) -> Void) -> Void

    static let arguments: [String]       // 4.4
    static let timeout: TimeInterval = 10
    static func locate(environment:isExecutable:) -> String?
    static func environment(gh: String, home: String) -> [String: String]   // HOME and PATH, nothing else
    static func live(locate: @escaping () -> String? = { GitHubCLI.locate() }, timeout: TimeInterval = GitHubCLI.timeout) -> GitHubCLI
}

/// Keeps each live repository's open pull requests current. Main thread only.
final class PullRequestWatcher {
    static let interval: TimeInterval = 120
    init(store: SessionStore, cli: GitHubCLI = .live(), now: @escaping () -> Date = Date.init)
    var enabled = true       // the General switch
    var expanded = false     // set by the controller
    func refresh()
}
```

On `AgentSession` (`Session.swift`, beside `branch` and `checkout`): `var recordedBranch: String?`
and `var pullRequest: PullRequest?`. On `TitleLookup.Details`: `var branch: String?`.

### 4.2 The HEAD reader

`Git.checkouts(for:cache:)`, per cwd:

1. The cwd must be an absolute path to an existing directory, else nothing (as today, `:489-490`).
2. Walk up to the first directory holding `.git`, at most 24 levels (as today). Paths are used
   as spelled; symlinks are not resolved (A7), so a symlinked cwd is found through the symlink.
3. `.git` is a directory: the git directory is `.git`, and `repository == path`.
4. `.git` is a file: its first line must start with `gitdir:`. The pointer, absolute or relative
   to the root, is the git directory. If that directory holds a `commondir` file, the common
   directory is that path (relative to the git directory); `repository` is its parent when it is
   named `.git`, else the common directory itself (a bare repository). With no `commondir`
   (a submodule) `repository == path`, so a submodule is not a linked worktree.
5. Read `HEAD` from the git directory through the cache: stat the file; when the cache has this
   path with the same modification date, use its answer; else read and parse it. Either way the
   entry goes into the returned cache.
6. Parse, first line, trimmed: `ref: refs/heads/<name>` is `.branch(name)`, where the name is
   1 to 255 characters with no control character. 40 or 64 hex digits are
   `.detached(first seven)`. Anything else is unreadable: another `ref:`, short hex, an empty or
   missing file, a file that cannot be read.
7. An unreadable `HEAD`, a `.git` file with no pointer, or a pointer to a missing directory gives
   no checkout. (Today these give a checkout with a nil branch; with `head` non-optional there is
   no such value, and "no checkout" is what turns the fallback on.)

`Git.checkout(for:)` is the same routine for one cwd with an empty cache. `Git.branch(for:)`
keeps its signature and returns `checkout(for:)?.branch`.

Edge cases, all tested (section 6): relative and absolute `gitdir`; a worktree of a bare
repository; a submodule; an unborn branch (no ref file yet: still `.branch`); a symlinked cwd; a
deleted or unreadable cwd; a cwd inside a bare repository (no `.git` entry: no checkout, unless
an enclosing directory is one, as today); a `HEAD` rewritten in place; `commondir` rewritten
with `HEAD` untouched.

### 4.3 The store

- **Sweep.** `refreshCheckouts()` is added to the housekeeping tick (`:258-261`). It takes the
  set of non-empty cwds and the cache, runs `Git.checkouts` on `metadataWork`, and on
  `metadataDelivery` stores the returned cache and applies each answer to every session whose
  cwd is still the one that was read. A second call while one is in flight does nothing.
  A session is written only when something changed. `onCheckoutSweep` (a new closure property)
  is then called.
- **One rule for the branch**, used by the sweep and by the event-driven refresh:
  `checkout` is what was read; `branch` is `branchLookup`'s answer when that seam is set (as
  today), else the checkout's branch when a checkout was read (nil when detached), else
  `recordedBranch`.
- **The recorded branch.** `TitleLookup.details` returns it in `Details.branch`: for Claude,
  `Transcript.head(url).branch`; for Codex, a new `CodexHistory.branch(forThread:db:)` that reads
  `git_branch` when the column exists. `Details` is non-nil when any of its fields is found. The
  store applies it with the originator and launch directory, under the same revision guard
  (`:191-196`); when the session has no checkout and no `branchLookup`, `branch` follows it.
- **Pull requests.** `setPullRequests(_ byBranch: [String: PullRequest]?, forRepository:)`
  stores or drops a repository's list and re-derives every session's `pullRequest`:
  the list for `checkout.repository`, looked up by `checkout.head.branch`. It is derived again
  wherever `checkout` is assigned. A detached session, a session with no checkout and a session
  showing only a recorded branch have none.
- **A cwd change** clears `branch`, `checkout` and `pullRequest` (`:121-124`) and keeps
  `recordedBranch`.
- The changed-or-not comparison (`:198-201`) includes the two new fields.

### 4.4 The gh runner

- **Finding gh.** `GitHubCLI.locate`: `/opt/homebrew/bin/gh`, `/usr/local/bin/gh`, then `gh` in
  each absolute directory of the app's `PATH`; the first executable file. Looked up again on
  every attempt, so a gh installed later is found.
- **The call.** `GitHubCLI.arguments` is exactly
  `pr list --state open --json number,headRefName,isDraft,url,isCrossRepository --limit 100`
  (A8). Bellhop passes gh no session data: the arguments are constant and the only input is the
  directory it runs in, `Checkout.repository`. Matching branches to pull requests is local.
- **The process.** `Run.detached` (A12) with `environment: GitHubCLI.environment(gh:home:)`,
  `directory:` the repository, `timeout: 10`, `discardStderr: true`. The environment has two keys:
  `HOME` (the user's home) and `PATH` (A11). On the deadline the process is sent `SIGTERM` and
  the completion still arrives from the termination handler with a non-zero status. `list`
  hands on the output only for exit 0.
- **`Run.detached`'s new parameters**, all defaulted so today's call sites are untouched:
  `environment: [String: String]? = nil` (nil inherits), `directory: URL? = nil`,
  `timeout: TimeInterval? = nil`, `discardStderr: Bool = false` (stderr to the null device).
- **Parsing.** `PullRequest.parse`: a JSON array; per element a positive integer `number`, a
  non-empty `headRefName`, `isDraft` (false when absent), and a `url` that is `https`, has a
  host, no user or password, and a path ending `/pull/<number>` with the same number. An element
  with `isCrossRepository == true`, or failing any check, is skipped by itself. Two elements with
  one head branch: the higher number (A22). Anything that is not a JSON array is an empty list.

### 4.5 The watcher

`PullRequestWatcher` sets `store.onCheckoutSweep` to its `refresh()` in `init`, so it is asked
every 4 s and decides for itself.

`refresh()`:

1. Off, or gh not installed: return.
2. The live repositories are the `checkout.repository` of every session that has a checkout.
   A repository is *fresh* when one of its sessions has an id not seen on the last refresh.
3. A repository with no live session any more has its list dropped from the store, and its
   last-attempt time dropped once that is over 120 s old.
4. A repository is *due* when it is not queued or running, its last attempt is missing or at
   least 120 s old, and the island is expanded or the repository is fresh.
5. Due repositories join a queue in sorted order. One runs at a time (A10): its attempt time is
   set when it starts; on completion the parsed list, or an empty one on failure (A9), goes to
   `store.setPullRequests`, and the next starts.

`expanded` becoming true calls `refresh()` at once. `enabled` becoming false empties the queue,
drops every list from the store and makes any answer still in flight be ignored; becoming true
forgets the attempt times (A23) and calls `refresh()`.

So: a row added while the island is closed warms its repository once; opening the island
refreshes anything older than two minutes; an island left open refreshes every two minutes; a
closed island with no new rows runs nothing.

### 4.6 Display

**Labels** (`SessionLabels.meta`, `Session.swift:715-732`):

- A session's *label path* is `checkout.path` when its checkout is linked, else its trimmed cwd.
  Folder labels, the shortest-unique-suffix rule and the compact form (`:741-780`) run on label
  paths exactly as they run on cwds today, so two worktrees both named `fix` in different parents
  become `a/fix` and `b/fix`.
- The common folder is judged among non-linked rows only. A linked row always has a folder label
  and `distinguishesFolder` is true for it (A14).
- `Meta.branch`: the detached label when the checkout is detached; else the branch name, hidden
  when empty, or when it is `main` or `master` and the session has no pull request.
- `Meta.pullRequest` (new): `pullRequest.label`.

**Plan** (`RowText.metaPlan`, which gains `pullRequest: String? = nil`). The branch and the PR
label are one part, joined by a space: `feat/x #27 draft`.

With neither a branch nor a PR the function behaves exactly as it does today (A15). With one:

| Step | Line | Placement |
|---|---|---|
| 1 | `harness · model · folder · branch #n` | beside the title, if title + gap + meta fit |
| 2 | the same without the model | beside the title |
| 3 | step 1's line | under the title, if the line fits the column |
| 4 | step 2's line | under the title |
| 5 | step 2's line with the branch cut in its middle (`truncateMiddle`) to the longest length, at least `branchFloor` (16), that fits | under the title |
| 6 | when a compact folder exists: it replaces the folder; the branch is whole if that fits, else cut as in step 5 | under the title |
| 7 | the compact folder when there is one, the branch at `branchFloor` | under the title; the view's middle truncation takes the rest |

The harness is never dropped. The folder is never dropped while there is a branch or PR. The PR
label and a detached label are never cut. The longest fitting cut is found by binary search; the
returned line is always re-measured.

`MetaPlan` gains `fullBranch: String?`: the uncut `branch #n` text, set only when the drawn
branch was cut, so plans that cut nothing compare equal to today's. `MetaPlan.spokenText` is the
text with the uncut branch put back.

**View** (`IslandView.swift`): `RowMeasure.plan` passes `m?.pullRequest`. `MetaText` takes the
plan's `fullBranch` and a `keepsEnd` flag (set when the row's meta has a branch or PR): its
tooltip is `fullFolder` and `fullBranch` joined by ` · `, its VoiceOver label is `spokenText`,
and it truncates in the middle when `keepsEnd` is set, so the last characters, the PR number,
survive. Font, size and `Theme.text3` are unchanged: no colour, no shape, no new view.

Examples, measured in the row's font (11 pt system, plus `RowMeasure`'s 4 pt slack) against the
400 pt column:

```
Codex CLI · gpt-6.2-sol · install-main · detached 7d7d3fe                             303 pt  step 3: whole
Claude Code · codex-picker-resume · feat/codex-picker-resume #27 draft                391 pt  step 4: the model went (457 pt with it)
Claude Code · finder-keys · feat/session-finder-…ach-and-usage-strip #131             400 pt  step 5: branch cut to 40 (455 pt whole)
```

In the 396 pt peek column the last line's branch is cut to 39 characters (394 pt).

### 4.7 Actions

- **Menu** (`makeMenu(removing:)`, `IslandController.swift:1315`). For a live row, before
  "Remove session": "Open Pull Request #27" when the session has a pull request (the same title
  for a draft), then "Copy Branch Name" when `branch` is non-empty (also on `main`; not when
  detached, A17). Each carries the session id and reads the session again when chosen. Two new
  seams beside `openExternal`: `openPullRequest: (URL) -> Void` (`NSWorkspace.shared.open`) and
  `copyText: (String) -> Void` (the general pasteboard).
- **Finder** (`SessionFinder.swift`). A live match carries the session's pull request. Its
  searchable strings gain `#27` (so `27` matches as a substring, like every finder term) and a
  detached checkout's short commit. In `context` the branch piece is the branch, or the detached
  label, followed by the PR label.

### 4.8 The setting

- `Prefs.showPullRequests`: key `showPullRequests`, true unless stored false.
  `GeneralControls` gains `showPullRequests`, `setShowPullRequests` and `githubCLIFound`.
- `SystemSettingsState` gains `showPullRequests` and `githubCLIFound`, read in `readGeneral()`.
- `SettingsAction.togglePullRequests` (a row, not in a list, no chevron) and
  `SettingsEffect.setShowPullRequests(Bool)`. The controller's effect stores the preference and
  sets `pullRequests?.enabled`.
- General's first group gets a fourth row, last: **"Show pull requests (uses GitHub CLI)"**
  (A19). On when the preference is on and gh is found. With no gh: `dim`, off, no target, and
  absent from `keyRows` (A20).
- The controller has `var pullRequests: PullRequestWatcher?` and sets its `expanded` to
  `mode == .expanded` in `apply` (`:614`). `App.swift` builds the watcher, sets `enabled` from
  the preference and hands it to the controller. Snapshots and tests build no live watcher.

## 5. Work packages

Order: **WP1, then WP2 and WP3 in parallel** (disjoint files). WP2 and WP3 each start from a
tree that holds WP1, in their own worktrees. Each leaves the tree building and green.

Acceptance for every package (logs to the scratchpad, never the tree):

```sh
swift build -c release 2>&1 | tee "$SCRATCH/build.log"; ! rg -n "warning:|error:" "$SCRATCH/build.log"
scripts/test.sh
git status --short        # staged, nothing committed
```

Never run the Bellhop binary except as `.build/release/Bellhop --snapshot <dir>`. Tests build
fake repositories and worktrees under a temp directory and use temp homes (`BELLHOP_HOME`,
`CODEX_HOME`); none reads `~/.claude`, `~/.codex` or runs a real gh.

### WP1: git and pull-request data (no views)

**Files owned**

- `Sources/Bellhop/SessionStore.swift` (the `Git` enum, the sweep, the branch rule, pull requests)
- `Sources/Bellhop/Session.swift` (only the two new stored properties of `AgentSession`)
- `Sources/Bellhop/PullRequests.swift` (new)
- `Sources/Bellhop/Run.swift`
- `Sources/Bellhop/TitleLookup.swift`, `Sources/Bellhop/CodexHistory.swift` (only `Details.branch`
  and `branch(forThread:db:)`)
- Tests: new `GitCheckoutTests.swift`, new `PullRequestTests.swift`; `StoreTests.swift` (only
  `GitTests`, `:187-200`); `SessionFinderTests.swift` (only the four `Git.Checkout(` constructions,
  `:10,59,81,82`, which become `head: .branch(…)`); `MetadataTests.swift`, `ModelHarnessTests.swift`
  and `CodexHistoryTests.swift` for additions

**Spec:** 4.1 to 4.5. Not `App.swift`: the watcher is built and tested but not started until WP3.

**Extra acceptance**

```sh
rg -n "Process\(\)" Sources/Bellhop -g '!Run.swift'                     # no output
rg -n "GH_TOKEN|GITHUB_TOKEN|hosts\.yml|\.config/gh" Sources             # no output
git diff --cached --stat -- Sources/Bellhop/IslandView.swift Sources/Bellhop/RowText.swift Sources/Bellhop/IslandController.swift   # no output
```

**Suggested line:** `feat(git): live checkout sweep and open pull requests per repository`.

### WP2: the row (after WP1; parallel with WP3)

**Files owned**

- `Sources/Bellhop/Session.swift` (`SessionLabels`, and `location(home:)` if a path-taking form
  is needed)
- `Sources/Bellhop/RowText.swift`, `Sources/Bellhop/IslandView.swift` (only `RowMeasure.plan`,
  `SessionRow`'s use of the plan, `MetaText`)
- `Sources/Bellhop/Snapshot.swift` (a new demo store and two shots)
- Tests: `RowLayoutTests.swift`, `SessionFollowupTests.swift`, `ViewModelTests.swift`,
  `NotchBlendTests.swift`, `PanelGeometryTests.swift`
- `docs/screens/*.png` except `settings-*.png`

**Spec:** 4.6. Snapshots:

- `Snapshot.demoGitContextStore()`: a store with synchronous metadata (as `Snapshot.swift:232`)
  over a fake repository written under `demoRoot`: a main checkout `Projects/bellhop` on `main`
  and three linked worktrees under `bellhop-worktrees/`. Sessions: `g1` Claude in
  `codex-picker-resume` on `feat/codex-picker-resume`; `g2` Codex in `install-main`, detached at
  a 40-digit commit starting `7d7d3fe`; `g3` Claude in the main checkout; `g4` Claude in
  `finder-keys` on `feat/session-finder-keyboard-reach-and-usage-strip`. Pull requests are
  injected with `setPullRequests`, keyed by `g1`'s own `checkout.repository`: `#27` draft for
  `g1`'s branch, `#131` for `g4`'s. No watcher, no gh.
- `15-expanded-git-context`: the four rows, expanded.
- `15-peek-long-branch`: a peek of `g4` (the 396 pt column).

**Extra acceptance**

```sh
.build/release/Bellhop --snapshot "$SCRATCH/shots"
```

Open each new shot and every changed `3-*`, `7-*`, `10-*` and `11-*` shot, then copy the owned
files into `docs/screens`. Must show the three lines of 4.6's examples: `g1` reads
`Claude Code · codex-picker-resume · feat/codex-picker-resume #27 draft` (no model); `g2` reads
`Codex CLI · gpt-6.2-sol · install-main · detached 7d7d3fe`; `g3` shows no branch; `g4` has no
model, a branch cut in its middle and `#131` whole, in both shots; all meta text in the one
grey; no pill, no colour that the same shot does not have without git context.

**Suggested line:** `feat(island): show worktree, branch and pull request on live rows`.

### WP3: actions, finder and the setting (after WP1; parallel with WP2)

**Files owned**

- `Sources/Bellhop/IslandController.swift`, `Sources/Bellhop/App.swift`
- `Sources/Bellhop/SessionFinder.swift`
- `Sources/Bellhop/SettingsTypes.swift`, `SettingsModel.swift`, `SystemSettings.swift`,
  `SettingsMenuView.swift`
- Tests: new `GitContextActionsTests.swift`; `SessionFinderTests.swift`;
  `SettingsMenuViewTests.swift` (including the four `GeneralControls(` constructions,
  `:19,488,832,1196`); `SettingsViewTests.swift` (the exhaustive switch at `:106`);
  `SystemSettingsTests.swift`, `SettingsSeamTests.swift`, `KeyboardTests.swift` where a pinned
  menu or key order changes
- `README.md` (the expanded-row sentence at line 33, "Find a session", the General line, and a
  short "Pull requests" paragraph: what gh command runs, that nothing but the repository
  directory is given to it, how to turn it off)
- `docs/screens/settings-general.png`

**Spec:** 4.7 and 4.8.

**Extra acceptance**

```sh
.build/release/Bellhop --snapshot "$SCRATCH/shots"      # open settings-general.png, copy it to docs/screens
git diff --cached --stat -- Sources/Bellhop/Session.swift Sources/Bellhop/RowText.swift Sources/Bellhop/IslandView.swift Sources/Bellhop/Snapshot.swift   # no output
```

`settings-general` must show four switch rows in the first group, the new one last and on, the
hot key group and its footer below, and nothing clipped at the island's bottom edge.

**Suggested line:** `feat(island): open a row's pull request, copy its branch, and a setting for gh`.

### After both

The orchestrator merges WP2 and WP3, runs the common acceptance once more and renders
`--snapshot` once into the scratchpad to confirm the two packages' shots agree with the merged tree.

## 6. Test plan

Output paths, each covered below: the expanded row beside the title; the expanded row with the
meta under the title; the peek row; the finder's result line; the context menu; the General row;
the tooltip and VoiceOver label. Agents: Claude and Codex. Checkouts: main, linked, detached,
submodule, worktree of a bare repository, none.

### WP1

**Reader, positive.** A main checkout read from a nested cwd (`repository == path`, not linked).
A linked worktree with a relative `gitdir` and one with an absolute `gitdir`: `path` is the
worktree's root, `repository` the main root, the head is the worktree's own, linked. A detached
`HEAD` of 40 and of 64 hex digits: `.detached` of the first seven, `branch` nil, label
`detached 0123456`. An unborn branch. A branch with slashes and non-ASCII letters. A worktree of
a bare repository: `repository` is the bare directory, linked. A submodule: not linked, its own
head. A symlinked cwd: found, `path` spelled through the symlink. Trailing whitespace and CRLF.

**Reader, negative (each gives no checkout).** An empty, relative, missing or non-directory
cwd. No `.git` up to `/`. A `.git` file with no `gitdir:`, with an empty pointer, with a pointer
to a missing directory. `HEAD` missing, empty, `hello`, 16 hex digits (the value `StoreTests`
pins today as a branch), `ref: refs/tags/v1`, `ref: refs/remotes/origin/x`, a branch name with a
control character, one of 256 characters. `HEAD` with no read permission. A cwd inside a bare
repository.

**Cache.** With `HEAD`'s content replaced and its modification date put back, the old answer is
returned; with the date moved on, the new one. The returned cache has an entry for each `HEAD`
this call touched and none for a cwd not asked about. `commondir` rewritten with `HEAD`
untouched: `repository` follows. Tests set modification dates explicitly; none sleeps.

**Store, positive.** `HEAD` rewritten with no hook event: after `refreshCheckouts()` the
session's `branch` and `checkout` are the new ones. A switch to a detached commit: `branch` nil,
`checkout.head` detached. A cwd that cannot be read: `branch` is the recorded one, for Claude
from a transcript fixture with `gitBranch` and for Codex from a database fixture with
`git_branch`; made readable again, the live branch returns. `onCheckoutSweep` runs once per sweep.
`setPullRequests`: a session on the branch gets the pull request; after a sweep onto another
branch it has that branch's, or none.

**Store, negative.** A transcript that says `old` under a `HEAD` that says `new`: `new`. A
sweep answer for a session whose cwd changed meanwhile is dropped. A second sweep while one is
in flight starts nothing. A cwd change clears `branch`, `checkout` and `pullRequest` and keeps
`recordedBranch`. No pull request for: a detached session, a session with only a recorded
branch, a session in another repository on a branch of the same name, any session after its
repository's list is set to nil. The existing `MetadataTests` pass unedited (`branchLookup`
still wins). A Codex database with no `git_branch` column gives no recorded branch and no error.

**Parser.** Positive: gh's output for two pull requests, one a draft; labels `#27` and
`#27 draft`. Negative: not JSON, an object, an empty array, invalid UTF-8; an element with no
`number`, a zero, negative or string `number`, no `headRefName`, no `url`; a URL that is `http`,
has a user, has a path that is not `/pull/<n>`, or names another number; `isCrossRepository`
true; two elements for one branch (the higher number). One bad element does not drop the good ones.

**gh.** `locate`: the Homebrew path first, then `/usr/local`, then `PATH`; a non-executable
file, an empty or relative `PATH` entry, and nothing found. `environment`: exactly the keys
`HOME` and `PATH`; `PATH` starts with gh's directory and contains `/usr/bin`. `arguments` is the
exact list in 4.4. `GitHubCLI.live(locate:)` against a fake `gh` shell script written to a temp
directory: it receives exactly those arguments, runs in the repository directory, sees only
`HOME` and `PATH` (the test sets `BELLHOP_TEST_MARK` in its own environment and the script's
dump lacks it), and its output comes back. Negative: the script exits 1 (nil); it writes noise
to stderr and exits 0 (stdout only); it sleeps past an injected short timeout (nil, well inside
a generous bound); no gh (nil, nothing launched).

**`Run.detached`.** `environment` replaces the child's environment; `directory` is the child's
cwd; `timeout` ends `/bin/sleep 30`; `discardStderr` drops stderr. With none of them the
existing `JumperTests` pass unedited.

**Watcher** (a fake `GitHubCLI` that records calls and is completed by hand; a clock moved by
hand). Positive: opening the island makes one call per distinct repository, so three worktrees
of one repository make one; the answer reaches every session of that repository; a row added
while collapsed makes one call for its repository; at 120 s, expanded, it calls again; the
second repository's call starts only when the first completes. Negative: collapsed with no new
row, no call; inside 120 s, no call, expanded or not; a nil answer clears that repository's
numbers and is not retried inside 120 s; off, no call; turning off clears every number, empties
the queue and ignores the answer in flight; turning on calls again at once (A23); gh not
installed, no call; a repository whose last session ended has its list dropped.

### WP2

**Labels.** Positive: a session deep inside a linked worktree is labelled with the worktree
root's name; two worktrees with one name in different parents get the shortest distinct
suffixes and compact forms as #29 gives folders; two sessions in one worktree both keep its
name while a third row sits elsewhere (A14); `Meta.branch` is `detached 1a2b3c4` for a detached
checkout; `Meta.pullRequest` is `#27` or `#27 draft`. Negative: a submodule and a main checkout
keep today's cwd-based label; `main` and `master` with no pull request give no branch (the
existing test at `SessionFollowupTests.swift:295` stays), and with one give `main`; a session
with no checkout and no recorded branch has neither.

**Plan** (the fake measures of `RowLayoutTests`). One test per step of 4.6's table, at the
width where it starts to apply and one point narrower. Properties over every width from 0 to
700: the harness is always first; with a branch or PR the folder is always present, the PR label
is always whole, a detached label is always whole, a cut branch is never under 16 characters;
once the meta is beside the title a wider column never moves it under. `fullBranch` is set
exactly when the branch was cut and `spokenText` then holds the whole branch. Negative: with no
branch and no PR every existing case gives today's plan; a model is not dropped when there is
nothing after it to protect; a branch of 16 characters or fewer is never cut. The three existing
tests that pin "the branch goes first" and "harness and model are never dropped"
(`RowLayoutTests.swift:27-34,74-79,87-95`) are rewritten to the new order.

**Real fonts and renders.** For `g1`, `g2` and `g4` of `demoGitContextStore`, `RowMeasure.plan`'s
text is the line in 4.6's examples (the 39-character cut in the peek) and fits its column at 400
and at 396. A row rendered with a pull
request has exactly as many hued pixels as the same row without one (no new colour). The demo
store's sessions carry the expected `checkout`, `branch` and `pullRequest`, which pins that the
snapshot does not depend on timing. Both placements and the peek are rendered.

### WP3

**Menu.** Positive: a row with a pull request and a branch lists "Open Pull Request #27",
"Copy Branch Name", "Remove session" in that order; choosing the first hands the PR's URL to
`openPullRequest`; choosing the second hands the branch name to `copyText`; a draft's title has
no "draft"; a row on `main` offers the copy. Negative: no pull request, no open item; detached,
no copy item; a history row and the empty area get neither; a pull request that went away while
the menu was open opens nothing; `openExternal` is never called with a PR URL.

**Finder.** Positive: `#27`, `27` and the branch name each find the live session; the short
commit finds a detached one; `context` reads `… · feat/x #27 draft · …` and
`… · detached 1a2b3c4 · …`. Negative: `#28` finds nothing; a history entry is not found by a
live session's number; `recordedHistoryBranchWinsOverCurrentCheckoutBranch` still passes.

**Setting.** Positive: the preference is on when nothing is stored; the General page lists the
row fourth and `keyRows` ends with `.togglePullRequests`; toggling emits
`.setShowPullRequests`, stores the preference and sets the watcher's `enabled`; entering
expanded sets the watcher's `expanded`, and collapsing or a peek clears it. Negative: with gh
not found the row is dimmed and off, registers no target and is not in `keyRows`, and
performing the action changes nothing; the action does nothing off the General page; with no
watcher set the controller's paths do not crash; the page's height is still 216.

## 7. Risks

- **R1. gh latency.** A call takes about a second and up to the 10 s deadline. Numbers appear a
  moment after the island opens. They can lengthen a row's meta enough to move it under the
  title, which makes the row 14 pt taller; the frozen-geometry rule already holds rows still
  while the pointer is in the list.
- **R2. Rate limits and many repositories.** One GraphQL request per repository per two minutes
  while the island is open: 30 an hour per repository against gh's 5,000. Calls are serial, so
  thirty repositories that all time out take five minutes to get through, once.
- **R3. Over 100 open pull requests.** `--limit 100` returns the newest hundred; an older
  branch's pull request is not shown.
- **R4. Privacy.** Nothing about a session is given to gh: fixed arguments, run in the
  repository's directory. GitHub sees what it sees when the owner types `gh pr list` there. gh
  reads its own sign-in; Bellhop reads neither that nor gh's config, and a gate greps for it. Off
  in General stops every call.
- **R5. gh's sign-in lives where only `HOME` points.** A gh configured through `GH_TOKEN`,
  `GH_CONFIG_DIR` or `XDG_CONFIG_HOME` is signed out as far as this call can tell: no numbers.
  That is L3's allow-list working as decided.
- **R6. Which repository gh picks.** With several remotes gh chooses the base repository by its
  own rules; in a fork that is the upstream, whose pull requests from the fork are
  cross-repository and so ignored (A8). Fork workflows get no numbers. A bare repository may not
  satisfy gh at all: no numbers.
- **R7. The sweep reads disk every 4 s.** For thirty sessions that is a few hundred `stat`
  calls and at most sixty reads of files under 200 bytes. A cwd on a hung network volume stalls
  the metadata queue, as a `SessionStart` there does today; the in-flight guard stops sweeps
  piling up behind it.
- **R8. Protected folders.** Reading `HEAD` under Documents, Desktop or Downloads can raise the
  system's consent prompt, as it can today on `SessionStart`. Denied, the row falls back to the
  recorded branch.
- **R9. The recorded branch is a first value.** The transcript's first `gitBranch` is where the
  session started. It shows only when the cwd cannot be read, and never gets a pull request.
- **R10. Rows take a second line more often.** A row with a branch no longer sheds it to stay
  beside a long title. Check the density with thirty rows on device.
- **R11. Detached rows changed meaning in code.** A detached `HEAD` was a 7-character "branch"
  and is now `checkout.head`. After WP1 alone a detached row shows no label until WP2 lands;
  the three packages ship together.
- **R12. General's foot is 12 pt, not 16** (A19). If it reads cramped, the fix is a page-height
  decision, not a layout tweak.
- **R13. Mid-rebase** a row reads `detached …`; it returns to the branch when the rebase ends.
- **R14. Parallel packages share a base.** WP2 and WP3 must both start from WP1's result; a
  builder that starts from `main` will not compile.
