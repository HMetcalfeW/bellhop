---
name: bellhop-grade-pr
description: Grade a Bellhop pull request and land it - gates, independent review, rendered snapshots, draft to ready, squash-merge on green CI, install. Use when asked to grade, re-check, review, merge or land a Bellhop PR (any author), or when a PR branch conflicts with or falls behind main.
---

# Grade and land a Bellhop PR

AGENTS.md and the user-level `review` skill (Claude `/review`, Codex `$review`) still apply. This
skill adds the Bellhop order of gates. A PR merges only when every gate passed **on the same head
SHA**. If anyone pushes, start again at step 1.

| Gate | Pass |
|---|---|
| Merges cleanly with main | `git merge-tree --write-tree origin/main "$head"` exits 0 |
| `scripts/gate.sh` | exit 0: release build with 0 warnings, full `scripts/test.sh`, a snapshot render |
| Independent review | no high findings open |
| Renders inspected | `bellhop-snapshots` skill, every NEW and CHANGED image named |
| Hosted CI | `gh pr checks "$n" --watch --fail-fast` exits 0 for `$head`. `main` is branch-protected: the "Swift and hook tests" check is required for everyone, admins included |

## 1. Pin the head

```sh
n=<PR number>
gh pr view "$n" --json isDraft,headRefName,headRefOid,mergeable,files --jq '{isDraft,headRefName,headRefOid,mergeable,files:[.files[].path]}'
head=$(gh pr view "$n" --json headRefOid --jq .headRefOid)
git fetch origin main "pull/$n/head"
```

The PR must be a draft. If it is already ready and not yet graded, run `gh pr ready "$n" --undo`
and say why in the item log.

## 2. Grade in your own checkout

Never grade in the author's worktree. Check out the pinned head in a role worktree:
`git worktree add --detach <worktrees dir>/<item>-grade "$head"` (`scripts/worktree.sh role <item> grade`
copies the item's own HEAD instead, so use it only when that HEAD is `$head`). Remove the
checkout with `scripts/worktree.sh clean <item>-grade --apply` when the grade is posted.

## 3. Behind main or conflicting

If `merge-tree` reports conflicts, or main gained a change to a hot file since the branch point,
merge `origin/main` into the PR branch (merge, never rebase) before grading:

- Hot files: `IslandView.swift`, `IslandController.swift`, `Snapshot.swift`, `SettingsView.swift`,
  `Theme.swift`, `scripts/test.sh`. Check with
  `git diff --stat "$(git merge-base origin/main "$head")" origin/main`.
- `Snapshot.swift`: keep both sides' shots. `scripts/test.sh`: keep every suite line from both sides.
- A clean textual merge can still fail to compile (a `Theme` type change broke a merged branch
  once). The gate after the merge is mandatory.
- The branch belongs to the claim owner. To push to someone else's branch, first log it in the item
  ("pushing a merge of main; do not push until <time>").

## 4. Gates

```sh
scripts/gate.sh --out "<scratch>/gate-$n"     # add --runs 2 when the PR touches timing-sensitive tests
```

It ends with the NEW and STALE renders (by file name, against `docs/screens`). Inspect them, and
every image the change could affect, with the `bellhop-snapshots` skill.

A red test is fixed, never skipped or overridden. If it fails on main too, say so and queue it.

## 5. Review

Dispatch the review to a fresh agent of the review tier with `gh pr diff "$n"`, the plan named in
the item, and AGENTS.md. Never the author's summary. Add these Bellhop checks to the brief:

- No reads of `~/.codex/auth.json`, Keychain items other than Bellhop's own, OAuth tokens or usage
  endpoints. Tests use temp homes (`BELLHOP_HOME`, `CODEX_HOME`), never the real ones.
- Relay and pairing code holds the pairing contract in `docs/plans/bellhop-phone-relay.md`.
- `bellhop-hook` never prints and always exits 0. Hook installers stay reversible.
- UI follows `docs/plans/bellhop-apple-settings.md`; new shots have committed PNGs in `docs/screens`.

Post it: `gh pr comment "$n" --body-file <review.md>`. First line: `Review (<session>) of <short
head>: MERGE | MERGE AFTER FIXES | DO NOT MERGE`. Comments show under the account owner's name, so
also put the comment URL in the item's Next step: `ws next <id> "<verdict>: <comment URL>"`. Only the
claim's holder can change the Next step or the state, so if the author has not handed the item to
you (`ws handover`, step 8), record it with `ws log <id> "<verdict>: <comment URL>"` instead.

## 6. Fixes

High findings block. Related lows go into the same PR rather than a follow-up PR. Unrelated ones
become queue items. After the fix push, go back to step 1. A re-grade may cover only the fix diff
plus the gates.

## 7. Ready, merge, verify

```sh
gh pr checks "$n" --watch --fail-fast   # hosted check green on the exact head, then ready
gh pr ready "$n"
gh pr merge "$n" --squash --match-head-commit "$head"
git fetch origin main
git diff --stat "$head" origin/main     # empty when the branch held main's tip; else compare the PR diff
```

Red CI: `gh run view <run id> --log-failed | rg 'recorded an issue|Expectation failed|error:|FAIL'`.
Fix the cause on the branch; if main fails the same way, say so and queue it.
A job with zero steps and the annotation "The job was not acquired by Runner" is an infrastructure failure, not a code failure: the `Re-run on runner loss` workflow re-runs it automatically up to three attempts, so wait for the re-run instead of investigating.

Never `--admin` (GitHub has no bypass here anyway). Never merge a draft or a head you did not grade. Before deleting the branch run
`gh pr list --base <branch>`, because deleting it closes stacked PRs.

## 8. After the merge

- If `Sources/`, `Resources/` or `Package.swift` changed, run `scripts/install-main.sh` (host only).
- Record the merge with `ws state <id> merged -m "<squash sha>"`, and after installing run
  `ws state <id> installed -m "<sha>"`. `ws` regenerates the board, so never edit it. Both fail
  with exit 3 unless you hold the claim: the author should have run `ws handover <id> --to <you>`
  when it passed you the PR, and if it did not, use `ws takeover <id>` (stale claim) or
  `ws takeover <id> --force --reason "merged and installed <sha>"` (live claim, owner confirms).
  Then close the item out with the `bellhop-workstream` skill.

## In a sandboxed Codex session (`CODEX_SANDBOX` is set)

These are known to fail. Do not retry them with escalation:
- SwiftPM's nested sandbox: set `BELLHOP_SWIFTPM_FLAGS=--disable-sandbox`.
- Unix socket binds (the hook suite).
- DNS and `gh` (no auth).
- Removing worktrees (EPERM).
- Launching the signed app bundle (exit 134).

Grade what you can: steps 1 to 6 from fetched refs, with headless tests and renders. Record the rest
under COULD NOT RUN. Hand the host steps to a host session as one command, for example
`scripts/gate.sh --runs 2`. A sandbox cannot push or reach `gh`, so hand commits, pushes, `gh pr
ready` and the merge to a host session too. If you hold the claim, set the item to `review` and name
who will merge (`ws state <id> review -m "<who merges>"`); otherwise say so with `ws log`.
