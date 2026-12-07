---
name: bellhop-workstream
description: Pick up, claim, hand over or close a Bellhop workstream in the local .workstreams/ queue, and create or clean up its git worktrees. Use at the start of any Bellhop task, when handing a PR, review or fix to another session (Claude or Codex), after a merge or install, and when asked to tidy the board, claims or worktrees.
---

# Bellhop workstreams and worktrees

The queue is `.workstreams/` in the **main checkout**. It is local and never committed. Linked
worktrees do not have it, so always reach it through `$Q`:

```sh
Q="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/.workstreams"
python3 -I "$(git rev-parse --show-toplevel)/.agents/skills/bellhop-workstream/scripts/queue-check.py" "$Q"
```

`$Q/README.md` is the protocol and wins over this skill. Run `queue-check.py` before you pick an
item and again after every state change. It must print `Queue consistent`.

## Claim

```sh
id=<item id>; me="<session name> (claude|codex)"
mkdir "$Q/claims/$id" || echo "taken: pick another item"
printf '%s | %s\n' "$me" "$(date '+%Y-%m-%d %H:%M %Z')" > "$Q/claims/$id/owner.txt"
```

Then make one edit in each place:
- In `items/<id>.md`, set `state:`, `owner:`, `updated:` and add the log line
  `- <YYYY-MM-DD HH:MM> <me>: claimed`.
- Update the item's row in `BOARD.md`. Rows stay inside the one table, and notes go below it.

## Every state change

`claimed → building → review → fixing → ci → merged → installed → done`. Each change gets one
log line, an `updated:` stamp, a matching board row, and a Next step that a stranger could act on.
Put links (PR, review comment, artifact) in the Next step. Artifacts go in `$Q/artifacts/<id>/`.

## Hand over (a review back to the author, a fix to another tool)

A leftover claim blocks the other session. Hand over everything in one step:

1. Rewrite `owner.txt` as `<new owner> | handed over by <me> at <time>`.
2. Set `owner:` in the item and in the board row.
3. Add a log line that says what the new owner must do and links the review.
4. Tell the user which session now owns the item.

## Worktrees

```sh
scripts/worktree.sh new <short> <type>/<slug>    # one per item, off a fresh origin/main
scripts/worktree.sh role <short> review          # detached copy plus staged diff, for one role
scripts/worktree.sh list                         # dirty, ACTIVE (a process is in it), landed on main
scripts/worktree.sh clean <name>... [--save-dirty]   # dry run; add --apply to remove
```

- Record the worktree path in the item's `worktree:` field.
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

After `installed` (`scripts/install-main.sh`, host only; it installs the source build into
`~/Applications` and appends to `$Q/installed.log`):

1. Clean the item's worktrees.
2. Delete `$Q/claims/<id>/`.
3. Set `state: installed` or `done` with the installed SHA.
4. After one day, move the item to `archive/` and drop its board row.

To release an item without finishing it, delete the claim, set `state: queued`, and log why.
