#!/usr/bin/env bash
# Tests scripts/install-main.sh against a throwaway repo whose scripts/build.sh is a fake that only
# logs. The real build, install, relaunch and app are never run or touched.
set -euo pipefail
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/install-main.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-install-tests.XXXXXXXX")"
holder_pid=""
other_pid=""
# shellcheck disable=SC2329  # invoked from the EXIT trap
cleanup() {
  for p in "$holder_pid" "$other_pid"; do
    [ -z "$p" ] || kill "$p" 2>/dev/null || true
  done
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
dir="$(cd "$dir" && pwd -P)"
mkdir -p "$dir/home"

export HOME="$dir/home"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git init -q --bare -b main "$dir/origin.git"
git init -q -b main "$dir/proj"
git -C "$dir/proj" remote add origin "$dir/origin.git"
mkdir "$dir/proj/scripts"
cat > "$dir/proj/scripts/build.sh" <<'STUB'
#!/bin/bash
wt_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
lock_file="$(dirname "$wt_dir")/.$(basename "$wt_dir").lock/pid"
echo "$wt_dir $*" >> "$FAKE_DIR/build.log"
echo "lock=$(cat "$lock_file" 2>/dev/null || echo none) parent=$PPID" >> "$FAKE_DIR/lock-at-build.log"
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

LOCK="$dir/.install-main.lock"
STATE="$dir/.install-main.installed-sha"

# Lock-holder fixtures: a running install-main.sh, an unrelated process (reused pid), and a dead pid.
mkdir -p "$dir/holder/scripts"
printf '#!/bin/bash\nwhile :; do sleep 1; done\n' > "$dir/holder/scripts/install-main.sh"
bash "$dir/holder/scripts/install-main.sh" & holder_pid=$!
sleep 600 & other_pid=$!
disown "$holder_pid" "$other_pid"
sleep 0 & dead_pid=$!
wait "$dead_pid"

fail=0
out=""
stdout=""
stderr=""
code=0

# install ARGS... : runs install-main.sh from the throwaway main checkout, keeping stdout and stderr
# separate while also combining them in $out for substring assertions.
install() {
  local out_file="$dir/last.stdout" err_file="$dir/last.stderr"
  code=0
  (cd "$dir/proj" && "$SCRIPT" "$@" >"$out_file" 2>"$err_file") || code=$?
  stdout="$(cat "$out_file")"
  stderr="$(cat "$err_file")"
  out="$stdout${stdout:+$'\n'}$stderr"
}
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
# shellcheck disable=SC2329
stdout_has_line() { grep -Fxq -- "$1" <<<"$stdout"; }
# shellcheck disable=SC2329
stdout_lacks() { ! grep -Fq -- "$1" <<<"$stdout"; }
builds() { if [ -f "$dir/build.log" ]; then wc -l < "$dir/build.log" | tr -d ' '; else echo 0; fi; }
# push_other MESSAGE: a new commit on origin/main from the second clone.
push_other() {
  git -C "$dir/other" pull -q origin main
  echo "$1" > "$dir/other/$1.txt"
  git -C "$dir/other" add .
  git -C "$dir/other" commit -q -m "$1"
  git -C "$dir/other" push -q origin main
}

# A failing first-ever install removes the newly created worktree, emits no receipt and drops the lock.
FAKE_BUILD_FAILS=1 install
check "a failing first install exits non-zero" test "$code" -ne 0
check "a failing first install removes the newly created worktree" test ! -e "$dir/install-main"
check "a failing first install emits no installed_sha receipt" stdout_lacks "installed_sha="
check "a failing first install writes no state file" test ! -e "$STATE"
check "a failing first install releases the lock" test ! -e "$LOCK"
rm -f "$dir/build.log" "$dir/lock-at-build.log"

# First install: creates the detached install worktree at origin/main and builds there under the lock.
first_sha="$(git -C "$dir/proj" rev-parse origin/main)"
install
check "first install succeeds" test "$code" -eq 0
check "first install builds once, in the install worktree, with 'install'" test "$(cat "$dir/build.log")" = "$dir/install-main install"
check "install worktree is detached at origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$first_sha"
check "install prints the installed commit" has "Installed ${first_sha:0:7}: first build"
check "first install emits exact full-40-hex installed_sha on stdout" stdout_has_line "installed_sha=$first_sha"
check "install held the lock with its own pid during build.sh" bash -c '
  line="$(tail -n 1 "$1")"
  l="$(sed -n "s/^lock=\([0-9]*\) parent=.*/\1/p" <<<"$line")"
  p="$(sed -n "s/^.* parent=//p" <<<"$line")"
  [ -n "$l" ] && [ "$l" = "$p" ]
' _ "$dir/lock-at-build.log"
check "install releases the lock after success" test ! -e "$LOCK"
check "no .workstreams means no log line" test ! -e "$dir/proj/.workstreams"

# A newer origin/main: the install worktree moves, a clean main checkout fast-forwards, the log is appended.
push_other second
second_sha="$(git -C "$dir/other" rev-parse HEAD)"
mkdir "$dir/proj/.workstreams"
install
check "second install succeeds" test "$code" -eq 0
check "install worktree moved to the new origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$second_sha"
check "second install emits the new full-40-hex installed_sha on stdout" stdout_has_line "installed_sha=$second_sha"
check "a clean main checkout is fast-forwarded" test "$(git -C "$dir/proj" rev-parse HEAD)" = "$second_sha"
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

# Refusals build nothing: tracked local changes and untracked files in $wt are both refused.
before="$(builds)"
echo local >> "$dir/install-main/second.txt"
install
check "an install worktree with local changes is refused" test "$code" -ne 0
check "the dirty install worktree refusal says why" has "has local changes"
check "a refused install does not build" test "$(builds)" -eq "$before"
git -C "$dir/install-main" checkout -q -- second.txt

echo stray > "$dir/install-main/stray.swift"
install
check "an untracked file in the install worktree is refused" test "$code" -ne 0
check "the untracked refusal names untracked files" has "untracked"
check "an untracked refusal builds nothing" test "$(builds)" -eq "$before"
git -C "$dir/install-main" config status.showUntrackedFiles no
install
check "an untracked file is still refused with status.showUntrackedFiles=no" test "$code" -ne 0
check "an untracked refusal with showUntrackedFiles=no builds nothing" test "$(builds)" -eq "$before"
git -C "$dir/install-main" config --unset status.showUntrackedFiles
rm "$dir/install-main/stray.swift"

# An install worktree at a commit that is not on origin/main is refused unless forced.
git -C "$dir/install-main" commit -q --allow-empty -m "local only"
local_sha="$(git -C "$dir/install-main" rev-parse HEAD)"
install
check "an installed build that is not on origin/main is refused" test "$code" -ne 0
check "the refusal names --force" has "Use --force"
check "the refused install does not build" test "$(builds)" -eq "$before"

# A failed --force build restores $wt back to the local-only commit so retry still checks ancestry.
FAKE_BUILD_FAILS=1 install --force
check "a failing forced build exits non-zero" test "$code" -ne 0
check "a failing forced build emits no installed_sha receipt" stdout_lacks "installed_sha="
check "a failing forced build restores the install worktree to its previous HEAD" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$local_sha"
check "a failing forced build releases the lock" test ! -e "$LOCK"
before="$(builds)"
install
check "retry without --force after a failed forced build is still refused" test "$code" -ne 0
check "retry refusal still names --force" has "Use --force"
check "retry refusal builds nothing" test "$(builds)" -eq "$before"

install --force
check "--force installs anyway" test "$code" -eq 0
check "--force built" test "$(builds)" -eq $((before + 1))
check "--force moved the worktree to origin/main" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$(git -C "$dir/proj" rev-parse origin/main)"

# Even if a killed run left $wt at origin/main while the state file still records an unmerged commit,
# a non-forced install still refuses.
printf '%s\n' "$local_sha" > "$STATE"
before="$(builds)"
install
check "an unmerged SHA in the recorded state file is still refused" test "$code" -ne 0
check "the recorded state refusal names --force" has "Use --force"
check "the recorded state refusal builds nothing" test "$(builds)" -eq "$before"
install --force
check "--force updates the recorded state file on success" test "$code" -eq 0 -a "$(cat "$STATE")" = "$(git -C "$dir/proj" rev-parse origin/main)"

# Removing $wt does not bypass the recorded state file guard.
printf '%s\n' "$local_sha" > "$STATE"
git -C "$dir/proj" worktree remove --force "$dir/install-main"
before="$(builds)"
install
check "absent worktree with unmerged recorded state is still refused" test "$code" -ne 0
check "absent worktree refusal names --force" has "Use --force"
check "absent worktree refusal builds nothing" test "$(builds)" -eq "$before"
check "absent worktree refusal does not recreate the worktree" test ! -e "$dir/install-main"
install --force
check "--force recreates an absent worktree and updates recorded state" test "$code" -eq 0 -a -d "$dir/install-main" -a "$(cat "$STATE")" = "$(git -C "$dir/proj" rev-parse origin/main)"

# An empty, corrupt, unknown, or unreadable state file fails closed unless --force is given.
before="$(builds)"
: > "$STATE"
install
check "an empty state file fails closed" test "$code" -ne 0
check "an empty state file refusal names --force" has "Use --force"
printf 'not-a-sha\n' > "$STATE"
install
check "a corrupt state file fails closed" test "$code" -ne 0
check "a corrupt state file refusal says corrupt" has "corrupt or unknown"
printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n' > "$STATE"
install
check "an unknown commit in the state file fails closed" test "$code" -ne 0
chmod 000 "$STATE"
install
check "an unreadable state file fails closed" test "$code" -ne 0
check "an unreadable state file refusal says could not be read" has "could not be read"
check "no corrupt or unreadable state check ran build.sh" test "$(builds)" -eq "$before"
install --force
check "--force recovers from an unreadable state file" test "$code" -eq 0 -a "$(cat "$STATE")" = "$(git -C "$dir/proj" rev-parse origin/main)"

# A symlinked state file pointing at a directory is unlinked and replaced with a regular file under
# --force, leaving the target directory untouched.
mkdir -p "$dir/state-target-dir"
rm -f "$STATE"
ln -s "$dir/state-target-dir" "$STATE"
install
check "a symlink-to-directory state file fails closed" test "$code" -ne 0
install --force
check "--force replaces a symlinked state file with a regular file" test "$code" -eq 0 -a -f "$STATE" -a ! -L "$STATE"
check "replacing a symlinked state file leaves the target directory empty" test -z "$(ls -A "$dir/state-target-dir")"

# A failing upgrade build leaves $wt at the previous installed commit and logs nothing.
prev_sha="$(git -C "$dir/install-main" rev-parse HEAD)"
push_other fifth
fifth_sha="$(git -C "$dir/other" rev-parse HEAD)"
lines="$(wc -l < "$dir/proj/.workstreams/installed.log" | tr -d ' ')"
FAKE_BUILD_FAILS=1 install
check "a failing build exits non-zero" test "$code" -ne 0
check "a failing build is not logged as installed" test "$(wc -l < "$dir/proj/.workstreams/installed.log" | tr -d ' ')" -eq "$lines"
check "a failing upgrade restores the install worktree to the previously installed commit" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$prev_sha"
check "a failing upgrade leaves the recorded state file unchanged" test "$(cat "$STATE")" = "$prev_sha"
check "a failing upgrade emits no installed_sha receipt" stdout_lacks "installed_sha="

# --require-ancestor: passes for ancestors (including freshly fetched origin/main commits), fails for
# non-ancestors and unknown commits, and is never bypassed by --force.
install --require-ancestor "$fifth_sha"
check "--require-ancestor passes for a freshly fetched origin/main commit" test "$code" -eq 0
check "--require-ancestor emits full-40-hex installed_sha" stdout_has_line "installed_sha=$fifth_sha"

push_other sixth
sixth_sha="$(git -C "$dir/other" rev-parse HEAD)"
install --require-ancestor="${fifth_sha:0:7}" --force
check "--require-ancestor=SHORT with --force succeeds for an ancestor" test "$code" -eq 0
check "--require-ancestor=SHORT installs latest origin/main" stdout_has_line "installed_sha=$sixth_sha"

install --force --require-ancestor "$first_sha"
check "--force before --require-ancestor succeeds for an ancestor" test "$code" -eq 0

before="$(builds)"
wt_before="$(git -C "$dir/install-main" rev-parse HEAD)"
install --require-ancestor "$local_sha"
check "--require-ancestor refuses a commit not on origin/main" test "$code" -ne 0
check "--require-ancestor refusal says not an ancestor" has "not an ancestor of origin/main"
check "--require-ancestor refusal builds nothing" test "$(builds)" -eq "$before"
check "--require-ancestor refusal leaves the worktree untouched" test "$(git -C "$dir/install-main" rev-parse HEAD)" = "$wt_before"

install --force --require-ancestor "$local_sha"
check "--force does NOT bypass --require-ancestor" test "$code" -ne 0
check "--force + unmerged --require-ancestor builds nothing" test "$(builds)" -eq "$before"

install --require-ancestor deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
check "--require-ancestor refuses an unknown commit SHA" test "$code" -ne 0
check "--require-ancestor unknown commit says why" has "not a known commit"
check "--require-ancestor unknown commit builds nothing" test "$(builds)" -eq "$before"

tree_sha="$(git -C "$dir/proj" rev-parse 'origin/main^{tree}')"
install --require-ancestor "$tree_sha"
check "--require-ancestor refuses a tree SHA (not a commit)" test "$code" -ne 0
check "--require-ancestor tree SHA builds nothing" test "$(builds)" -eq "$before"

# Concurrency and stale-lock handling.
before="$(builds)"
mkdir -p "$LOCK"
echo "$holder_pid" > "$LOCK/pid"
install
check "a live install-main lock refuses a concurrent run" test "$code" -ne 0
check "a live lock refusal says another install-main run is active" has "another install-main run is active"
check "a live lock refusal builds nothing" test "$(builds)" -eq "$before"
check "a live lock is left in place" test -d "$LOCK" -a "$(cat "$LOCK/pid")" = "$holder_pid"

# A symlinked BELLHOP_INSTALL_WORKTREE leaf shares the physical target's lock and state file.
ln -s "$dir/install-main" "$dir/wt-symlink"
BELLHOP_INSTALL_WORKTREE="$dir/wt-symlink" install
check "a symlinked worktree leaf collides with the physical target's live lock" test "$code" -ne 0
check "symlinked leaf lock collision builds nothing" test "$(builds)" -eq "$before"
check "symlinked leaf creates no separate lock dir" test ! -e "$dir/.wt-symlink.lock"
rm -rf "$LOCK"
printf '%s\n' "$local_sha" > "$STATE"
BELLHOP_INSTALL_WORKTREE="$dir/wt-symlink" install
check "a symlinked worktree leaf shares the physical target's state file" test "$code" -ne 0
check "symlinked leaf state refusal names --force" has "Use --force"
BELLHOP_INSTALL_WORKTREE="$dir/wt-symlink" install --force
check "symlinked leaf --force updates the physical state file" test "$code" -eq 0 -a "$(cat "$STATE")" = "$(git -C "$dir/proj" rev-parse origin/main)"
check "symlinked leaf creates no separate state file" test ! -e "$dir/.wt-symlink.installed-sha"
before="$(builds)"
mkdir -p "$LOCK"
echo "$holder_pid" > "$LOCK/pid"

# If ps itself fails, treat the lock holder as live (fail closed).
mkdir -p "$dir/fake-ps-fail"
printf '#!/bin/bash\nexit 1\n' > "$dir/fake-ps-fail/ps"
chmod +x "$dir/fake-ps-fail/ps"
echo "$other_pid" > "$LOCK/pid"
PATH="$dir/fake-ps-fail:$PATH" install
check "a failing ps fails closed and respects the lock" test "$code" -ne 0
check "a failing ps builds nothing" test "$(builds)" -eq "$before"
check "a failing ps leaves the lock intact" test -d "$LOCK"

# Stale lock (dead pid) is taken over and cleaned up.
echo "$dead_pid" > "$LOCK/pid"
install
check "a stale lock with a dead pid is taken over" test "$code" -eq 0
check "a stale lock takeover is reported" has "Removing the install-main lock left by a finished run"
check "the lock is removed after a stale takeover" test ! -e "$LOCK"

# Stale lock (reused pid running an unrelated process) is taken over.
mkdir -p "$LOCK"
echo "$other_pid" > "$LOCK/pid"
install
check "a lock held by a reused non-install-main pid is taken over" test "$code" -eq 0
check "the reused-pid lock is removed after success" test ! -e "$LOCK"

# Fresh pidless lock is respected; old pidless lock is taken over.
before="$(builds)"
mkdir -p "$LOCK"
install
check "a fresh pidless lock is respected" test "$code" -ne 0
check "a fresh pidless lock builds nothing" test "$(builds)" -eq "$before"
check "a fresh pidless lock is left in place" test -d "$LOCK"
touch -t 200001010000 "$LOCK"
install
check "an old pidless lock is taken over" test "$code" -eq 0
check "an old pidless lock is removed after success" test ! -e "$LOCK"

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

# Strict CLI argument parsing: unknown options, extra args, duplicates, and malformed SHAs exit 2.
before="$(builds)"
install --bogus
check "an unknown option is a usage error" test "$code" -eq 2
install extra
check "an extra positional argument is a usage error" test "$code" -eq 2
install --force extra
check "an extra positional argument after --force is a usage error" test "$code" -eq 2
install --force --force
check "duplicate --force is a usage error" test "$code" -eq 2
install --require-ancestor
check "--require-ancestor without a value is a usage error" test "$code" -eq 2
install --require-ancestor ""
check "--require-ancestor with an empty value is a usage error" test "$code" -eq 2
install --require-ancestor=
check "--require-ancestor= with an empty value is a usage error" test "$code" -eq 2
install --require-ancestor --force
check "--require-ancestor taking a flag as its value is a usage error" test "$code" -eq 2
install --require-ancestor not-a-sha
check "--require-ancestor with non-hex input is a usage error" test "$code" -eq 2
install --require-ancestor abc123
check "--require-ancestor with too-short hex is a usage error" test "$code" -eq 2
install --require-ancestor "$first_sha" --require-ancestor "$second_sha"
check "duplicate --require-ancestor is a usage error" test "$code" -eq 2

# Invalid BELLHOP_INSTALL_WORKTREE values (dot paths, main checkout, or a symlink to main) exit 2
# without modifying the main checkout.
ln -s "$dir/proj" "$dir/proj-link"
BELLHOP_INSTALL_WORKTREE=. install
check "BELLHOP_INSTALL_WORKTREE=. is rejected with exit 2" test "$code" -eq 2
BELLHOP_INSTALL_WORKTREE=.. install
check "BELLHOP_INSTALL_WORKTREE=.. is rejected with exit 2" test "$code" -eq 2
BELLHOP_INSTALL_WORKTREE="$dir/proj" install
check "BELLHOP_INSTALL_WORKTREE pointing at main checkout is rejected with exit 2" test "$code" -eq 2
BELLHOP_INSTALL_WORKTREE="$dir/proj-link" install
check "BELLHOP_INSTALL_WORKTREE symlink to main checkout is rejected with exit 2" test "$code" -eq 2
check "rejected worktree paths leave main checkout on branch main" test "$(git -C "$dir/proj" symbolic-ref --short HEAD)" = main
check "no usage error ran build.sh" test "$(builds)" -eq "$before"

[ "$fail" -eq 0 ] && echo "install-main tests passed"
exit "$fail"
