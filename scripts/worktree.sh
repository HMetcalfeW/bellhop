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

# Leaves in $cwds the directories some process has as its cwd. Non-zero, with $cwds empty, if lsof fails or lists
# nothing (it should at least see itself), so callers fail closed instead of treating an error as idle. Not
# printed for the caller to capture: bash 3.2 can fail that printf with "Interrupted system call".
active_cwds() {
  cwds="$(lsof -nP -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" && [ -n "$cwds" ] || { cwds=""; return 1; }
}

# cwd_match PATH CWDS: 0 if a line of CWDS is at or under PATH (resolved physically), 1 if none is, 2 if CWDS
# is empty (no usable snapshot), awk failed or PATH could not be resolved.
cwd_match() {
  local target rc=0
  [ -n "$2" ] || return 2
  target="$(canonical_path "$1")" || return 2
  TARGET_PATH="$target" awk 'BEGIN { p = ENVIRON["TARGET_PATH"] } $0 == p || index($0, p "/") == 1 { f = 1 } END { exit !f }' <<<"$2" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}

# is_active PATH: cwd_match against a snapshot taken now; 2 if lsof fails.
is_active() {
  local cwds
  active_cwds || return 2
  cwd_match "$1" "$cwds"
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
# HEAD survives removal if a local branch or remote-tracking ref holds it, or its content is on origin/main.
# The worktree's own branch does not count: its unpushed commits are the work.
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

# list_row PATH CWDS: the `list` line for one worktree; nothing for the main checkout.
list_row() {
  local path="$1" phys flags="" active_rc=0
  phys="$(canonical_path "$path" || printf '%s\n' "$path")"
  [ "$phys" != "$main" ] || return 0
  if [ ! -d "$path" ]; then printf '%-60s prunable\n' "$path"; return 0; fi
  [ -n "$(git -C "$phys" status --porcelain)" ] && flags+=" dirty"
  cwd_match "$phys" "$2" || active_rc=$?
  case "$active_rc" in
    0) flags+=" ACTIVE" ;;
    1) ;;
    *) flags+=" lsof-err" ;;
  esac
  landed "$phys" && flags+=" landed"
  printf '%-60s %s %-32s%s\n' "$path" "$(git -C "$phys" rev-parse --short HEAD)" \
    "$(git -C "$phys" symbolic-ref --short -q HEAD || echo '(detached)')" "$flags"
}

# Rows `list` builds at once. Small, because sessions share one per-user process limit.
list_jobs=4
list_tmp=""

# list_job DIR NUMBER PATH: one of the jobs xargs runs. Builds a row into DIR/NUMBER, moved there only when
# whole. Status 255 makes xargs start no more once `list` has removed DIR.
list_job() {
  local dir="$1" n="$2"
  [ -d "$dir" ] || exit 255
  list_row "$3" "$(<"$dir/cwds")" >"$dir/$n.part" && mv "$dir/$n.part" "$dir/$n" 2>/dev/null
}

cmd_list() {
  git -C "$main" fetch --quiet origin main || echo "(fetch failed; 'landed' uses the last fetched origin/main)" >&2
  local paths path cwds line n=0
  paths="$(git -C "$main" worktree list --porcelain | sed -n 's/^worktree //p')"
  # Taken before any row starts: the git commands of a row run inside the worktree and would count as activity.
  active_cwds || true
  if list_tmp="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-worktree-list.XXXXXXXX" 2>/dev/null)"; then
    # Renamed first, so a row still running cannot add a file while rm empties the folder. No signal traps:
    # bash would hold one until xargs returned, but on an untrapped signal it runs this one at once.
    trap 'mv "$list_tmp" "$list_tmp.gone" && rm -rf "$list_tmp.gone"' EXIT
    printf '%s\n' "$cwds" >"$list_tmp/cwds"
    while IFS= read -r path; do n=$((n + 1)); printf '%s\0%s\0' "$n" "$path"; done <<<"$paths" >"$list_tmp/jobs"
    # The status does not matter: a row that is missing is built below.
    xargs -0 -n 2 -P "$list_jobs" "$BASH" "$0" _row "$list_tmp" <"$list_tmp/jobs" || true
  fi
  n=0
  while IFS= read -r path; do
    n=$((n + 1))
    if [ -n "$list_tmp" ] && [ -f "$list_tmp/$n" ]; then
      while IFS= read -r line; do printf '%s\n' "$line"; done <"$list_tmp/$n"
    else
      ( list_row "$path" "$cwds" ) || die "Could not list $path"
    fi
  done <<<"$paths"
}

# clean_one PATH SAVE APPLY DRY_CWDS: refuses the main checkout, install-main, an unregistered or locked worktree, one
# with a running process or untracked files, and a HEAD that safe_head rejects. Local changes need SAVE=1.
# Runs in a subshell, so `die` ends only this worktree's clean. Runs under `||`, where set -e is off, so every
# step that can fail ends in `|| die`. DRY_CWDS is the dry run's shared snapshot, unused when APPLY is 1.
clean_one() {
  local path="$1" save="$2" apply="$3" dry_cwds="$4" phys rec stamp wip active_rc untracked tracked_dirty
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
  # A dry run removes nothing, so its names can share a snapshot. A removal needs a look taken for it.
  if [ "$apply" = 0 ]; then cwd_match "$phys" "$dry_cwds" || active_rc=$?
  else is_active "$phys" || active_rc=$?
  fi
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
  local failed=0 path cwds=""
  if [ "$apply" = 0 ]; then active_cwds || true; fi
  for n in "${names[@]}"; do
    case "$n" in /*) path="$n" ;; *) path="$root/$n" ;; esac
    ( clean_one "$path" "$save" "$apply" "$cwds" ) || failed=$((failed + 1))
  done
  [ "$apply" = 0 ] || git -C "$main" worktree prune
  [ "$failed" = 0 ] || die "$failed of ${#names[@]} not cleaned; see above."
}

case "${1:-}" in
  new|role|list|clean) c="$1"; shift; "cmd_$c" "$@" ;;
  _row) shift; list_job "$@" ;;
  *) sed -n '2,12p' "$0" >&2; exit 2 ;;
esac
