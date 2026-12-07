#!/usr/bin/env bash
# Tests scripts/install-main.sh against a throwaway repo whose scripts/build.sh is a fake that only
# logs. The real build, install, relaunch and app are never run or touched.
set -euo pipefail
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/install-main.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-install-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd -P)"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git init -q --bare -b main "$dir/origin.git"
git init -q -b main "$dir/proj"
git -C "$dir/proj" remote add origin "$dir/origin.git"
mkdir "$dir/proj/scripts"
cat > "$dir/proj/scripts/build.sh" <<'STUB'
#!/bin/bash
echo "$(cd "$(dirname "$0")/.." && pwd -P) $*" >> "$FAKE_DIR/build.log"
[ -z "${FAKE_BUILD_FAILS:-}" ]
STUB
chmod +x "$dir/proj/scripts/build.sh"
git -C "$dir/proj" add scripts
git -C "$dir/proj" commit -q -m "first build"
git -C "$dir/proj" push -q origin main
git clone -q "$dir/origin.git" "$dir/other"  # a second contributor that pushes to origin

export FAKE_DIR="$dir"
export BELLHOP_INSTALL_WORKTREE="$dir/install-main"
export BELLHOP_OTHER_APP="$dir/no-such-app"
unset CODEX_SANDBOX FAKE_BUILD_FAILS

fail=0
out=""
code=0

# install ARGS... : runs install-main.sh from the throwaway main checkout.
install() {
  code=0
  out="$(cd "$dir/proj" && "$SCRIPT" "$@" 2>&1)" || code=$?
}
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
builds() { if [ -f "$dir/build.log" ]; then wc -l < "$dir/build.log" | tr -d ' '; else echo 0; fi; }
# push_other MESSAGE: a new commit on origin/main from the second clone.
push_other() {
  git -C "$dir/other" pull -q origin main
  echo "$1" > "$dir/other/$1.txt"
  git -C "$dir/other" add .
  git -C "$dir/other" commit -q -m "$1"
  git -C "$dir/other" push -q origin main
}

# First install: creates the detached install worktree at origin/main and builds there.
install
check "first install succeeds" test "$code" -eq 0
check "first install builds once, in the install worktree, with 'install'" test "$(cat "$dir/build.log")" = "$dir/install-main install"
check "install worktree is detached at origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$(git -C "$dir/proj" rev-parse origin/main)"
check "install prints the installed commit" has "Installed $(git -C "$dir/proj" rev-parse --short=7 origin/main): first build"
check "no .workstreams means no log line" test ! -e "$dir/proj/.workstreams"

# A newer origin/main: the install worktree moves, a clean main checkout fast-forwards, the log is appended.
push_other second
mkdir "$dir/proj/.workstreams"
install
check "second install succeeds" test "$code" -eq 0
check "install worktree moved to the new origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$(git -C "$dir/other" rev-parse HEAD)"
check "a clean main checkout is fast-forwarded" test "$(git -C "$dir/proj" rev-parse HEAD)" = "$(git -C "$dir/other" rev-parse HEAD)"
check "the install is logged in the queue" grep -q 'installed .* (second)$' "$dir/proj/.workstreams/installed.log"
check "builds ran twice so far" test "$(builds)" -eq 2

# A main checkout with local changes or on another branch is left alone.
push_other third
echo dirty >> "$dir/proj/second.txt"
install
check "install still succeeds with a dirty main checkout" test "$code" -eq 0
check "a dirty main checkout is left as is" has "Main checkout left as is"
check "the dirty main checkout is not moved" test "$(git -C "$dir/proj" rev-parse HEAD)" != "$(git -C "$dir/other" rev-parse HEAD)"
git -C "$dir/proj" checkout -q -- second.txt
git -C "$dir/proj" checkout -q -b topic
push_other fourth
install
check "a main checkout on another branch is left as is" has "Main checkout left as is (branch 'topic'"
git -C "$dir/proj" checkout -q main

# Refusals build nothing.
before="$(builds)"
echo local >> "$dir/install-main/second.txt"
install
check "an install worktree with local changes is refused" test "$code" -ne 0
check "the dirty install worktree refusal says why" has "has local changes"
check "a refused install does not build" test "$(builds)" -eq "$before"
git -C "$dir/install-main" checkout -q -- second.txt

# An install worktree at a commit that is not on origin/main is refused unless forced.
git -C "$dir/install-main" commit -q --allow-empty -m "local only"
install
check "an installed build that is not on origin/main is refused" test "$code" -ne 0
check "the refusal names --force" has "Use --force"
check "the refused install does not build" test "$(builds)" -eq "$before"
install --force
check "--force installs anyway" test "$code" -eq 0
check "--force built" test "$(builds)" -eq $((before + 1))
check "--force moved the worktree to origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$(git -C "$dir/proj" rev-parse origin/main)"

# A failing build fails the install and logs nothing.
lines="$(wc -l < "$dir/proj/.workstreams/installed.log" | tr -d ' ')"
FAKE_BUILD_FAILS=1 install
check "a failing build exits non-zero" test "$code" -ne 0
check "a failing build is not logged as installed" test "$(wc -l < "$dir/proj/.workstreams/installed.log" | tr -d ' ')" -eq "$lines"

# A second app copy is mentioned, not touched.
mkdir "$dir/second-copy"
BELLHOP_OTHER_APP="$dir/second-copy" install
check "a second app copy is noted" has "$dir/second-copy (a release or Homebrew copy) also exists"
check "a second app copy is left in place" test -d "$dir/second-copy"

# Never inside a sandbox.
before="$(builds)"
CODEX_SANDBOX=seatbelt install
check "refused inside the Codex sandbox" test "$code" -eq 3
check "the sandbox refusal builds nothing" test "$(builds)" -eq "$before"

install --bogus
check "an unknown option is a usage error" test "$code" -eq 2

[ "$fail" -eq 0 ] && echo "install-main tests passed"
exit "$fail"
