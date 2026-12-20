#!/usr/bin/env bash
# Local verification for the checkout it runs in:
#   1. release build from a fresh build path, failing on any compiler warning
#   2. scripts/test.sh (everything) under throwaway homes, RUNS times; a run whose log has no
#      "Test run with N tests ... passed" line fails the gate
#   3. a snapshot render from that release binary (`Bellhop --snapshot`), listing images that are
#      new or stale against docs/screens. Changed images are for you to open and look at.
#
#   scripts/gate.sh [--out NEW_DIR] [--runs N] [--post-status]     NEW_DIR defaults to a new temp dir; N is 1 to 999, default 1
#
# The release build uses its own build path because SwiftPM prints a warning only when it
# compiles the file, so a cached .build can hide warnings. Expect a full release compile.
# In a sandboxed agent that blocks SwiftPM's nested sandbox, set BELLHOP_SWIFTPM_FLAGS=--disable-sandbox.
# Exit 0 only when every step passed. Logs and renders stay in NEW_DIR. It must not exist yet, or be
# empty, with or without --post-status: SwiftPM prints a warning only when it compiles a file, so a rerun
# into an old NEW_DIR (and the release build in it) reports 0 warnings for code that has them.
#
# Use --post-status while live protection requires `local-gate`, during transition or rollback.
# It records `success` on HEAD once every step passed, or `failure` naming the step that failed.
# A step cut short by Ctrl-C or SIGTERM, status 130 or 143, posts nothing and exits with it.
# A status describes one commit, so the run refuses (exit 2, before anything is built) when
# `git status` prints anything or cannot run, when --out (or TMPDIR, with no --out) is inside the
# checkout (its logs would count as changes), and when a test seam is set without the fake gh. It posts no `success` (exit 1) when
# HEAD moved or the tree got unclean while it ran. Run it in a clean checkout of the exact commit to
# merge. The repository comes from `gh repo view`, so gh must be logged in. A run that was asked to
# post and could not exits 1 even when every step passed.
#
# Test seams (scripts/test-gate.sh only, never with a real post): BELLHOP_GATE_SWIFT (default swift),
# BELLHOP_GATE_TEST (default scripts/test.sh) and BELLHOP_GATE_GH (default gh). The test command gets
# BELLHOP_TEST_HOMES_PROVIDED=1 and the four homes.
set -euo pipefail

usage() { echo "Usage: scripts/gate.sh [--out NEW_DIR] [--runs N] [--post-status]   (NEW_DIR must not exist yet, or be empty)" >&2; exit 2; }
abs() { case "$1" in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
out="" runs=1 post_status=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] || usage
           # An empty value, or another option, would take the place of the directory.
           case "$2" in ''|--*) echo "--out needs a directory, not \"$2\"" >&2; exit 2 ;; esac
           out="$(abs "$2")"; shift 2 ;;
    --runs) [ $# -ge 2 ] || usage
            runs="$2"; shift 2 ;;
    --post-status) post_status=1; shift ;;
    *) usage ;;
  esac
done
# No leading zero: the loop below reads RUNS as arithmetic, where "00" is zero runs (the test stage
# would be skipped) and "08" is an error.
case "$runs" in [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) echo "--runs needs a number from 1 to 999" >&2; exit 2 ;; esac
# BELLHOP_GATE_SWIFT and BELLHOP_GATE_TEST replace the real build and tests, so a status posted over
# them would vouch for a commit that was never built or tested. Only a fake gh makes that harmless.
if [ "$post_status" -eq 1 ] && [ -z "${BELLHOP_GATE_GH:-}" ] \
   && { [ -n "${BELLHOP_GATE_SWIFT:-}" ] || [ -n "${BELLHOP_GATE_TEST:-}" ]; }; then
  echo "--post-status: BELLHOP_GATE_SWIFT and BELLHOP_GATE_TEST are test seams, and test seams cannot be combined with a real status post" >&2
  exit 2
fi
cd "$(dirname "$0")/.."
# `--untracked-files=normal` keeps a caller's status.showUntrackedFiles=no from hiding new files.
tree_status() { git status --porcelain --untracked-files=normal; }
if tree="$(tree_status)"; then tree_known=1; else tree_known=0; fi
# HEAD is read here, before anything is created, so a repository whose HEAD cannot be read is refused
# with nothing left behind, with or without --post-status.
head="$(git rev-parse HEAD)" || {
  echo "could not read HEAD (git rev-parse HEAD failed): run the gate in a git checkout that has a commit" >&2
  exit 2; }
if [ "$post_status" -eq 1 ]; then
  # Checked before the output directory exists, so a refusal leaves nothing behind. A git that cannot
  # say is not a clean tree.
  [ "$tree_known" -eq 1 ] || { echo "--post-status could not inspect the working tree (git status failed)" >&2; exit 2; }
  [ -z "$tree" ] || {
    echo "--post-status needs a clean tree (git status --porcelain must print nothing): a status describes one commit. Commit or remove the changes, then run again." >&2
    exit 2; }
fi
swift_cmd="${BELLHOP_GATE_SWIFT:-swift}"
test_cmd="${BELLHOP_GATE_TEST:-scripts/test.sh}"
gh_cmd="${BELLHOP_GATE_GH:-gh}"

# The output directory is decided before anything is created, so a refusal leaves nothing behind. It must
# be new or empty (a rerun into an old release build says "0 warnings" whatever the code does, and old
# renders and logs would pass for new ones). With --post-status it must also lie outside the checkout,
# whose logs would count as changes to the commit the status names.
# Prints the nearest existing ancestor of $1 (or $1 itself) as a physical path. Fails when that is not a
# directory, or when a `.` or `..` comes below it: neither says where a mkdir would put the directory.
nearest_dir() {
  local p="$1" rest=""
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  while [ ! -e "$p" ] && [ ! -L "$p" ]; do rest="/${p##*/}$rest"; p="${p%/*}"; [ -n "$p" ] || p=/; done
  [ -d "$p" ] || return 1
  case "$rest/" in */./*|*/../*) return 1 ;; esac
  (cd -P "$p" && pwd -P)
}
# Is the existing directory $1 the checkout, or somewhere below it? Compared by identity at every level,
# so a symlink, or a differently cased spelling on a case-insensitive volume, cannot hide it.
inside_checkout() {
  local d="$1"
  while :; do
    [ "$d" -ef . ] && return 0
    [ "$d" = / ] && return 1
    d="${d%/*}"; [ -n "$d" ] || d=/
  done
}
if [ -n "$out" ]; then
  if [ -e "$out" ] || [ -L "$out" ]; then
    [ -d "$out" ] || { echo "--out $out exists and is not a directory: use a new, empty directory" >&2; exit 2; }
    # -H follows a symlink given as --out; find prints the path, so a file named with a newline shows up.
    listing="$(find -H "$out" -mindepth 1 -maxdepth 1 -print -quit)" || {
      echo "--out $out cannot be read: use a new, empty directory" >&2; exit 2; }
    [ -z "$listing" ] || {
      echo "--out $out is not empty: use a new, empty directory (old logs and an old release build in it can hide warnings)" >&2
      exit 2; }
  fi
  anc="$(nearest_dir "$out")" || {
    echo "--out $out runs through something that is not a directory, or uses . or .. below what exists: use a new, empty directory" >&2
    exit 2; }
else
  base="${TMPDIR:-/tmp}"
  [ -d "$base" ] || { echo "TMPDIR ($base) is not a directory, and no --out was given" >&2; exit 2; }
  anc="$(cd -P "$base" && pwd -P)"
fi
if [ "$post_status" -eq 1 ] && inside_checkout "$anc"; then
  if [ -n "$out" ]; then
    echo "--post-status needs --out outside the checkout (its logs would count as changes): $out" >&2
  else
    echo "--post-status needs TMPDIR outside the checkout (the output directory is made under it, and its logs would count as changes): $base" >&2
  fi
  exit 2
fi
[ -n "$out" ] || out="$(mktemp -d "$base/bellhop-gate.XXXXXX")"
mkdir -p "$out"
# A `..` after a symlink means one directory to the shell and another to the kernel, so such a path is
# written out physically; any other keeps the spelling it was given.
case "$out/" in */../*) out="$(cd -P "$out" && pwd -P)" ;; *) out="$(cd "$out" && pwd)" ;; esac
read -r -a swiftpm <<<"${BELLHOP_SWIFTPM_FLAGS:-}"

dirty=""
if [ "$tree_known" -ne 1 ]; then dirty=" + working tree unknown (git status failed)"
elif [ -n "$tree" ]; then dirty=" + uncommitted changes"; fi
echo "Gate for $head$dirty; logs in $out"

# Records the result as the `local-gate` commit status on $head. Prints why and returns 1 when it cannot.
post_result() { # STATE DESCRIPTION
  local state="$1" description="$2" repo why
  # gh keeps this script's whole environment, unlike the test command: it finds its login through
  # GH_TOKEN or its config directory under the real HOME, and cannot post without one. Nothing here
  # prints the environment, and only gh's own error text is shown.
  # GitHub rejects a description over 140 characters. Each one here is fixed text plus a few small
  # numbers (run counts of up to three digits, a test count of up to 11 characters), and
  # scripts/test-gate.sh checks the length of every one it posts.
  if repo="$("$gh_cmd" repo view --json nameWithOwner --jq .nameWithOwner 2>"$out/gh-error.log")" \
     && "$gh_cmd" api -X POST "repos/$repo/statuses/$head" -f state="$state" -f context=local-gate \
          -f description="$description" >/dev/null 2>"$out/gh-error.log"; then
    echo "posted local-gate $state for ${head:0:7}"
    return 0
  fi
  why="$(sed -n '1,3p' "$out/gh-error.log" | tr '\n' ' ')"
  echo "FAIL could not post the local-gate $state status: ${why:-gh gave no reason}"
  return 1
}

# Ends the run for a failed step. With --post-status it first posts a failure naming the step, best
# effort: a problem posting is reported but never replaces the step's own failure. STATUS is the
# failed command's exit status, when it has one.
fail_gate() { # STEP [STATUS]
  if [ "$post_status" -eq 1 ]; then
    # Ctrl-C or a kill says nothing about the commit, so it posts nothing and passes its status on.
    case "${2:-}" in 130|143) echo "interrupted (exit $2): not posting a status"; exit "$2" ;; esac
    post_result failure "gate.sh: $1" || true
  fi
  exit 1
}

echo "== release build (fresh build path)"
rc=0
"$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} >"$out/release.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  tail -n 30 "$out/release.log"; echo "FAIL release build"; fail_gate "release build failed" "$rc"
fi
if grep -E 'warning: ' "$out/release.log" >"$out/warnings.txt"; then
  warnings="$(wc -l <"$out/warnings.txt" | tr -d ' ')"
  cat "$out/warnings.txt"; echo "FAIL $warnings release warning(s)"; fail_gate "release build has $warnings warning(s)"
fi
echo "ok   0 warnings"

count_line="" tests="" ran=0
for ((run = 1; run <= runs; run++)); do
  home="$out/run-$run/home"
  mkdir -p "$home/bellhop" "$home/codex"
  echo "== $test_cmd ($run of $runs), temp home $home"
  # BELLHOP_TEST_HOMES_PROVIDED tells test.sh to use these homes, kept under $out, instead of making its own.
  # -u: a floor or seam inherited from the caller must not weaken the gate's test run.
  rc=0
  env -u BELLHOP_TEST_MIN_TESTS -u BELLHOP_TEST_SWIFT -u BELLHOP_TEST_STAGE_DIR \
      -u BELLHOP_TEST_MOUNT -u BELLHOP_TEST_DETACH -u BELLHOP_TEST_RM -u BELLHOP_TEST_BLOCKING_LIST BELLHOP_TEST_HOMES_PROVIDED=1 HOME="$home" CFFIXED_USER_HOME="$home" BELLHOP_HOME="$home/bellhop" CODEX_HOME="$home/codex" \
      "$test_cmd" >"$out/test-$run.log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    tail -n 40 "$out/test-$run.log"; echo "FAIL $test_cmd run $run (log: $out/test-$run.log)"; fail_gate "tests failed (run $run of $runs)" "$rc"
  fi
  # A positive count as Swift Testing prints it, plain digits ("4683") or comma-grouped ("4,683"), at
  # most 11 characters. "0", "04683", a lone comma or a long run of digits is not a count the status
  # could vouch for. test.sh runs `swift test` as two processes, each with its own count line, so the
  # run's count is the sum of every passing count line.
  count_lines="$(grep -Eo 'Test run with ([1-9][0-9]{0,8}|[1-9][0-9]{0,2}(,[0-9]{3}){1,2}) tests?[^.]*passed' "$out/test-$run.log" || true)"
  [ -n "$count_lines" ] || {
    tail -n 40 "$out/test-$run.log"
    echo "FAIL $test_cmd run $run printed no \"Test run with N tests ... passed\" line (log: $out/test-$run.log)"
    fail_gate "tests printed no pass count (run $run of $runs)"; }
  tests="" total=0 lines=0
  while IFS= read -r line; do
    echo "ok   $line"
    n="${line#Test run with }"; n="${n%% *}"
    count_line="$line"; tests="$n"; total=$((total + 10#${n//,/})); lines=$((lines + 1))
  done <<<"$count_lines"
  # One line is shown as printed; several are added up.
  [ "$lines" -eq 1 ] || tests="$total"
  ran=$((ran + 1))
done

echo "== snapshots"
rc=0
bin="$("$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} --show-bin-path)" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FAIL could not find the release binary (swift build --show-bin-path)"; fail_gate "snapshot render failed (no release binary)" "$rc"
fi
shots="$out/snapshots"
# Only ever `--snapshot DIR`: any other launch starts a second live island.
rc=0
"$bin/Bellhop" --snapshot "$shots" >"$out/snapshots.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  tail -n 20 "$out/snapshots.log"; echo "FAIL snapshot render (log: $out/snapshots.log)"; fail_gate "snapshot render failed" "$rc"
fi
pngs() { find "$1" -maxdepth 1 -name '*.png' -exec basename {} \; | sort; }
[ -d "$shots" ] || { echo "FAIL snapshot render produced no PNGs (it made no $shots)"; fail_gate "snapshot render produced no PNGs"; }
pngs "$shots" >"$out/rendered.txt"
[ -s "$out/rendered.txt" ] || { echo "FAIL snapshot render produced no PNGs"; fail_gate "snapshot render produced no PNGs"; }
[ -d docs/screens ] || { echo "FAIL docs/screens is missing, so the renders cannot be compared"; fail_gate "docs/screens is missing"; }
pngs docs/screens >"$out/committed.txt"
echo "$(wc -l <"$out/rendered.txt" | tr -d ' ') images rendered to $shots"
comm -23 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/NEW    /'
comm -13 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/STALE  /'
echo "Open the NEW images and every image the change could affect (see the bellhop-snapshots skill)."
# A pass vouches for the tests it counted, so at least one counted run has to exist.
{ [ "$ran" -ge 1 ] && [ -n "$count_line" ]; } || { echo "FAIL no test run reported a count"; fail_gate "no test run reported a count"; }
if [ "$post_status" -eq 1 ]; then
  # The status names $head, so `success` is posted only if the run left that commit checked out and clean.
  now="$(git rev-parse HEAD)" || {
    echo "FAIL could not read HEAD after the run (git rev-parse failed): not posting a status"; exit 1; }
  [ "$now" = "$head" ] || {
    echo "FAIL HEAD moved during the run (started on ${head:0:7}, now ${now:0:7}): not posting a status"; exit 1; }
  tree="$(tree_status)" || {
    echo "FAIL could not inspect the working tree after the run (git status failed): not posting a status"; exit 1; }
  [ -z "$tree" ] || {
    echo "FAIL the run left uncommitted changes: not posting a status"
    printf '%s\n' "$tree" | sed -n '1,5p' | sed 's/^/     /'
    exit 1; }
  # tests is the last run's count: N as printed (plain digits, or comma-grouped) for one count line,
  # plain digits for the sum of several.
  post_result success "gate.sh: release 0 warnings, $tests tests, snapshots rendered" || exit 1
fi
echo "PASS $head$dirty"
