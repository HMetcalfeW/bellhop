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

common="$(git rev-parse --path-format=absolute --git-common-dir)"
main="$(cd -P "$common/.." && pwd -P)"
# A git hook is given these, and they would make `git -C` answer for the hook's checkout everywhere.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_PREFIX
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

# cwd_match PATH CWDS: 0 if a line of CWDS is at or under PATH (resolved physically), 1 if none is, 2 if that
# could not be settled.
cwd_match() {
  local target said
  [ -n "$2" ] || return 2
  target="$(canonical_path "$1")" && [ -n "$target" ] || return 2
  # Idle is a word awk says, never an exit status: a command that fails before awk runs has one too. CWDS goes
  # in the environment, which cannot arrive cut short and needs no temporary file.
  said="$(CWDS="$2" TARGET_PATH="$target" awk 'BEGIN {
    p = ENVIRON["TARGET_PATH"]
    n = split(ENVIRON["CWDS"], cwd, "\n")
    for (i = 1; i <= n; i++) if (cwd[i] == p || index(cwd[i], p "/") == 1) { print "busy"; exit }
    print "idle"
  }')" || return 2
  case "$said" in
    busy) return 0 ;;
    idle) return 1 ;;
    *) return 2 ;;
  esac
}

# is_active PATH: cwd_match against a snapshot taken now; 2 if lsof fails.
is_active() {
  local cwds
  active_cwds || return 2
  cwd_match "$1" "$cwds"
}

# landed_commit COMMIT: 0 when merging COMMIT into origin/main would change nothing (its content is on main,
# including through a squash merge), 1 when it would not, 2 when git gave no answer.
landed_commit() {
  local tree main_tree rc=0 base_rc=0
  tree="$(git -C "$main" merge-tree --write-tree origin/main "$1" 2>/dev/null)" || rc=$?
  if [ "$rc" -gt 1 ]; then
    # merge-tree refuses unrelated histories, which is an answer.
    git -C "$main" merge-base origin/main "$1" >/dev/null 2>&1 || base_rc=$?
    [ "$base_rc" = 1 ] && return 1
    return 2
  fi
  main_tree="$(git -C "$main" rev-parse --verify --quiet 'origin/main^{tree}')" || return 2
  [ "$rc" = 0 ] && [ "$tree" = "$main_tree" ]
}
landed() {
  local head rc=0
  head="$(git -C "$1" rev-parse --verify --quiet HEAD)" || rc=$?
  case "$rc" in
    0) landed_commit "$head" ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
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

# patch_diff WORKTREE ARG: a diff that plain `git apply` takes, whatever diff program, text filter, colour, prefix or
# context the user has configured.
patch_diff() {
  git -C "$1" diff --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ -U3 "$2"
}

cmd_role() {
  [ $# -eq 2 ] || die "Usage: scripts/worktree.sh role NAME ROLE"
  local src="$root/$1" dst="$root/$1-$2"
  [ -d "$src" ] || die "No worktree $src"
  git -C "$main" worktree add --detach "$dst" "$(git -C "$src" rev-parse HEAD)"
  if ! git -C "$src" diff --cached --quiet; then
    patch_diff "$src" --cached | git -C "$dst" apply --index
    echo "Carried the staged diff of $1"
  fi
  echo "Created $dst (detached). Remove it when the $2 role is done: scripts/worktree.sh clean $1-$2 --apply"
}

cmd_list() {
  git -C "$main" fetch --quiet origin main || echo "(fetch failed; 'landed' uses the last fetched origin/main)" >&2
  local path phys flags active_rc landed_rc cwds own changes sha branch ok failed
  # One snapshot, taken before any row: the git commands of a row run inside the worktree and would count.
  active_cwds || true
  # The loop relies on set -e, which bash turns off under `||`, `&&`, `if` or `!`: never put it under one.
  git -C "$main" worktree list --porcelain | sed -n 's/^worktree //p' | {
    failed=0
    while IFS= read -r path; do
      phys="$(canonical_path "$path")" || phys=""
      # git -C "" would read the current directory.
      if [ -z "$phys" ]; then
        printf '%-60s %s %-32s%s\n' "$path" "" "(detached)" " lsof-err"
        echo "Could not resolve path: $path" >&2
        failed=1
        continue
      fi
      # The same folder, not the same text, here and below: a path can be spelled in another case.
      [ "$phys" -ef "$main" ] && continue
      if [ ! -d "$path" ]; then printf '%-60s prunable\n' "$path"; continue; fi
      flags="" sha="" branch="(detached)" ok=1
      active_rc=0
      cwd_match "$phys" "$cwds" || active_rc=$?
      case "$active_rc" in
        0) flags=" ACTIVE" ;;
        1) ;;
        *) flags=" lsof-err" ;;
      esac
      # A folder that is no longer this repo's worktree gets a bare row: git would answer for what was put there,
      # or for any checkout that holds the folder.
      own=""
      if [ -f "$phys/.git" ]; then
        own="$(git -C "$phys" rev-parse --path-format=absolute --git-common-dir)" || ok=0
      fi
      if [ "$own" -ef "$common" ]; then
        changes="$(git -C "$phys" status --porcelain)" || ok=0
        [ -z "$changes" ] || flags=" dirty$flags"
        landed_rc=0
        landed "$phys" || landed_rc=$?
        case "$landed_rc" in
          0) flags+=" landed" ;;
          1) ;;
          *) ok=0 ;;
        esac
        # Status 1 is an answer from both: no commit yet, and a detached HEAD.
        sha="$(git -C "$phys" rev-parse --short --verify --quiet HEAD)" || [ $? = 1 ] || ok=0
        branch="$(git -C "$phys" symbolic-ref --short -q HEAD)" || { [ $? = 1 ] || ok=0; branch="(detached)"; }
      fi
      printf '%-60s %s %-32s%s\n' "$path" "$sha" "$branch" "$flags"
      [ "$ok" = 1 ] || { echo "Could not read all of $path; its row is incomplete." >&2; failed=1; }
    done
    [ "$failed" = 0 ]
  }
}

# clean_one PATH SAVE APPLY DRY_CWDS: refuses the main checkout, install-main, an unregistered or locked worktree, one
# with a running process or untracked files, and a HEAD that safe_head rejects. Local changes need SAVE=1.
# Runs in a subshell, so `die` ends only this worktree's clean. Runs under `||`, where set -e is off, so every
# step that can fail ends in `|| die`. DRY_CWDS is the dry run's shared snapshot, unused when APPLY is 1.
clean_one() {
  local path="$1" save="$2" apply="$3" dry_cwds="$4" phys rec stamp wip active_rc untracked tracked_dirty
  phys="$(canonical_path "$path")" || die "Could not resolve path: $path"
  ! [ "$phys" -ef "$main" ] && [ "$(basename "$phys")" != install-main ] && [ "$(basename "$path")" != install-main ] || die "Never cleaned: $path"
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
      patch_diff "$phys" HEAD >"$patches/$stamp.patch" || die "Could not save the patch for $path"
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
  *) sed -n '2,12p' "$0" >&2; exit 2 ;;
esac
