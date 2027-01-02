# AGENTS.md — Bellhop

Rules for every agent working in this repo: Claude Code sessions and their subagents, and Codex
sessions and their role agents. The owner's direct instructions win over this file, and this file
wins over a tool's defaults, including any global "never commit or push" rule (see Git and PRs).
Each rule gives its reason, which usually comes from a real incident.

## Repo map

- `Sources/Bellhop/`: the app (SwiftUI island, session store, relay, settings). `Theme.swift` holds
  every colour; `Snapshot.swift` lists every rendered state.
- `Sources/BellhopHook/`: `bellhop-hook`, the hook binary and its installers. `Sources/BellhopSupport/`: shared code.
- `Tests/BellhopTests/`: Swift Testing (`import Testing`, `@Test`, `@Suite`). `scripts/test-*.sh|py`:
  end-to-end checks for the hook, release, relaunch, cask and the helper scripts below.
- Design plans are never committed: keep a plan outside the repo and name it in its queue item. A plan file left untracked in the tree also stops `worktree.sh clean`, so it is not lost silently. `docs/screens/`: committed renders.
- `.agents/skills/`: the repo skills (see Skills). `.claude/skills/` holds symlinks to them.
- `ARCHITECTURE.md`: the tech stack, every dependency and service, and how the pieces fit. A new
  dependency, framework, system tool or external service updates it in the same PR.
- CI runs `Swift and hook tests` and `Static checks` on every PR to `main`. Two macOS jobs split
  `scripts/test.sh mac` (every stage except the three Linux-portable ones) between them: `Swift tests`
  (`unit`) and `Hook, script and release checks` (`scripts`, with the zero-warning release build beside it).
  `Swift and hook tests` is a Linux job that passes only when both do. On a PR that changes nothing the
  `test-entry` and `hang-guard` stages read (`affects_runner_tests` in `scripts/ci-changes.sh`), the second
  job adds `--skip-runner-tests` and leaves out those two, which test only the test runner; a push to
  `main`, the nightly run and a missing or failed decision run them. On a PR that changes only
  `Sources/Bellhop/`, its Swift tests (`IslandSurfaceTests.swift` aside), renders, `README.md` or docs
  (`script_tests`), that job runs its release build and no stage. `Static checks` runs shellcheck,
  actionlint, `scripts/check-banned.sh` and
  `scripts/test.sh portable` (the stages check-banned, ci-workflows and ci-changes, which run no
  Swift). `scripts/test.sh` with no argument still runs every stage, and so does `scripts/gate.sh`; a
  new stage belongs to `mac` unless it is proven on a hosted Linux runner, a stage of `mac` belongs to
  exactly one of `unit` and `scripts`, and `scripts/test-test-entry.sh` fails if a stage is lost or run
  twice. The nightly run (05:17 UTC on `main`)
  reports a failure by opening or updating one issue titled `Nightly macOS tests failed on main`; the
  next green nightly comments on it and closes it.
  A docs-only PR is the one exception: when the `Which checks apply` job reports it,
  `Swift and hook tests` is skipped by design (see Hosted checks).

## Commands

```sh
scripts/test.sh                       # the test gate: Swift tests in two processes (fails below a test-count floor), hook, task-hook, release, cask, relaunch, helper scripts; runs every stage, under temp homes
scripts/test.sh mac                   # every stage except the three Linux-portable ones: what the hosted macOS jobs run between them
scripts/test.sh scripts               # `mac` without the Swift tests: the second hosted macOS job (on some PRs with --skip-runner-tests; on app-only PRs it runs no stage)
scripts/test.sh portable              # only check-banned, ci-workflows and ci-changes (no Swift): what "Static checks" runs
scripts/test.sh unit                  # the Swift tests only, in the same two processes
scripts/test.sh unit --filter <Name>  # a focused Swift run, one process (still adds the CLT flags)
scripts/gate.sh [--runs 2]            # local check with a fresh zero-warning release build, full tests under temp homes and a snapshot render
scripts/gate.sh --post-status         # post local-gate for the tested HEAD while live protection requires it
swift build -c release                # must finish with zero warnings (CI fails on any `warning:`)
```

## Toolchain traps

- **Plain `swift test` runs 0 tests here.** With only the Command Line Tools it builds and passes
  while running nothing. Use `scripts/test.sh`, which fails when the Swift run reports no "Test run with
  N tests" line or fewer tests than its floor.
- **zsh: never name a variable `path`** (or `fpath`, `cdpath`, `manpath`). zsh ties `path` to `PATH`,
  so `path=...` wipes `PATH` and every later command fails with "command not found". Write scripts in
  bash (`#!/usr/bin/env bash`, `set -euo pipefail`), as `scripts/` already does.
- **Process limit.** Many parallel builds and test runs exhaust the per-user process limit
  ("fork failed: resource temporarily unavailable"), and that breaks every session on the Mac. Run
  at most two `scripts/test.sh` or release builds at once across all sessions. `scripts/test.sh`
  (every mode but `portable`) and `scripts/gate.sh` wait for one of those two slots by themselves
  (`scripts/build-slot.py`), so write no lock or wait loop of your own; a waiting run names who holds
  them. A direct `swift build` does not queue and still counts. Give builders focused runs; one
  session runs the full gate. If a shell says "fork failed", wait 30 s and retry.
- **The first build in a fresh worktree or build path downloads Sparkle's binary** (about 10 MB, from
  GitHub). A session with no network cannot do it, so build in a worktree that has `.build` or hand it on.
- **Sandboxed sessions** (Codex sets `CODEX_SANDBOX`). Set `BELLHOP_SWIFTPM_FLAGS=--disable-sandbox`;
  `scripts/test.sh` and `scripts/gate.sh` pass it to SwiftPM. A sandbox may still be unable to bind
  the hook test's Unix socket, reach DNS or `gh`, remove worktrees (EPERM) or launch the app bundle
  (exit 134). The boxed test scripts cannot start their sandbox inside another one, so they fail there.
  Do not retry those with escalation. Partial runs are not a pass: report what you could
  not run in the item, and hand the gate, the push or the cleanup to a session that can do it.

## Safety (hard rules, no exceptions without the owner)

- **Run Bellhop only as `--snapshot <dir>`.** Any other launch starts a second island next to the
  owner's, `--help` included. `scripts/install-main.sh` (it relaunches the app) runs only on the
  owner's Mac after a merge. `scripts/demo.sh` drives the real app, so leave it to the owner.
  Script tests use fakes and never run the real install, relaunch or app.
- **Tests never touch the real `~/.claude`, `~/.codex`, `~/.gemini` or `~/Library/Application Support/Bellhop`.**
  Use temp homes through `BELLHOP_HOME` and `CODEX_HOME`. Setting `HOME` is not enough, because
  `homeDirectoryForCurrentUser` ignores it. `scripts/test.sh` also sets temp homes for its stages, as a backstop.
- **Code that signals processes only runs where the signal cannot leave.** Every `scripts/test-*.sh`
  sources `scripts/signal-box.bash` first, which runs it where the macOS kernel refuses a signal to any
  process outside the run. `test-hook.sh` and `test-worktree.sh` start sandboxes of their own and are the
  two exceptions. So is `test-task-hook.py`, which is not a shell script and signals only the child it
  forked. Anything else that runs a signalling script while changing it, an experiment, a fuzzer
  or a copy included, runs under the same rules. A script signals only whole numbers above 1, and filters
  a captured list where it signals it: bash 3.2 keeps a write that failed and flushes it into a later
  `$(...)`. (An edited hang guard read the `1` of its own message as launchd and signalled every process
  on the Mac.)
- **Credentials:** never read `~/.codex/auth.json`, another app's Keychain items or OAuth tokens.
  Bellhop reads only the Keychain items it created (the relay pairing, the Smart Titles API key).
  With that key it calls only `POST /v1/messages` and `GET /v1/models`, and only while the Claude API
  source is on. The On-Device source uses Apple's on-device model through the FoundationModels
  framework: no key, no network, and titles only. Never access Claude Code's login, an `ant` profile
  or any other credential, and never make direct calls to usage or OAuth endpoints. By default, usage
  readings come from files the harnesses write locally and from the status-line payloads
  Claude Code and Antigravity CLI pipe to Bellhop's own `statusline` and `agy-statusline` commands (the hook
  keeps only the quota windows). The separate, default-off Claude Code estimated-cost switch allows
  the status line to send only its session ID and `cost.total_cost_usd` for the Mac's live row.
  Bellhop keeps those readings in memory only, forwards none to the phone, and persists only the
  opt-in marker. Status-line readings exclude account identifiers, model and path.
  The default-off **Refresh usage while idle** switch authorizes only read-only quota checks through
  the installed CLI for each enabled provider. Use `account/rateLimits/read` through
  `bellhop-hook codex-usage`, `agy usage --json` on supported versions, or Claude Code’s fixed
  `/usage` command on supported versions with tools and session persistence disabled. The CLI handles
  its own sign-in. Background quota windows and observation times stay in memory on the Mac. Tests
  use fakes and temporary homes for these commands. Login, OAuth, prompts, interactive sessions,
  and unrelated usage or billing requests are outside this authorization.
  The separate, default-off **Show plans and credits** switch may keep Codex's reported plan and
  credit balance from that same idle quota response, and Antigravity's reported plan from its
  enabled status line. Display those details only in Usage while fresh and unambiguous. This switch
  authorizes no additional requests, account identifiers, raw payload retention or price estimates.
  Persist only the opt-in marker. Details stay in memory on the Mac, never enter caches or logs,
  never go to the phone, and clear when consent or the corresponding provider switch is revoked.
  Bellhop may ask Codex's own app-server for the model list (`model/list`) through `bellhop-hook codex-models`.
  Through `bellhop-hook harness-config read` it may also ask for `config/read`, `permissionProfile/list`
  and `configRequirements/read`, and for `model/list` only while the Agents page is open. The hook
  keeps only the keys named in `HarnessCatalog` and the four requirement allow-lists; the rest of a
  reply (MCP `env`, headers, instructions, provider definitions) is never printed, logged or passed
  to the app.
  Through `bellhop-hook harness-config write` it may also call `config/batchWrite` for ordinary
  keys the catalog names, always with `expectedVersion` and never a `filePath`.
- **No permission-skipping flags**, ever, in code or in commands Bellhop builds:
  `--dangerously-skip-permissions`, `--permission-mode`, `--dangerously-bypass-approvals-and-sandbox`, `-a never`.
- **Environment through an allowlist.** Read named keys only (for example `PATH`, `BELLHOP_HOME`,
  `CODEX_HOME`). Never log or persist the environment. A child that inherits it needs a comment saying why.
- **Phone approval is opt-in and never auto-allows.** It is off by default. Anything other than a
  verified, signed `allow` produces no decision, and shell commands are never approvable remotely.
- **Local approval is opt-in and never auto-allows.** Allow and Deny in the island are off by default,
  per agent. Bellhop sends `allow` to a hook only for a click on Allow, an accessibility press of it, or
  Command-Return after the pointer, keyboard focus or VoiceOver focus has moved to the card inside the
  island, and only in an island the user opened by a click or the hot key, for a request whose tool,
  working directory and whole request as rendered have been on screen and unmoved for a second. That
  move must be the user's own and made since the island was last opened: opening the island, the island
  moving under a still pointer, and VoiceOver focus that Bellhop placed are not moves. The decision is
  bound to the request id the card was armed for. Only allowlisted characters are drawn as themselves;
  the rest are written as escapes, and a request that cannot be rendered whole inside its box can be
  denied, never allowed. No global shortcut, plain Return, hover, peek, timer, rule, default or
  remembered answer ever decides. Bellhop sends only the bare `allow` or `deny`: never `updatedInput`,
  `updatedPermissions` or `interrupt`. Every other end produces no decision and leaves the request with
  the agent's own prompt. Shell commands are approvable here because the person is at the Mac; they stay
  unapprovable from the phone. Do not weaken any of this without the owner's say-so.
- **Owner config is the owner's.** Don't edit `~/.codex/config.toml`, `~/.codex/hooks.json`,
  `~/.claude/settings.json`, `~/.gemini/config/hooks.json` or `~/.gemini/antigravity-cli/settings.json`, and
  don't run `bellhop-hook install`/`codex-install`/`agy-install`/`agy-statusline-install` against real
  homes, without asking.
- **Bellhop stops a session's process only on an explicit click, and only an idle one.** After a
  settings write, the Agents page's Restart may send SIGTERM, once, to the one process of a Claude Code
  session or of a Codex TUI, wait for it to exit, then resume the session in a new Terminal window.
  Stopping a session never sends SIGKILL, SIGINT or SIGHUP, never signals a process group, never
  escalates and never touches a Codex app-server or daemon. (Bellhop's own child processes, such as the
  Smart Titles command, are stopped by older, pinned code that does escalate; that is not this rule.)
  A process is signalled only after it is verified, and the proof differs by agent. Claude: the pid and
  start time the hook recorded, the agent's own interactive program (by its resolved executable path, not
  a helper or print run), and the session's terminal. Codex: a TUI that holds that thread's rollout open right now (argv and the store's
  pin prove nothing, because they stay when a TUI moves to another thread) and no other thread's, that is
  not another row's or moved on, with every Codex TUI readable, and that is the row's pin when it has one
  and its pid and terminal when the row is bound to its TUI. The rollout is checked again at the signal.
  Codex Restart is therefore available only while Bellhop can prove the thread, which may be rare; wrong
  process kills are worse than a disabled button. Pid 0, 1,
  a negative pid and Bellhop itself are never signalled, the process is looked at again just before the
  signal, and the store is asked once more, in the same turn, whether it is still the session's. It
  refuses unless the session is idle (not working, not waiting on an approval or a question, no
  subagents or background commands) when clicked and again just before the signal. A click or an
  accessibility press confirms it, never a key, and nothing restarts on its own. A process that does not
  exit is reported and left alone. The signal is sent in `SessionStop.swift` only. `scripts/check-banned.sh`
  is a tripwire, not a proof: across `Sources/` it fails on any new signalling spelling it recognises
  (the pinned existing uses aside), and in `SessionStop.swift` on anything but the one pinned call and
  its guard. Tests use the fake `SessionStopIO` and never signal a real process.
- **The Agents page writes harness settings only at the user's click.** It may change the settings
  that have a `write` in `HarnessCatalog` (`Sources/BellhopSupport/HarnessSetting.swift`) and that
  `HarnessWriteGuard.allowed` lists, and nothing else: Claude Code through the guarded patch of
  `~/.claude/settings.json` (named keys only, the original and a backup kept, refused when the
  file is unparsable or has changed), Codex through its own `config/batchWrite` with
  `expectedVersion` and never a `filePath`. Every write is a click or key in the open island,
  confirmed in the row. A change the catalog marks as loosening is confirmed only by a pointer click
  or an accessibility press (VoiceOver, Full Keyboard Access), never Return, Space or another key.
  Bellhop keeps no copy of a harness setting. It never writes a no-prompt
  mode (Claude `bypassPermissions` or `dontAsk`; Codex `approval_policy` `never`, or
  `default_permissions` at full access), never `approval_policy` `untrusted`, never Codex
  `sandbox_mode` with any value, and never a hook, a provider, a credential, an MCP launch field,
  `~/.claude.json`, or an `env` member other than the one the catalog names. Every write goes
  through `HarnessWriteGuard`, whose second check is an allowlist. A new writable setting is a
  catalog entry, an allowlist entry and tests; a permission setting also needs a security review.
- **No certificates in the System keychain.** Local signing uses its own keychain
  (`scripts/make-signing-identity.sh`). Installing or trusting any certificate needs the owner's approval.
- **Releases are the owner's.** Never run `scripts/release.sh` for real, publish a GitHub release or
  push the Homebrew tap without the owner. Signing identities, team IDs and notary profiles come
  from the environment at release time and are never written down.
- **No secrets in the repo**, its logs, PR text or the queue. If you find one, stop and say so.
- **No third-party logos.** Committed renders use the fallback glyphs. Never commit a
  `--local-icons` render or a vendor icon file.

## Tests

- Every behaviour change ships with tests for the positive and the negative case. A fix gets a
  test that fails without it, so prove it by reverting the fix.
- Never call the live on-device model in a test: inject the `OnDeviceModel` fake.
- No wall-clock deadlines in tests. Wait on the state change, or inject a clock or a seam. Fixed
  3–4 s waits passed alone and failed under the full parallel run.
- A test that blocks a thread (a semaphore or condition wait, `waitUntilExit`, `readToEnd`, `poll(-1)`,
  `accept`, `DispatchQueue.sync`, `Thread.sleep`) lists its suite in `scripts/blocking-test-suites.txt`.
  `scripts/test.sh` runs those suites in their own `swift test` process, one test at a time, so they
  cannot starve the thread pool the other ~6,000 tests run on; `BlockingTestRulesTests` fails until the
  file lists every suite in a test source that blocks (a nested suite through its outermost type), and every listed name exists and still blocks.
- Test fixtures use the real command syntax. A fixture that accepted the wrong `lipo` argument
  order let a release script that could never run ship green.
- Codex fixtures live in `Tests/BellhopTests/Codex*Tests.swift` and the fake `codex` in
  `scripts/test-hook.sh`; extend those rather than building new ones.
- A new script gets a `scripts/test-<name>.sh` wired into `scripts/test.sh`, using fakes or a
  throwaway repo in a temp dir.

## Design

- Apple-native: the island defaults to opaque black in Classic, with full state colours. Focus also
  uses opaque black, with quiet routine marks. Menus follow System Settings and settings live inside
  the island (no separate windows or NSMenu pages).
- Keep the camera region black. Fall back to opaque black under Increase Contrast or if rendering
  fails, and preserve the saved palette. Reset selects Classic.
- **Keep colour scoped.** Opt-in island backdrops and palette samples may use decorative colour.
  Reserve status colours for state dots, short state labels on gradient session rows, the associated
  collapsed count and the amber decision bell.
  Keep the existing colours of provider icons and settings
  root tiles. All other text and fills are `Theme` greys. No tile may use a state-dot hue.
- **Render and look.** For any UI change, render locally and open the new and affected PNGs
  before saying it works (the `bellhop-snapshots` skill). For PR grading, render from the pinned
  PR head. Include long-title and real notch fixtures.
- **Keep `docs/screens/` in step.** Every shot in `Snapshot.swift` has a committed PNG. Re-render
  after any UI change and every merge from `main`. Commit changed shots and remove intentionally
  retired shots in the same UI PR.
- **Comments explain a non-obvious why.** No plan, finding, review or PR IDs and no history ("used
  to", "now", "after the fix") in comments: they go stale, and the git log already holds history.

## Git and PRs

- **This repo overrides the global "never commit or push" rule.** Agents commit with
  `git commit -S --signoff`, push their own branches and open **draft** PRs (`gh pr create --draft`).
  Commits must be signed (`main` rejects unsigned ones; the sign-off is the DCO). A session that
  cannot sign, push or reach `gh` hands the commit, push or PR to a host session.
- Branch from a fresh `origin/main` (`git fetch origin` first). Sync with `main` by merge, never by rebase.
  Never add `Co-Authored-By`, "Generated with" or any AI attribution to commits, PRs or files.
  Conventional commits: `fix(scope): …`, under 72 characters.
- **`main` is branch-protected.** A PR and signed commits are required, every conversation must be
  resolved, and a maintainer reviews every PR (`.github/CODEOWNERS` names @HMetcalfeW). Follow live
  branch protection for the required contexts. Admins have no bypass. Never use `gh pr merge --admin`.
- **Hosted checks.** Both `Swift and hook tests` and `Static checks` must succeed on the current PR
  revision. Keep both job names. Missing, pending, skipped, neutral, cancelled or failed jobs block
  the grade, except the docs-only skip below. See [MAINTAINERS.md](MAINTAINERS.md) for the owner's cutover and rollback procedure.
- **Docs-only exception.** When the `Which checks apply` job reports a docs-only change,
  `Swift and hook tests` is skipped by design and GitHub reports the skipped job as a success. That
  skip counts as a pass for the grade and for the merge. `Static checks` must still succeed, and every
  other missing, pending, skipped, neutral, cancelled or failed job still blocks. Only an explicit
  allowlist of documentation paths counts as docs (`scripts/ci-changes.sh`); `README.md`, `AGENTS.md`,
  `docs/screens/`, anything under `.github/` and every other path count as code, and a decision that
  fails or is empty runs the suite.
- **While protection requires `local-gate`**, also run `scripts/gate.sh --post-status` in the grading
  session's own clean checkout of the exact head. The script refuses a dirty tree, posts `failure`
  naming the failing step and withholds `success` if HEAD moves or the tree gets dirty. Never post
  by hand or use test seams for a real post. A new head needs a fresh run. After the owner switches
  protection to the hosted checks, the full local gate is optional.
- **Up to date means a merge.** The host's merge watcher runs `gh pr update-branch` (a merge), never
  a rebase. The graded head must include the latest `origin/main` before marking ready and again
  before merging. Resolve review conversations before merge.
- **Once the bot account opens agent PRs, code-owner approval is enforced** and the host merges only
  after @HMetcalfeW approves; until then the grade-and-merge flow below applies. Agents never approve
  or dismiss reviews.
- **"Ready for review" means safe to merge.** Only `gh pr ready <n>` after the PR passes the grade,
  and never merge a draft. Earlier PRs merged mid-review, and one shipped a release script that
  could not release.
- **The grade** (the `bellhop-grade-pr` skill) requires both successful hosted jobs, including a
  warning-free release build and every test stage the change needs (`scripts/ci-changes.sh` decides),
  any live `local-gate` requirement, an independent review with no open finding, low ones included, and visual inspection for UI changes. A
  finding goes to the owner, once and with a recommendation, only when its fix would widen the PR's
  scope or the reviewer calls it a limit of a heuristic check, and it stays open until the review
  comment records the owner's decision. The review gives a score out of 100 for the complete diff. Run the
  full macOS suite twice for changes that touch timing. A reviewer is never the agent that wrote the code.
- Agents merge here, under the merging rule and definition of done in the user-level `playbook` skill. The
  merges that rule leaves to the owner stay with the owner. A host Claude session squash-merges a graded,
  ready PR once the checks required by live branch protection pass, pinned to the graded head
  (`--match-head-commit`). Codex sessions hand merges to a host session. Post reviews as PR comments that
  start with the reviewer's tool and role, because `gh` comments show the owner's account, and link the
  review from the queue item.
- **Releases:** the steps are in `CONTRIBUTING.md` ("Releasing (maintainers)"); the owner runs them.
- **The everyday app is the source build in `~/Applications`**, installed after each merge that
  changes `Sources/`, `Resources/` or `Package.swift` by running `scripts/install-main.sh` on the
  owner's Mac. The Homebrew cask copy is not used on the dev Mac. Never install from a feature worktree.
- Fold related fixes into the open PR, not follow-up PRs. **A merged branch is closed**: never push
  to it again, because a push recreates it. Before pushing, check `gh pr list --head <branch>
  --state merged`; follow-ups start a new branch from `origin/main`. Before deleting a remote branch,
  run `gh pr list --base <branch>`, because deleting a base closes the PRs stacked on it.

## Skills

Repo skills live in `.agents/skills/<name>/` (Codex reads that path; `.claude/skills/<name>` links
to it for Claude Code). Use them instead of improvising the steps:

- `bellhop-grade-pr`: grade a PR, merge main into it, mark it ready, merge (after the owner's approval once the bot account is in place), install.
- `bellhop-snapshots`: render the UI, open the changed images, keep `docs/screens` in step.
- `bellhop-workstream`: Bellhop's states and close-out for queue items, and worktrees.

They hold only Bellhop specifics; the owner's user-level `implement`, `review` and `playbook` skills still apply.

## Coordination: the workstream queue

The queue is `.workstreams/` in the **main checkout**. It is git-excluded, so linked worktrees do
not contain it. The queue and the `ws` command that manages it are the owner's local setup:
neither is in this repo, and outside contributors do not need them. Agents on the owner's Mac
reach the queue from any worktree through `ws`, which finds the main checkout itself.

- Read `$(ws where)/README.md`, then run `ws ready` and `ws list`, before starting or resuming
  work. The README sets out the protocol, states and item template; the user-level `workstream`
  skill and the `bellhop-workstream` skill cover the commands and Bellhop's states.
- Change the queue only through `ws`: `ws claim <id> --as <name>` before any work, `ws state <id>
  <state>` at each stage (`building`, `review`, `ci`, `merged`, `installed`), `ws handover` when you
  pass work on, `ws release` when you stop. Events that are not states, such as "PR opened" or
  "graded", go in with `ws log <id> "<text>"` or a `-m` message. `ws` is the only writer and
  generates the board, so a hand edit of the board table, `claims/` or an item's front matter is
  overwritten or flagged as inconsistent.
- **Hand over, don't hold.** When you pass work to another tool, run `ws handover` so the claim
  and the item's owner move in the same step. Release claims as soon as you stop. A stale claim
  blocked a Codex session for an hour. `ws takeover` works only on a stale claim, or with
  `--force --reason` when you can say why the owner's claim is dead.
- **The session that merges and installs must hold the claim**, because only the holder can set
  `installed` (exit 3 otherwise). When the author hands a PR over to be graded, it runs
  `ws handover <id> --to <grader> -m "<PR link>"` in the same step. If it did not, the host runs
  `ws takeover <id>` (stale claim) or `ws takeover <id> --force --reason "merged and installed
  <sha>"` (live claim, owner confirms the merge); the `bellhop-workstream` skill has the commands.
- Facts private to the owner's machine (absolute paths, account names, CI logs) go in the queue, never in committed files.

## Worktrees

- One worktree per item, beside the main checkout: `scripts/worktree.sh new <item> <type>/<slug>`
  (a fresh `origin/main`, in `<main checkout>-worktrees/<item>`).
- A role checkout (scout, check, review, grade, design) only exists when that role must build or
  run something: `scripts/worktree.sh role <item> <role>` makes `<item>-<role>` with the staged
  diff. List it in the item. Read-only roles read the item's worktree or `git show`/`git diff`.
- **Clean up after merge and install, including every `<item>-*` role checkout:**
  `scripts/worktree.sh clean <name>...` is a dry run, `--apply` removes. It skips a tree with a
  process running in it, untracked files or work not on `origin/main`, and a dirty tree needs
  `--save-dirty` (it saves a patch first). Never delete a worktree by hand. (One day left 48
  worktrees, about 30 of them detached role checkouts.)
- `install-main` is the shared install checkout that `scripts/install-main.sh` moves to
  `origin/main`. Never remove it. `git worktree list | grep detached` should show only it and role checkouts in use.
