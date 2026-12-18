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

main="$(cd -P "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd -P)"
root="${BELLHOP_WORKTREES:-$main-worktrees}"
case "$root" in /*) ;; *) root="$PWD/$root" ;; esac
patches="$root/_removed-patches"
die() { echo "$*" >&2; exit 1; }

# Resolve an existing directory to its physical path so comparisons match git worktree list and
# lsof output even when $main, $BELLHOP_WORKTREES, or a passed path traverses a symlink.
canonical_path() {
  local p="$1"
  if [ -d "$p" ]; then
    (cd -P "$p" 2>/dev/null && pwd -P)
    return $?
  fi
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  printf '%s\n' "$p"
}

# Directories that some process is using as its working directory (agent sessions, shells, builds).
# Returns non-zero if lsof fails or reports nothing (on a healthy system lsof sees at least itself),
# so callers fail closed instead of treating an lsof error as idle.
active_cwds() {
  local raw cwds
  raw="$(lsof -nP -d cwd -Fn 2>/dev/null)" || return 1
  cwds="$(printf '%s\n' "$raw" | sed -n 's/^n//p')"
  [ -n "$cwds" ] || return 1
  printf '%s\n' "$cwds"
}

# is_active PATH: 0 if a process has cwd at or under PATH (resolved physically),
# 1 if lsof succeeded and no process matched, 2 if lsof/awk failed or PATH could not be resolved.
is_active() {
  local target cwds rc=0
  target="$(canonical_path "$1")" || return 2
  cwds="$(active_cwds)" || return 2
  TARGET_PATH="$target" awk 'BEGIN { p = ENVIRON["TARGET_PATH"] } $0 == p || index($0, p "/") == 1 { f = 1 } END { exit !f }' <<<"$cwds" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}

# landed_commit COMMIT: true when merging COMMIT into origin/main would change nothing
# (its content is on main, including through a squash merge).
landed_commit() {
  local tree main_tree
  tree="$(git -C "$main" merge-tree --write-tree origin/main "$1" 2>/dev/null | head -n 1)" || return 1
  main_tree="$(git -C "$main" rev-parse --verify --quiet 'origin/main^{tree}')" || return 1
  [ -n "$tree" ] && [ "$tree" = "$main_tree" ]
}
landed() {
  local head
  head="$(git -C "$1" rev-parse --verify --quiet HEAD)" || return 1
  landed_commit "$head"
}
# safe_head PATH: HEAD survives the removal when a local branch or remote-tracking ref contains it
# (a role checkout of an unmerged item) or its content is on origin/main. The branch the worktree
# has checked out does not count for itself: its unpushed commits are the work.
safe_head() {
  local own refs ref
  own="$(git -C "$1" symbolic-ref -q HEAD || true)"
  refs="$(git -C "$1" for-each-ref --contains HEAD --format='%(refname)' refs/heads refs/remotes)" || return 1
  while IFS= read -r ref; do
    [ -n "$ref" ] && [ "$ref" != "$own" ] && [ "$ref" != refs/remotes/origin/HEAD ] && return 0
  done <<<"$refs"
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
  local path phys flags active_rc
  git -C "$main" worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r path; do
    phys="$(canonical_path "$path" || printf '%s\n' "$path")"
    [ "$phys" = "$main" ] && continue
    if [ ! -d "$path" ]; then printf '%-60s prunable\n' "$path"; continue; fi
    flags=""
    [ -n "$(git -C "$phys" status --porcelain)" ] && flags+=" dirty"
    active_rc=0
    is_active "$phys" || active_rc=$?
    case "$active_rc" in
      0) flags+=" ACTIVE" ;;
      1) ;;
      *) flags+=" lsof-err" ;;
    esac
    landed "$phys" && flags+=" landed"
    printf '%-60s %s %-32s%s\n' "$path" "$(git -C "$phys" rev-parse --short HEAD)" \
      "$(git -C "$phys" symbolic-ref --short -q HEAD || echo '(detached)')" "$flags"
  done
}

# clean_one PATH SAVE APPLY: refuse unless the worktree is registered and unlocked, no process
# runs in it, it has no untracked files, its HEAD is on another branch or ref or its content is on origin/main, and any local
# changes are saved as a patch first (SAVE=1). Runs in a subshell under `||`, where set -e is
# off, so every step that can fail ends in `|| die`.
clean_one() {
  local path="$1" save="$2" apply="$3" phys rec stamp wip active_rc untracked tracked_dirty
  phys="$(canonical_path "$path")" || die "Could not resolve path: $path"
  [ "$phys" != "$main" ] && [ "$(basename "$phys")" != install-main ] && [ "$(basename "$path")" != install-main ] || die "Never cleaned: $path"
  rec="$(git -C "$main" worktree list --porcelain | TARGET_WT="worktree $phys" awk 'BEGIN { p = ENVIRON["TARGET_WT"] } $0==p{f=1} f&&/^$/{exit} f')"
  if [ -z "$rec" ] && [ "$phys" != "$path" ]; then
    rec="$(git -C "$main" worktree list --porcelain | TARGET_WT="worktree $path" awk 'BEGIN { p = ENVIRON["TARGET_WT"] } $0==p{f=1} f&&/^$/{exit} f')"
  fi
  [ -n "$rec" ] || die "Not a registered worktree: $path"
  case $'\n'"$rec"$'\n' in
    *$'\n'locked$'\n'*|*$'\n'locked\ *) die "Locked: $path" ;;
  esac
  active_rc=0
  is_active "$phys" || active_rc=$?
  case "$active_rc" in
    0) die "A process is running in $path (an agent session?). Leave it." ;;
    1) ;;
    *) die "Could not check active processes in $path (lsof failed); refusing to remove it." ;;
  esac
  untracked="$(git -C "$phys" ls-files --others --exclude-standard)" || die "Could not check untracked files in $path"
  [ -z "$untracked" ] || die "Untracked files in $path:
$(printf '%s\n' "$untracked" | head -n 20)"
  safe_head "$phys" || die "HEAD of $path is on no branch and its content is not on origin/main. Leave it, or land it first."
  tracked_dirty="$(git -C "$phys" status --porcelain --untracked-files=no)" || die "Could not inspect working tree status in $path"
  if [ -n "$tracked_dirty" ]; then
    wip="$(git -C "$phys" stash create)" || die "Could not snapshot the local changes in $path"
    if landed_commit "$wip"; then echo "Local changes in $path are already on origin/main."
    else echo "Local changes in $path are NOT on origin/main (unique work)."; fi
    [ "$save" = 1 ] || die "Rerun with --save-dirty to save them as a patch before removal."
    stamp="$(basename "$phys")-$(date +%Y%m%d-%H%M%S)"
    if [ "$apply" = 1 ]; then
      mkdir -p "$patches" || die "Could not create $patches"
      git -C "$phys" diff --binary HEAD >"$patches/$stamp.patch" || die "Could not save the patch for $path"
      [ -s "$patches/$stamp.patch" ] || die "The patch for $path is empty; not removing it"
      git -C "$phys" rev-parse HEAD >"$patches/$stamp.base" || die "Could not save the base for $path"
      echo "Saved $patches/$stamp.patch (base in .base)"
    else
      echo "Would save local changes to $patches/$stamp.patch"
    fi
  fi
  if [ "$apply" = 1 ]; then
    git -C "$main" worktree remove --force "$phys" || die "git worktree remove failed for $path"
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
