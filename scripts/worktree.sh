#!/usr/bin/env bash
# Bellhop worktree lifecycle. Worktrees live in <main checkout>-worktrees/<name>
# (override with BELLHOP_WORKTREES).
#   scripts/worktree.sh new NAME BRANCH         new branch off a fresh origin/main
#   scripts/worktree.sh role NAME ROLE          detached copy of NAME's HEAD plus its staged diff, at NAME-ROLE
#   scripts/worktree.sh list                    every worktree: HEAD, branch, dirty, active session, landed on main
#   scripts/worktree.sh clean NAME... [--save-dirty] [--apply]
#                                               dry run unless --apply; see clean_one for the checks
# clean removes a worktree only when no process runs in it, it has no untracked files, its HEAD is on
# another branch or ref or its content is on origin/main, and local changes are first saved as a
# patch (--save-dirty). Anything else is skipped with the reason. The install worktree and the main checkout are never cleaned. Local
# branches are kept.
set -euo pipefail

main="$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)"
root="${BELLHOP_WORKTREES:-$main-worktrees}"
patches="$root/_removed-patches"
die() { echo "$*" >&2; exit 1; }

# Directories that some process is using as its working directory (agent sessions, shells, builds).
active_cwds() { lsof -nP -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'; }
is_active() { active_cwds | awk -v p="$1" '$0 == p || index($0, p "/") == 1 { f = 1 } END { exit !f }'; }

# landed_commit COMMIT: true when merging COMMIT into origin/main would change nothing
# (its content is on main, including through a squash merge).
landed_commit() {
  local tree
  tree="$(git -C "$main" merge-tree --write-tree origin/main "$1" 2>/dev/null | head -n 1)" || return 1
  [ "$tree" = "$(git -C "$main" rev-parse 'origin/main^{tree}')" ]
}
landed() { landed_commit "$(git -C "$1" rev-parse HEAD)"; }
# safe_head PATH: HEAD survives the removal when a local branch or remote-tracking ref contains it
# (a role checkout of an unmerged item) or its content is on origin/main. The branch the worktree
# has checked out does not count for itself: its unpushed commits are the work.
safe_head() {
  local own refs
  own="$(git -C "$1" symbolic-ref -q HEAD || true)"
  refs="$(git -C "$1" for-each-ref --contains HEAD --format='%(refname)' refs/heads refs/remotes)"
  ! grep -qvxF -e "$own" -e refs/remotes/origin/HEAD <<<"$refs" || return 0
  landed "$1"
}

cmd_new() {
  [ $# -eq 2 ] || die "Usage: scripts/worktree.sh new NAME BRANCH"
  git -C "$main" fetch --quiet origin main
  git -C "$main" worktree add -b "$2" "$root/$1" origin/main
  echo "Created $root/$1 on $2 at $(git -C "$root/$1" rev-parse --short HEAD)"
}

cmd_role() {
  [ $# -eq 2 ] || die "Usage: scripts/worktree.sh role NAME ROLE"
  local src="$root/$1" dst="$root/$1-$2"
  [ -d "$src" ] || die "No worktree $src"
  git -C "$main" worktree add --detach "$dst" "$(git -C "$src" rev-parse HEAD)"
  if ! git -C "$src" diff --cached --quiet; then
    git -C "$src" diff --cached --binary | git -C "$dst" apply --index
    echo "Carried the staged diff of $1"
  fi
  echo "Created $dst (detached). Remove it when the $2 role is done: scripts/worktree.sh clean $1-$2 --apply"
}

cmd_list() {
  git -C "$main" fetch --quiet origin main || echo "(fetch failed; 'landed' uses the last fetched origin/main)" >&2
  local path flags
  git -C "$main" worktree list --porcelain | sed -n 's/^worktree //p' | while read -r path; do
    [ "$path" = "$main" ] && continue
    if [ ! -d "$path" ]; then printf '%-60s prunable\n' "$path"; continue; fi
    flags=""
    [ -n "$(git -C "$path" status --porcelain)" ] && flags+=" dirty"
    is_active "$path" && flags+=" ACTIVE"
    landed "$path" && flags+=" landed"
    printf '%-60s %s %-32s%s\n' "$path" "$(git -C "$path" rev-parse --short HEAD)" \
      "$(git -C "$path" symbolic-ref --short -q HEAD || echo '(detached)')" "$flags"
  done
}

# clean_one PATH SAVE APPLY: refuse unless the worktree is registered and unlocked, no process
# runs in it, it has no untracked files, its HEAD is on another branch or ref or its content is on origin/main, and any local
# changes are saved as a patch first (SAVE=1). Runs in a subshell under `||`, where set -e is
# off, so every step that can fail ends in `|| die`.
clean_one() {
  local path="$1" save="$2" apply="$3" rec stamp wip
  [ "$path" != "$main" ] && [ "$(basename "$path")" != install-main ] || die "Never cleaned: $path"
  rec="$(git -C "$main" worktree list --porcelain | awk -v p="worktree $path" '$0==p{f=1} f&&/^$/{exit} f')"
  [ -n "$rec" ] || die "Not a registered worktree: $path"
  ! grep -q '^locked' <<<"$rec" || die "Locked: $path"
  ! is_active "$path" || die "A process is running in $path (an agent session?). Leave it."
  [ -z "$(git -C "$path" ls-files --others --exclude-standard)" ] || die "Untracked files in $path:
$(git -C "$path" ls-files --others --exclude-standard | head -n 20)"
  safe_head "$path" || die "HEAD of $path is on no branch and its content is not on origin/main. Leave it, or land it first."
  if [ -n "$(git -C "$path" status --porcelain --untracked-files=no)" ]; then
    wip="$(git -C "$path" stash create)" || die "Could not snapshot the local changes in $path"
    if landed_commit "$wip"; then echo "Local changes in $path are already on origin/main."
    else echo "Local changes in $path are NOT on origin/main (unique work)."; fi
    [ "$save" = 1 ] || die "Rerun with --save-dirty to save them as a patch before removal."
    stamp="$(basename "$path")-$(date +%Y%m%d-%H%M%S)"
    if [ "$apply" = 1 ]; then
      mkdir -p "$patches" || die "Could not create $patches"
      git -C "$path" diff --binary HEAD >"$patches/$stamp.patch" || die "Could not save the patch for $path"
      [ -s "$patches/$stamp.patch" ] || die "The patch for $path is empty; not removing it"
      git -C "$path" rev-parse HEAD >"$patches/$stamp.base" || die "Could not save the base for $path"
      echo "Saved $patches/$stamp.patch (base in .base)"
    else
      echo "Would save local changes to $patches/$stamp.patch"
    fi
  fi
  if [ "$apply" = 1 ]; then
    git -C "$main" worktree remove --force "$path" || die "git worktree remove failed for $path"
    echo "Removed $path"
  else
    echo "Verified $path (dry run; add --apply)"
  fi
}

cmd_clean() {
  local save=0 apply=0 names=() n
  for n in "$@"; do
    case "$n" in
      --save-dirty) save=1 ;;
      --apply) apply=1 ;;
      *) names+=("$n") ;;
    esac
  done
  [ ${#names[@]} -gt 0 ] || die "Usage: scripts/worktree.sh clean NAME... [--save-dirty] [--apply]"
  if [ "$apply" = 1 ] && [ -n "${CODEX_SANDBOX:-}" ]; then
    die "Worktree removal is denied inside the Codex sandbox. Run the dry run here; hand '--apply' to a host session."
  fi
  git -C "$main" fetch --quiet origin main
  local failed=0 path
  for n in "${names[@]}"; do
    case "$n" in /*) path="$n" ;; *) path="$root/$n" ;; esac
    ( clean_one "$path" "$save" "$apply" ) || failed=$((failed + 1))
  done
  [ "$apply" = 0 ] || git -C "$main" worktree prune
  [ "$failed" = 0 ] || die "$failed of ${#names[@]} not cleaned; see above."
}

case "${1:-}" in
  new|role|list|clean) c="$1"; shift; "cmd_$c" "$@" ;;
  *) sed -n '2,12p' "$0" >&2; exit 2 ;;
esac
