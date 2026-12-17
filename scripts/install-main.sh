#!/usr/bin/env bash
# Install origin/main on this Mac, from the shared detached install worktree.
#   scripts/install-main.sh [--force]
#
# Steps: fetch; refuse if the build installed last is not an ancestor of origin/main (installing
# would drop fixes the Mac already has) unless --force; move the install worktree to origin/main;
# scripts/build.sh install (which stages and verifies a copy, then stops Bellhop, swaps it into
# ~/Applications/Bellhop.app and restores the old app if anything fails); fast-forward the main checkout when it is clean and
# on main.
# Host only: it replaces and relaunches the user's running app.
# The everyday app on the dev Mac is this source build in ~/Applications; the Homebrew cask copy is not used.
# Env: BELLHOP_INSTALL_WORKTREE (default: <main checkout>-worktrees/install-main)
#      BELLHOP_OTHER_APP (default /Applications/Bellhop.app): a second copy to warn about
set -euo pipefail

if [ -n "${CODEX_SANDBOX:-}" ]; then
  echo "Refusing inside a Codex sandbox: installing relaunches the user's app. Hand this command to a host session." >&2
  exit 3
fi

force=""
case "${1:-}" in
  "") ;;
  --force) force=1 ;;
  *) echo "Usage: scripts/install-main.sh [--force]" >&2; exit 2 ;;
esac
main="$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)"
wt="${BELLHOP_INSTALL_WORKTREE:-$main-worktrees/install-main}"

git -C "$main" fetch --quiet origin main
target="$(git -C "$main" rev-parse origin/main)"

if [ -d "$wt" ]; then
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=no)" ] || {
    echo "The install worktree $wt has local changes; it must stay a clean detached checkout." >&2; exit 1; }
  previous="$(git -C "$wt" rev-parse HEAD)"
  if ! git -C "$main" merge-base --is-ancestor "$previous" "$target" && [ -z "$force" ]; then
    echo "Installed build ${previous:0:7} is not on origin/main (${target:0:7}). Installing would drop it. Use --force to install anyway." >&2
    exit 1
  fi
  git -C "$wt" checkout --quiet --detach "$target"
else
  git -C "$main" worktree add --detach "$wt" "$target"
fi

other_app="${BELLHOP_OTHER_APP:-/Applications/Bellhop.app}"
if [ -d "$other_app" ]; then
  echo "Note: $other_app (a release or Homebrew copy) also exists. This installs and launches ~/Applications/Bellhop.app; hooks run whichever copy installed them." >&2
fi

"$wt/scripts/build.sh" install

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
echo "Installed ${target:0:7}: $(git -C "$main" log -1 --format=%s "$target")"
