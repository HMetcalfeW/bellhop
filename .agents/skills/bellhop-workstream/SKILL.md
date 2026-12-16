---
name: bellhop-workstream
description: Bellhop specifics for the local workstream queue and for git worktrees. Use at the start of any Bellhop task, when handing a PR, review or fix to another session (Claude or Codex), after a merge or install, and when creating, closing out or cleaning up an item's worktrees. The queue commands themselves are in the user-level workstream skill.
---

# Bellhop workstreams and worktrees

The queue is `.workstreams/` in the **main checkout**. It is local and never committed, and the
queue and the `ws` command that manages it are the owner's setup: neither is in this repo, and
outside contributors do not need them. Linked worktrees do not have the folder, but `ws` finds it
from any of them. The user-level `workstream` skill has every command (`ws claim`, `ws state`,
`ws handover`, `ws release`, `ws takeover`); this skill adds only what is specific to Bellhop.
`$(ws where)/README.md` is the protocol and wins over this skill. Change the queue only through
`ws`, and run `ws check` after a state change if anything looks off.

## States here

`claimed → building → review → fixing → ci → merged → installed → done`, set with
`ws state <id> <state>`. Each change gets a log line and a Next step that a stranger could act on:
put links (PR, review comment, artifact) in it. Artifacts go in `$(ws where)/artifacts/<id>/`.

- `merged` keeps the claim. The PR is in `main`, but the session that holds the item stays on it
  until a host session runs `scripts/install-main.sh` on the owner's Mac.
- `ws state <id> installed -m <sha>` records the installed SHA and releases the claim.
- To pass a review back to the author or a fix to another tool, use `ws handover <id> --to <name>`
  with a `--next` that says what the new owner must do and links the review. Then tell the user
  which session now owns the item. A leftover claim blocks the other session.

## Worktrees

```sh
scripts/worktree.sh new <short> <type>/<slug>    # one per item, off a fresh origin/main
scripts/worktree.sh role <short> review          # detached copy plus staged diff, for one role
scripts/worktree.sh list                         # dirty, ACTIVE (a process is in it), landed on main
scripts/worktree.sh clean <name>... [--save-dirty]   # dry run; add --apply to remove
```

- Record the worktree path in the item with `ws set <id> worktree=<path>`.
- Role checkouts (scout, check, review, grade) are short-lived. Clean each one when its role
  returns, not when the item closes.
- `clean` refuses in these cases: the main checkout, the `install-main` worktree, a locked
  worktree, a process running inside it, untracked files, or a HEAD whose content is not on
  origin/main.
- `--save-dirty` saves local changes as a patch in `_removed-patches/` and says whether they are
  already on main.
- Local branches are kept. Before deleting a remote branch, run `gh pr list --base <branch>`.
- In a Codex sandbox, `--apply` is denied (EPERM). Run the dry run, then put the exact `--apply`
  command in the item's Next step for a host session. Do not retry with escalation.

## Close

After `merged`, a host session installs (`scripts/install-main.sh`, host only; it installs the
source build into `~/Applications` and appends to `$(ws where)/installed.log`):

1. Clean the item's worktrees.
2. Run `ws state <id> installed -m <sha>` (or `done` if nothing was installed). This releases the claim.
3. After one day, run `ws archive <id>`.

Only the claim's holder may change an item, and the host that grades, merges and installs is
usually not the builder that holds the claim, so step 2 fails with exit 3 unless the claim has
moved. Move it **before** the merge, not after:

```sh
# the author, when it hands the PR over to be graded (claim and owner move in one step)
ws handover <id> --to <grader> -m "<PR link>" --next "<what the grader does>"
# the grader, after merging and again after installing
ws state <id> merged -m "<squash sha>"
ws state <id> installed -m "<sha>"
```

If the author is gone and its claim is STALE, the host runs `ws takeover <id>` first. If the claim
is still LIVE but the owner confirms the work is merged, the host runs
`ws takeover <id> --force --reason "merged and installed <sha>"` (logged with the previous holder).
A session that only has to drop a dead claim, with no state change, runs
`ws release <id> --force --reason "<why>"`. Never edit the board, `claims/` or the item's front
matter by hand to get around the holder check.

To stop without finishing, run `ws release <id> -m "<why>"`; an active item goes back to `queued`.
