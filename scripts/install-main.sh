#!/usr/bin/env bash
# Install origin/main on this Mac, from the shared detached install worktree.
#   scripts/install-main.sh [--force] [--require-ancestor SHA]
#
# Steps: acquire the install-main lock; fetch origin/main; verify --require-ancestor (if given) and
# refuse if the build installed last is not an ancestor of origin/main (installing would drop fixes
# the Mac already has) unless --force; move the install worktree to origin/main; run
# scripts/build.sh install (which stages and verifies a copy, stops Bellhop, swaps it into
# ~/Applications/Bellhop.app and restores the old app if anything fails); roll back the install
# worktree if the build fails; record the installed SHA; fast-forward the main checkout when it is
# clean and on main; emit `installed_sha=<40-hex>` inside the lock.
# Host only: it replaces and relaunches the user's running app.
# The everyday app on the dev Mac is this source build in ~/Applications; the Homebrew cask copy is not used.
# Env: BELLHOP_INSTALL_WORKTREE (default: <main checkout>-worktrees/install-main)
#      BELLHOP_OTHER_APP (default /Applications/Bellhop.app): a second copy to warn about
set -euo pipefail

if [ -n "${CODEX_SANDBOX:-}" ]; then
  echo "Refusing inside a Codex sandbox: installing relaunches the user's app. Hand this command to a host session." >&2
  exit 3
fi

usage() {
  echo "Usage: scripts/install-main.sh [--force] [--require-ancestor SHA]" >&2
  exit 2
}

force=""
require_ancestor=""
set_require_ancestor() {
  [ -z "$require_ancestor" ] || usage
  if ! [[ "$1" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
    echo "error: --require-ancestor requires a commit SHA (7 to 40 hex characters): $1" >&2
    usage
  fi
  require_ancestor="$1"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --force)
      [ -z "$force" ] || usage
      force=1
      shift
      ;;
    --require-ancestor)
      [ $# -ge 2 ] || usage
      set_require_ancestor "$2"
      shift 2
      ;;
    --require-ancestor=*)
      set_require_ancestor "${1#--require-ancestor=}"
      shift
      ;;
    *)
      usage
      ;;
  esac
done

main="$(cd -P "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd -P)"
wt="${BELLHOP_INSTALL_WORKTREE:-$main-worktrees/install-main}"
while [ "${#wt}" -gt 1 ] && [ "${wt%/}" != "$wt" ]; do wt="${wt%/}"; done
case "$wt" in
  ''|/|.|..|*/.|*/..)
    echo "error: invalid BELLHOP_INSTALL_WORKTREE: ${BELLHOP_INSTALL_WORKTREE:-}" >&2
    exit 2
    ;;
esac
case "$wt" in /*) ;; *) wt="$PWD/$wt" ;; esac
if [ -d "$wt" ]; then
  wt="$(cd -P "$wt" && pwd -P)"
fi
case "$wt" in
  ''|/|.|..|*/.|*/..)
    echo "error: invalid BELLHOP_INSTALL_WORKTREE: ${BELLHOP_INSTALL_WORKTREE:-}" >&2
    exit 2
    ;;
esac

lock_parent="$(dirname "$wt")"
mkdir -p "$lock_parent"
lock_parent="$(cd -P "$lock_parent" && pwd -P)"
wt_name="$(basename "$wt")"
wt="$lock_parent/$wt_name"
if [ "$wt" = / ] || [ "$wt" = "$main" ]; then
  echo "error: invalid BELLHOP_INSTALL_WORKTREE: ${BELLHOP_INSTALL_WORKTREE:-}" >&2
  exit 2
fi
# Separate from build.sh's ~/Applications/.bellhop-install.lock so install-main serializes
# checkout, build and receipt emission without colliding with or deadlocking build.sh install.
LOCK="$lock_parent/.${wt_name}.lock"
STATE_FILE="$lock_parent/.${wt_name}.installed-sha"

lock_dir=""
stale_dir=""
state_tmp=""
rollback_action=""
rollback_sha=""

cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  set +e
  [ -z "$state_tmp" ] || rm -f "$state_tmp"
  [ -z "$stale_dir" ] || rm -rf "$stale_dir"
  if [ "$rollback_action" = checkout ] && [ -n "$rollback_sha" ]; then
    git -C "$wt" checkout --quiet --detach "$rollback_sha" || \
      echo "warning: could not restore $wt to ${rollback_sha:0:7} after failed install" >&2
  elif [ "$rollback_action" = remove ]; then
    git -C "$main" worktree remove --force "$wt" || \
      echo "warning: could not remove newly created worktree $wt after failed install" >&2
  fi
  [ -z "$lock_dir" ] || rm -rf "$lock_dir"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# lock_holder_alive PID: true only while PID is a running install-main.sh. A bare liveness check
# would mistake a pid reused after a crash or reboot for a live run.
lock_holder_alive() {
  local pid="$1" cmd
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null || return 1
  # If ps itself fails, assume the holder is live: refusing an install is safer than racing on $wt.
  cmd="$(ps -p "$pid" -o command= 2>/dev/null)" || return 0
  case "$cmd" in
    */install-main.sh|*/install-main.sh[[:space:]]*|*[[:space:]]install-main.sh|*[[:space:]]install-main.sh[[:space:]]*|install-main.sh|install-main.sh[[:space:]]*) return 0 ;;
    *) return 1 ;;
  esac
}

# Serialize checkout, build and receipt emission on $wt. The lock holds its owner's pid so a lock
# left by a killed run can be distinguished from a live one and taken over atomically by rename.
acquire_lock() {
  local holder moved
  mkdir -p "$lock_parent"
  if ! mkdir "$LOCK" 2>/dev/null; then
    holder="$(cat "$LOCK/pid" 2>/dev/null || true)"
    if lock_holder_alive "$holder" \
       || { [ -z "$holder" ] && [ -z "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; }; then
      echo "error: another install-main run is active (lock $LOCK, pid ${holder:-unknown}); not installing. If none is, remove that directory." >&2
      exit 1
    fi
    echo "Removing the install-main lock left by a finished run (pid ${holder:-none})" >&2
    moved="$LOCK.stale.$$"
    rm -rf "$moved"
    mv "$LOCK" "$moved" 2>/dev/null || {
      echo "error: another install-main run took over the stale lock first; not installing" >&2
      exit 1
    }
    if [ "$(cat "$moved/pid" 2>/dev/null || true)" != "$holder" ] \
       || { [ -z "$holder" ] && [ -z "$(find "$moved" -maxdepth 0 -mmin +5 2>/dev/null)" ]; }; then
      mv "$moved" "$LOCK" 2>/dev/null || true
      echo "error: another install-main run took over the stale lock first; not installing" >&2
      exit 1
    fi
    stale_dir="$moved"
    rm -rf "$moved"
    stale_dir=""
    mkdir "$LOCK" || { echo "error: could not take the install-main lock $LOCK" >&2; exit 1; }
  fi
  lock_dir="$LOCK"
  echo $$ > "$LOCK/pid"
}

acquire_lock

git -C "$main" fetch --quiet origin main
target="$(git -C "$main" rev-parse origin/main)"
if ! [[ "$target" =~ ^[0-9a-f]{40}$ ]]; then
  echo "error: origin/main did not resolve to a commit SHA: $target" >&2
  exit 1
fi

# --force relaxes only the previously installed ancestry guard; an explicit --require-ancestor
# always remains enforced.
if [ -n "$require_ancestor" ]; then
  req_commit="$(git -C "$main" rev-parse --verify --quiet "${require_ancestor}^{commit}" 2>/dev/null)" || {
    echo "Required ancestor $require_ancestor is not a known commit." >&2
    exit 1
  }
  if ! git -C "$main" merge-base --is-ancestor "$req_commit" "$target"; then
    echo "Required ancestor ${req_commit:0:7} is not an ancestor of origin/main (${target:0:7}). Not installing." >&2
    exit 1
  fi
fi

# Enforce the recorded installed SHA guard regardless of whether $wt still exists on disk, and
# fail closed if an existing state file cannot be read or does not contain a known commit SHA.
if [ -z "$force" ] && { [ -e "$STATE_FILE" ] || [ -L "$STATE_FILE" ]; }; then
  recorded="$(cat "$STATE_FILE" 2>/dev/null)" || {
    echo "Previously installed build state $STATE_FILE could not be read. Use --force to install anyway." >&2
    exit 1
  }
  if ! [[ "$recorded" =~ ^[0-9a-f]{40}$ ]] \
     || ! git -C "$main" rev-parse --verify --quiet "${recorded}^{commit}" >/dev/null 2>&1; then
    echo "Previously installed build state $STATE_FILE is corrupt or unknown. Use --force to install anyway." >&2
    exit 1
  fi
  if ! git -C "$main" merge-base --is-ancestor "$recorded" "$target"; then
    echo "Previously installed build ${recorded:0:7} is not on origin/main (${target:0:7}). Installing would drop it. Use --force to install anyway." >&2
    exit 1
  fi
fi

if [ -d "$wt" ]; then
  # --untracked-files=normal prevents a caller's status.showUntrackedFiles=no from hiding stray files.
  wt_status="$(git -C "$wt" status --porcelain --untracked-files=normal)"
  [ -z "$wt_status" ] || {
    echo "The install worktree $wt has local changes or untracked files; it must stay a clean detached checkout." >&2
    exit 1
  }
  previous="$(git -C "$wt" rev-parse HEAD)"
  if [ -z "$force" ] && ! git -C "$main" merge-base --is-ancestor "$previous" "$target"; then
    echo "Installed build ${previous:0:7} is not on origin/main (${target:0:7}). Installing would drop it. Use --force to install anyway." >&2
    exit 1
  fi
  rollback_sha="$previous"
  rollback_action=checkout
  git -C "$wt" checkout --quiet --detach "$target"
else
  git -C "$main" worktree add --detach "$wt" "$target"
  rollback_action=remove
fi

other_app="${BELLHOP_OTHER_APP:-/Applications/Bellhop.app}"
if [ -d "$other_app" ]; then
  echo "Note: $other_app (a release or Homebrew copy) also exists. This installs and launches ~/Applications/Bellhop.app; hooks run whichever copy installed them." >&2
fi

"$wt/scripts/build.sh" install
rollback_action=""
rollback_sha=""

state_tmp="$STATE_FILE.tmp.$$"
printf '%s\n' "$target" > "$state_tmp"
if [ -L "$STATE_FILE" ]; then rm -f "$STATE_FILE"
elif [ -d "$STATE_FILE" ]; then rm -rf "$STATE_FILE"
fi
mv -f "$state_tmp" "$STATE_FILE"
state_tmp=""

branch="$(git -C "$main" symbolic-ref --short -q HEAD || true)"
if [ "$branch" = main ] && git -C "$main" diff --quiet && git -C "$main" diff --cached --quiet; then
  if git -C "$main" merge --quiet --ff-only origin/main; then echo "Main checkout fast-forwarded to ${target:0:7}"
  else echo "Main checkout could not fast-forward to ${target:0:7}; it has commits origin/main lacks."; fi
else
  echo "Main checkout left as is (branch '${branch:-detached}' or local changes)."
fi

q="$main/.workstreams"
if [ -d "$q" ]; then
  printf '%s installed %s (%s)\n' "$(date '+%Y-%m-%d %H:%M')" "${target:0:7}" \
    "$(git -C "$main" log -1 --format=%s "$target")" >>"$q/installed.log"
fi
echo "installed_sha=$target"
echo "Installed ${target:0:7}: $(git -C "$main" log -1 --format=%s "$target")"
