---
name: bellhop-grade-pr
description: Grade a Bellhop pull request and land it after hosted checks, independent review and UI inspection. Covers draft to ready, squash-merge and install. Use when asked to grade, re-check, review, merge or land a Bellhop PR (any author), or when a PR branch conflicts with or falls behind main.
---

# Grade and land a Bellhop PR

AGENTS.md and the user-level `review` skill (Claude `/review`, Codex `$review`) still apply. This
skill adds the Bellhop order of gates. A PR merges only when every gate passed **on the same head
SHA**. If anyone pushes, start again at step 1.

| Gate | Pass |
|---|---|
| Merges cleanly with main | `git merge-tree --write-tree origin/main "$head"` exits 0 |
| Hosted checks | `Swift and hook tests` and `Static checks` both conclude `success` for this PR and `$head`; for a docs-only change `Swift and hook tests` is skipped by design (see below) |
| `local-gate` while required | `scripts/gate.sh --post-status` succeeds and posts the status on `$head` |
| Independent review | no finding open, low ones included, and a score on `$head` that meets the shared merge conditions (step 6) |
| UI renders inspected for UI changes | use the `bellhop-snapshots` skill to render from `$head` locally and view every new and affected image |

Follow live branch protection during cutover or rollback. See [MAINTAINERS.md](../../../MAINTAINERS.md)
for the owner's procedure. The session that merges verifies the independent review has no open
finding, low ones included, every conversation is resolved and any required maintainer approval is
present.

Docs-only exception: when the `Which checks apply` job reports a docs-only change, `Swift and hook
tests` is skipped by design, GitHub reports the skipped job as a success, and that skip counts as a
pass for the grade and the merge. `Static checks` must still succeed, and every other missing,
pending, skipped, neutral, cancelled or failed job still blocks. Only the doc paths on the allowlist in
`scripts/ci-changes.sh` count as docs; everything else, `.github/` included, is code.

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
copies the item's own HEAD instead, so use it only when that HEAD is `$head`). Keep it clean and at
`$head`, and remove it with `scripts/worktree.sh clean <item>-grade --apply` when the grade is posted.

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

List the current PR checks, then follow each of the two hosted job links to its Actions run.

```sh
gh pr checks "$n" --json name,workflow,event,state,link
gh run view "$run_id" --json headSha,event,workflowName,attempt,jobs
```

Check `headSha` against `$head` and confirm the `pull_request` event for this PR. Require the
`Swift and hook tests` job in `macOS tests` and the `Static checks` job in `Lint` to each report
`SUCCESS` (`success` in the Actions run). The job ID in each link must match the job in the run.
Missing, pending, skipped, neutral, cancelled and failed jobs block the grade, except the docs-only
skip of `Swift and hook tests` above (the `Which checks apply` job reports it and `Static checks`
still succeeds). For UI changes,
use the `bellhop-snapshots` skill to render and inspect PNGs from the pinned checkout in step 2.
Reuse renders from a successful local gate in that checkout when available. For timing-sensitive
changes, use `--runs 2` when the local gate is required. After cutover, get a second successful
macOS run attempt on the same head for these changes.

The `Re-run on runner loss` workflow retries jobs that could not acquire a runner up to three
attempts. Wait for a successful job. For test failures, inspect the corresponding logs with
`gh run view <run id> --log-failed`. Fix the failure on the PR. If it also fails on `main`, record it
and queue the fix. Keep the grade pending until the required checks pass.

### While live branch protection requires `local-gate`

```sh
scripts/gate.sh --post-status --out "<scratch>/gate-$n-$(git rev-parse --short HEAD)"     # add --runs 2 when the PR touches timing-sensitive tests
```

Run it in the checkout from step 2 while the independent review runs. Use a fresh `--out` for every
run, including retries, or omit it to get a temporary directory. A cached release build can hide
warnings. The script posts `success` on `$head` when the gate passes and `failure` naming any failing
step. It refuses a dirty tree and withholds `success` if HEAD moves or the tree gets dirty. If posting
fails, fix the cause and rerun in a fresh directory. Never post by hand. After cutover, local
verification with `scripts/gate.sh` is optional.

## 5. Review

Dispatch the review to a fresh agent of the review tier while the gate runs, with `gh pr diff "$n"`,
the plan named in the item, and AGENTS.md. Ask for a score out of 100 for the complete PR diff. Never
give it the author's summary, the pass mark or an earlier score. Add these Bellhop checks to the brief:

- No reads of `~/.codex/auth.json`, Keychain items other than Bellhop's own, OAuth tokens or usage
  endpoints. Tests use temp homes (`BELLHOP_HOME`, `CODEX_HOME`), never the real ones.
- Relay and pairing code keeps the wire contract in `docs/remote/PROTOCOL.md`.
- `bellhop-hook` never prints and always exits 0. Hook installers stay reversible.
- UI follows the Design section of AGENTS.md; new shots have committed PNGs in `docs/screens`.

Post it with `gh pr comment "$n" --body-file <review.md>`. The first line is
`Review (<session>) of <short head> — <status>`. Below it put the score and its scale, the reviewer
and the full head SHA. Use **Changes requested** for any open finding, low ones included (see step
6), or failed checks that need code changes. These required fixes take precedence over pending
checks. Use **Checks pending** when grading requirements are outstanding and no required fixes
remain. Use **Review complete** once all grading requirements pass on that head and no required
fixes remain. Name any required fixes or pending prerequisites in the comment.
Comments show under the account owner's name, so also put the comment URL in the item's Next step
with `ws next <id> "<status>: <comment URL>"`. Only the claim's holder can change the Next step or the
state, so if the author has not handed the item to you (`ws handover`, step 8), record it with
`ws log <id> "<status>: <comment URL>"` instead.

When pending checks finish on the same head, edit only a review your own session posted. Use the
recorded review's comment ID to verify its session, head and current text first. Never select the
account's last comment. If another session posted it, or the edit cannot be verified, post an update
linking to the recorded review and record the new URL in the workstream. For a verified edit, update
the workstream entry with the new status. For a new head, start at step 1 and grade that revision.

## 6. Fixes

Every open finding blocks, low ones included, and its fix goes into the same PR. A finding goes to
the owner, once and with a recommendation, only when its fix would widen the PR's scope or the
reviewer calls it a limit of a heuristic check. It stays open, and blocks, until the owner decides.
The decision closes it once the review comment records it: leave it as it is, or fix it separately,
with the queue item named.

After the fix push, go back to step 1 for the new head's checks and visual evidence. The definition
of done in the user-level `playbook` skill says when a check of the fix diff is enough and when the
complete PR is scored again. Bellhop sets no pass mark of its own: use the default in section 6 of
the user-level `implement` skill, and keep it out of the reviewer's brief.

## 7. Ready, merge, verify

Before marking the PR ready or merging, verify the head is still `$head`, every grade requirement
passed and every live required check passed. Follow the owner approval and host merge rules in
AGENTS.md. Fetch `main` and confirm it is an ancestor of `$head` immediately before each action.
If the fetch fails, stop. If `main` is ahead or has diverged, stop, merge `main` into the branch
and re-grade the new head from step 1.

```sh
gh pr view "$n" --json headRefOid --jq .headRefOid
gh pr checks "$n" --required
git fetch origin main && git merge-base --is-ancestor origin/main "$head" && gh pr ready "$n"
git fetch origin main && git merge-base --is-ancestor origin/main "$head" &&
  gh pr merge "$n" --squash --match-head-commit "$head"
git fetch origin main
git diff --stat "$head" origin/main     # empty when the branch held main's tip; else compare the PR diff
```

If `gh pr merge` says the branch is behind `main`, go back to step 3. Merging `main` makes a new
head that needs its own checks and visual evidence.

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

Grade what you can from fetched refs, hosted checks and local renders. Record incomplete
steps under COULD NOT RUN. Hand blocked checks, commits, pushes, `gh pr ready` and the merge to a
host session. Include `scripts/gate.sh --post-status` in that handoff while live protection requires
it. If you hold the claim, set the item to `review` and name who will merge
(`ws state <id> review -m "<who merges>"`); otherwise say so with `ws log`.
