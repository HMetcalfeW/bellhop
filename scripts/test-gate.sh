#!/usr/bin/env bash
# Tests scripts/gate.sh against a fake swift, a fake test command and a fake gh. Never builds or
# launches the app, and never reaches GitHub: every run gets the fake gh, with or without --post-status,
# and a stub gh and swift sit first on PATH, so even a regression cannot reach the real ones.
set -euo pipefail
# The throwaway repo's commit must not pick up the owner's signing, hooks or identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
# Runs nested inside test.sh and gate.sh, which export these; gate.sh reads some of them.
unset BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS BELLHOP_TEST_SWIFT \
      BELLHOP_TEST_STAGE_DIR BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM BELLHOP_TEST_BLOCKING_LIST \
      BELLHOP_SWIFTPM_FLAGS BELLHOP_GATE_SWIFT BELLHOP_GATE_TEST BELLHOP_GATE_GH
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/gate.sh"
real_git="$(command -v git)"
interp=bash  # runs gate.sh; the regression checks below also run it under /bin/bash (3.2 on a Mac)

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-gate-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd)"  # same spelling as gate.sh prints (TMPDIR may end in a slash)
fakes="$dir/fakes"
mkdir -p "$fakes/bin" "$fakes/shim" "$fakes/gitshim"

# Fake Bellhop: renders FAKE_SHOTS (space separated names) into the --snapshot dir, or fails. It exits
# FAKE_RENDER_EXIT when that is set, and exits 0 without making the directory when FAKE_RENDER_NO_DIR is.
cat > "$fakes/bin/Bellhop" <<'STUB'
#!/bin/bash
echo "Bellhop $*" >> "$FAKE_DIR/bellhop.log"
[ "${1:-}" = --snapshot ] && [ -n "${2:-}" ] || { echo "launched without --snapshot DIR" >&2; exit 9; }
[ -z "${FAKE_RENDER_FAILS:-}" ] || { echo "render failed" >&2; exit 134; }
[ -z "${FAKE_RENDER_EXIT:-}" ] || exit "$FAKE_RENDER_EXIT"
[ -z "${FAKE_RENDER_NO_DIR:-}" ] || exit 0
mkdir -p "$2"
for n in $FAKE_SHOTS; do : > "$2/$n"; done
STUB
# Fake swift: logs its args; build prints FAKE_BUILD_OUTPUT and fails when FAKE_BUILD_FAILS is set, or
# exits FAKE_BUILD_EXIT. With FAKE_BUILD_WARNS_ONCE it prints a compiler warning the first time it builds
# into a build path and none after that, as SwiftPM does (it warns only when it compiles a file). The
# --show-bin-path lookup fails when FAKE_BINPATH_FAILS is set, or exits FAKE_BINPATH_EXIT.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/swift.log"
case " $* " in
  *" --show-bin-path "*) [ -z "${FAKE_BINPATH_EXIT:-}" ] || exit "$FAKE_BINPATH_EXIT"
                         [ -z "${FAKE_BINPATH_FAILS:-}" ] || { echo "error: no manifest" >&2; exit 1; }
                         echo "$FAKE_DIR/fakes/bin" ;;
  *) if [ -n "${FAKE_BUILD_WARNS_ONCE:-}" ]; then
       bp=""; prev=""; for a in "$@"; do [ "$prev" = --build-path ] && bp="$a"; prev="$a"; done
       if [ -n "$bp" ] && [ ! -e "$bp/compiled" ]; then
         mkdir -p "$bp"; : > "$bp/compiled"; echo "Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used"
       fi
     fi
     echo "${FAKE_BUILD_OUTPUT:-Build complete!}"; [ -z "${FAKE_BUILD_EXIT:-}" ] || exit "$FAKE_BUILD_EXIT"
     [ -z "${FAKE_BUILD_FAILS:-}" ] ;;
esac
STUB
# Fake test command: records the homes it was given, prints no count line when FAKE_TEST_NO_COUNT is
# set, prints FAKE_TEST_LINE verbatim as its count line when that is set (to feed it a line copied from
# a real run), otherwise reports FAKE_TEST_COUNT tests (default 7), and fails when FAKE_TEST_FAILS is set or on the
# run numbered FAKE_TEST_FAILS_ON_RUN, or exits FAKE_TEST_EXIT. FAKE_TEST_COMMIT_IN=DIR makes an empty
# commit in the repo at DIR, and FAKE_TEST_LEAVE_FILE_IN=DIR leaves FAKE_TEST_LEAVE_COUNT (default 1)
# new files there, as a test run that changes the checkout would.
cat > "$fakes/test.sh" <<'STUB'
#!/bin/bash
echo "HOME=$HOME BELLHOP_HOME=$BELLHOP_HOME CODEX_HOME=$CODEX_HOME CFFIXED_USER_HOME=$CFFIXED_USER_HOME PROVIDED=${BELLHOP_TEST_HOMES_PROVIDED:-} MIN=${BELLHOP_TEST_MIN_TESTS:-} SEAMS=${BELLHOP_TEST_SWIFT:-}${BELLHOP_TEST_STAGE_DIR:-}${BELLHOP_TEST_BLOCKING_LIST:-}" >> "$FAKE_DIR/test.log"
[ -z "${FAKE_TEST_COMMIT_IN:-}" ] || git -C "$FAKE_TEST_COMMIT_IN" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m moved
if [ -n "${FAKE_TEST_LEAVE_FILE_IN:-}" ]; then
  i=1; while [ "$i" -le "${FAKE_TEST_LEAVE_COUNT:-1}" ]; do : > "$FAKE_TEST_LEAVE_FILE_IN/leftover-$i.txt"; i=$((i + 1)); done
fi
if [ -n "${FAKE_TEST_LINE:-}" ]; then printf '%s\n' "$FAKE_TEST_LINE"
elif [ -n "${FAKE_TEST_FAILED_COUNT:-}" ]; then echo "Test run with 7 tests in 2 suites failed after 0.1 seconds with 1 issue."
elif [ -z "${FAKE_TEST_NO_COUNT:-}" ]; then echo "Test run with ${FAKE_TEST_COUNT:-7} tests in 2 suites passed after 0.1 seconds."; fi
[ -z "${FAKE_TEST_EXIT:-}" ] || exit "$FAKE_TEST_EXIT"
[ "$(wc -l < "$FAKE_DIR/test.log" | tr -d ' ')" != "${FAKE_TEST_FAILS_ON_RUN:-0}" ] && [ -z "${FAKE_TEST_FAILS:-}" ]
STUB
# Fake gh: logs every call (with the HOME it ran under and whether GH_TOKEN was set, never the token),
# and accepts only the two calls gate.sh makes, in the real syntax:
#   gh repo view --json nameWithOwner --jq .nameWithOwner
#   gh api -X POST repos/OWNER/REPO/statuses/SHA -f state=S -f context=C -f description=D
# Anything else exits 97. A call from outside the checkout under test ($FAKE_GH_CWD) exits 96, because
# the real gh names the repository from its working directory. FAKE_GH_REPO_FAILS fails the lookup and
# FAKE_GH_POST_FAILS fails the post; FAKE_GH_SILENT_FAILS fails the lookup without saying why.
# An accepted post is recorded as one line in gh-posts.log.
cat > "$fakes/gh" <<'STUB'
#!/bin/bash
echo "[HOME=$HOME GH_TOKEN=${GH_TOKEN:+set}] $*" >> "$FAKE_DIR/gh.log"
[ "$PWD" -ef "$FAKE_GH_CWD" ] || { echo "fake gh: called from $PWD, not from the checkout under test" >&2; exit 96; }
if [ "$*" = "repo view --json nameWithOwner --jq .nameWithOwner" ]; then
  [ -z "${FAKE_GH_SILENT_FAILS:-}" ] || exit 1
  [ -z "${FAKE_GH_REPO_FAILS:-}" ] || { echo "gh: HTTP 401: Bad credentials" >&2; exit 1; }
  echo example-owner/example-repo
  exit 0
fi
[ "${1:-}" = api ] || { echo "fake gh: unexpected arguments: $*" >&2; exit 97; }
shift
method="" endpoint="" state="" context="" description=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) [ $# -ge 2 ] || exit 97; method="$2"; shift 2 ;;
    -f) [ $# -ge 2 ] || exit 97
        case "$2" in
          state=*) state="${2#state=}" ;;
          context=*) context="${2#context=}" ;;
          description=*) description="${2#description=}" ;;
          *) echo "fake gh: unknown field $2" >&2; exit 97 ;;
        esac
        shift 2 ;;
    -*) echo "fake gh: unknown flag $1" >&2; exit 97 ;;
    *) [ -z "$endpoint" ] || exit 97; endpoint="$1"; shift ;;
  esac
done
case "$method $endpoint" in
  "POST repos/example-owner/example-repo/statuses/"?*) ;;
  *) echo "fake gh: unexpected api call: $method $endpoint" >&2; exit 97 ;;
esac
[ -n "$state" ] && [ -n "$context" ] && [ -n "$description" ] || { echo "fake gh: a field is missing" >&2; exit 97; }
if [ -n "${FAKE_GH_POST_FAILS:-}" ]; then
  echo '{"message":"Resource not accessible by personal access token"}'
  echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2
  exit 1
fi
echo "$method $endpoint state=$state context=$context description=$description" >> "$FAKE_DIR/gh-posts.log"
echo '{"id":1}'
STUB
# Stubs for the real gh and swift, first on PATH for every run: a run that falls through the seams
# lands here and fails, instead of reaching GitHub or a build. The call is logged to leak.log (checked
# at the end of the whole test) and to leak-run.log (cleared before each run).
for tool in gh swift; do
  cat > "$fakes/shim/$tool" <<'STUB'
#!/bin/bash
echo "$(basename "$0") $*" | tee -a "$FAKE_DIR/leak.log" >> "$FAKE_DIR/leak-run.log"
exit 99
STUB
done
# Fake git, put on PATH only when a test asks (FAKE_PATH_PREFIX): the real git, except that `status`
# fails the way an unreadable index does (exit 128, no output) from the FAKE_GIT_STATUS_FAILS_FROM-th
# status call of the run on (default: the first), and `rev-parse` the same from the
# FAKE_GIT_REVPARSE_FAILS_FROM-th call (default: never). Each call is logged with its arguments in
# git-status.log or git-rev-parse.log.
cat > "$fakes/gitshim/git" <<'STUB'
#!/bin/bash
case "${1:-}" in
  status) kind=status; from="${FAKE_GIT_STATUS_FAILS_FROM:-1}" ;;
  rev-parse) kind=rev-parse; from="${FAKE_GIT_REVPARSE_FAILS_FROM:-99999}" ;;
  *) kind="" ;;
esac
if [ -n "$kind" ]; then
  echo "$*" >> "$FAKE_DIR/git-$kind.log"
  if [ "$(wc -l < "$FAKE_DIR/git-$kind.log" | tr -d ' ')" -ge "$from" ]; then
    echo "fatal: unable to read the index (fake)" >&2; exit 128
  fi
fi
exec "$FAKE_REAL_GIT" "$@"
STUB
chmod +x "$fakes"/swift "$fakes"/test.sh "$fakes"/gh "$fakes"/bin/Bellhop "$fakes"/shim/* "$fakes"/gitshim/git

fail=0
out=""
code=0

# run ARGS... : fresh state; runs gate.sh through $interp with the fakes, output dir $dir/out (none when
# FAKE_NO_OUT is set, so the default under TMPDIR applies). The fake
# swift, test command and gh are the seams unless SEAM_SWIFT, SEAM_TEST or SEAM_GH is set to something
# else (empty means the seam is not set at all).
run() {
  rm -rf "$dir/out" "$dir"/{swift.log,test.log,bellhop.log,gh.log,gh-posts.log,git-status.log,git-rev-parse.log,leak-run.log}
  code=0
  local outarg
  outarg=(--out "$dir/out")
  [ -z "${FAKE_NO_OUT:-}" ] || outarg=()
  out="$(FAKE_DIR="$dir" FAKE_SHOTS="${FAKE_SHOTS-0-idle-notch.png zz-brand-new.png}" \
    FAKE_GH_CWD="$(dirname "$SCRIPT")/.." FAKE_REAL_GIT="$real_git" \
    BELLHOP_GATE_SWIFT="${SEAM_SWIFT-$fakes/swift}" BELLHOP_GATE_TEST="${SEAM_TEST-$fakes/test.sh}" \
    BELLHOP_GATE_GH="${SEAM_GH-$fakes/gh}" \
    PATH="$fakes/shim:${FAKE_PATH_PREFIX:+$FAKE_PATH_PREFIX:}$PATH" \
    "$interp" "$SCRIPT" ${outarg[@]+"${outarg[@]}"} "$@" 2>&1)" || code=$?
}

check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $(head -n 12 <<<"$out")"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
ran_tests() { if [ -f "$dir/test.log" ]; then wc -l < "$dir/test.log" | tr -d ' '; else echo 0; fi; }
gh_calls() { if [ -f "$dir/gh.log" ]; then wc -l < "$dir/gh.log" | tr -d ' '; else echo 0; fi; }
gh_posts() { if [ -f "$dir/gh-posts.log" ]; then wc -l < "$dir/gh-posts.log" | tr -d ' '; else echo 0; fi; }
# posted_as STATE DESCRIPTION: exactly one status was posted, for $sha, in the local-gate context, and
# its description fits GitHub's 140 characters.
# shellcheck disable=SC2329
posted_as() {
  [ "$(gh_posts)" -eq 1 ] &&
    [ "$(cat "$dir/gh-posts.log")" = "POST repos/example-owner/example-repo/statuses/$sha state=$1 context=local-gate description=$2" ] &&
    [ "$(description_length)" -le 140 ]
}
# shellcheck disable=SC2329
description_length() { local d; d="$(sed -n 's/^.* description=//p' "$dir/gh-posts.log")"; echo "${#d}"; }
# shellcheck disable=SC2329
description_fits() { [ "$(description_length)" -gt 0 ] && [ "$(description_length)" -le 140 ]; }
# A run that stopped before building: no swift, test, render or gh call (fake or stub), and no output directory.
# shellcheck disable=SC2329
nothing_ran() { [ ! -e "$dir/swift.log" ] && [ ! -e "$dir/test.log" ] && [ ! -e "$dir/bellhop.log" ] && [ ! -e "$dir/gh.log" ] && [ ! -e "$dir/leak-run.log" ] && [ ! -e "$dir/out" ]; }
# No gh at all in this run: neither the fake nor the stub that stands in for the real one was called.
# shellcheck disable=SC2329
no_gh_reached() { [ ! -e "$dir/gh.log" ] && [ ! -e "$dir/leak-run.log" ]; }
# A refusal: exit 2, and nothing ran.
# shellcheck disable=SC2329
refused() { [ "$code" -eq 2 ] && nothing_ran; }
# shellcheck disable=SC2329
differs() { ! cmp -s "$1" "$2"; }
# A step cut short by a signal: the run exits with that status and never calls gh.
# shellcheck disable=SC2329
cut_short() { [ "$code" -eq "$1" ] && [ "$(gh_calls)" -eq 0 ]; }
# Every `git status` the run made asked for untracked files explicitly.
# shellcheck disable=SC2329
asks_for_untracked_normal() { [ -s "$dir/git-status.log" ] && ! grep -qv -e '^status --porcelain --untracked-files=normal$' "$dir/git-status.log"; }
# shellcheck disable=SC2016  # the inner shell expands it
bash_version() { "$1" -c 'echo "$BASH_VERSION"'; }

# The dirty flag in the header counts untracked files. gate.sh runs in a throwaway repo so the
# real checkout is never touched.
repo="$dir/repo"
mkdir -p "$repo/scripts" "$repo/docs/screens"
cp "$SCRIPT" "$repo/scripts/gate.sh"
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m init
SCRIPT="$repo/scripts/gate.sh"
run
check "a clean checkout has no dirty suffix" lacks "uncommitted changes"
: > "$repo/untracked.txt"
run
check "an untracked file marks the gate dirty" has "+ uncommitted changes"
rm "$repo/untracked.txt"
echo edit >> "$repo/scripts/gate.sh"
run
check "a tracked edit marks the gate dirty" has "+ uncommitted changes"
SCRIPT="$PWD/scripts/gate.sh"

# Everything passes.
run
check "all green exits 0" test "$code" -eq 0
check "all green prints PASS" has "PASS "
check "release build uses a fresh build path" grep -q -- "build -c release --build-path $dir/out/release-build" "$dir/swift.log"
check "tests run once" test "$(ran_tests)" -eq 1
check "tests run under a temp home" grep -q "HOME=$dir/out/run-1/home BELLHOP_HOME=$dir/out/run-1/home/bellhop CODEX_HOME=$dir/out/run-1/home/codex" "$dir/test.log"
check "the gate tells test.sh its homes are provided" grep -q "PROVIDED=1" "$dir/test.log"
check "the test count line is shown" has "ok   Test run with 7 tests in 2 suites passed"
check "app is launched only as --snapshot DIR" test "$(cat "$dir/bellhop.log")" = "Bellhop --snapshot $dir/out/snapshots"
check "a shot with no committed PNG is NEW" has "NEW    zz-brand-new.png"
check "a shot with a committed PNG is not NEW" lacks "NEW    0-idle-notch.png"
check "a committed PNG that was not rendered is STALE" has "STALE  1-collapsed.png"

# A compiler warning fails the gate before any test runs.
FAKE_BUILD_OUTPUT="Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used" run
check "a release warning exits non-zero" test "$code" -ne 0
check "the warning is shown" has "variable 'x' was never used"
check "the warning fails the gate by name" has "FAIL 1 release warning(s)"
check "no tests run after a warning" test ! -e "$dir/test.log"

# A failed release build fails the gate.
FAKE_BUILD_FAILS=1 run
check "a failed build exits non-zero" test "$code" -ne 0
check "a failed build says so" has "FAIL release build"
check "no tests run after a failed build" test ! -e "$dir/test.log"

# A red test run stops the gate before the render.
FAKE_TEST_FAILS=1 run
check "a failing test run exits non-zero" test "$code" -ne 0
check "a failing test run says so" has "run 1 (log: "
check "no render after a failing test run" test ! -e "$dir/bellhop.log"

# A test run that prints no count line fails the gate instead of passing quietly.
FAKE_TEST_NO_COUNT=1 run
check "a run with no test count exits non-zero" test "$code" -ne 0
check "a run with no test count says so" has "printed no \"Test run with N tests"
check "no render after a run with no test count" test ! -e "$dir/bellhop.log"
check "a run with no test count prints no ok line for the test step" test "$(grep -c '^ok   ' <<<"$out")" -eq 1
check "a run with no test count prints no ok line with a count" lacks "ok   Test run"

# A count line that says failed fails the gate even when the test command exits 0.
FAKE_TEST_FAILED_COUNT=1 run
check "a failed count line exits non-zero" test "$code" -ne 0
check "a failed count line prints no ok line for the test step" test "$(grep -c '^ok   ' <<<"$out")" -eq 1
check "no render after a failed count line" test ! -e "$dir/bellhop.log"

# A floor or seam inherited from the caller cannot weaken the gate's test run.
BELLHOP_TEST_MIN_TESTS=0 BELLHOP_TEST_SWIFT=/bin/true BELLHOP_TEST_STAGE_DIR=/nowhere BELLHOP_TEST_BLOCKING_LIST=/nowhere.txt run
check "an inherited test floor is not passed on" grep -q " MIN= " "$dir/test.log"
check "inherited test seams are not passed on" grep -q "SEAMS=\$" "$dir/test.log"

# --runs repeats the full test command, each in its own home.
run --runs 2
check "--runs 2 runs the tests twice" test "$(ran_tests)" -eq 2
check "--runs 2 uses separate homes" grep -q "run-2/home" "$dir/test.log"

# A render that fails or renders nothing fails the gate.
FAKE_RENDER_FAILS=1 run
check "a failed render exits non-zero" test "$code" -ne 0
check "a failed render says so" has "FAIL snapshot render"
FAKE_SHOTS="" run
check "a render with no images exits non-zero" test "$code" -ne 0
check "a render with no images says so" has "produced no PNGs"

# SwiftPM flags reach every swift call.
BELLHOP_SWIFTPM_FLAGS=--disable-sandbox run
check "BELLHOP_SWIFTPM_FLAGS reaches the release build" grep -q -- 'build -c release .*--disable-sandbox' "$dir/swift.log"
check "BELLHOP_SWIFTPM_FLAGS reaches the bin path lookup" grep -q -- '--disable-sandbox --show-bin-path' "$dir/swift.log"

# Without --post-status nothing is posted, whether the gate passes or fails.
run
check "a plain run never calls gh" test ! -e "$dir/gh.log"
FAKE_TEST_FAILS=1 run
check "a failing plain run never calls gh" test ! -e "$dir/gh.log"

# --post-status posts the result as the `local-gate` commit status. These runs use the throwaway repo,
# because a status needs a clean tree and the real checkout may not have one.
git -C "$repo" checkout -q -- scripts/gate.sh  # the dirty-flag checks above edited it
SCRIPT="$repo/scripts/gate.sh"
sha="$(git -C "$repo" rev-parse HEAD)"
passed="gate.sh: release 0 warnings, 7 tests, snapshots rendered"
check "the throwaway repo is clean for the --post-status runs" test -z "$(git -C "$repo" status --porcelain)"

run --post-status
check "--post-status on a green gate exits 0" test "$code" -eq 0
check "--post-status posts one success for the tested commit, as local-gate, with the test count" posted_as success "$passed"
check "--post-status says what it posted" has "posted local-gate success for ${sha:0:7}"
check "--post-status prints PASS only after the post" test "$(grep -B1 '^PASS ' <<<"$out" | head -n 1)" = "posted local-gate success for ${sha:0:7}"
check "--post-status description fits GitHub's 140 characters" description_fits
check "--post-status asks gh for the repository, then posts" test "$(gh_calls)" -eq 2
check "--post-status runs the same steps as a plain run" test "$(ran_tests)" -eq 1
FAKE_TEST_COUNT=3,129 run --post-status
check "--post-status reads the test count from the log, thousands comma included" posted_as success "gate.sh: release 0 warnings, 3,129 tests, snapshots rendered"
FAKE_TEST_COUNT=4683 run --post-status
check "--post-status reads a plain four-digit count, which is how Swift Testing prints it" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
GH_TOKEN=token-marker run --post-status
check "gh runs under the caller's HOME, not the test run's temp home" grep -qF "[HOME=$HOME " "$dir/gh.log"
check "gh keeps the caller's GH_TOKEN" grep -q "GH_TOKEN=set" "$dir/gh.log"
check "the token is never printed" lacks "token-marker"
run --runs 2 --post-status
check "--post-status with --runs 2 runs the tests twice" test "$(ran_tests)" -eq 2
check "--post-status with --runs 2 posts once, after both runs" posted_as success "$passed"
FAKE_TEST_FAILS=1 run --runs 100 --post-status
check "--runs 100 (three digits) is accepted: the first of 100 test runs is the one that fails" posted_as failure "gate.sh: tests failed (run 1 of 100)"
FAKE_TEST_FAILS=1 run --runs 999 --post-status
check "--runs 999 is accepted: the first of 999 test runs is the one that fails" posted_as failure "gate.sh: tests failed (run 1 of 999)"

# A failing step posts a failure that names it, and the run still exits 1.
FAKE_BUILD_FAILS=1 run --post-status
check "a failed build exits 1" test "$code" -eq 1
check "a failed build posts failure naming the build" posted_as failure "gate.sh: release build failed"
check "a failed build runs no tests" test ! -e "$dir/test.log"
FAKE_BUILD_OUTPUT="Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used" run --post-status
check "a release warning exits 1" test "$code" -eq 1
check "a release warning posts failure with the count" posted_as failure "gate.sh: release build has 1 warning(s)"
FAKE_TEST_FAILS=1 run --post-status
check "a failing test run exits 1" test "$code" -eq 1
check "a failing test run posts failure naming the tests" posted_as failure "gate.sh: tests failed (run 1 of 1)"
check "a failing test run is not a PASS" lacks "PASS "
check "a failing test run renders nothing" test ! -e "$dir/bellhop.log"
FAKE_TEST_FAILS_ON_RUN=2 run --runs 2 --post-status
check "a failure in run 2 of 2 exits 1" test "$code" -eq 1
check "a failure in run 2 of 2 posts only the failure, not a success for run 1" posted_as failure "gate.sh: tests failed (run 2 of 2)"
FAKE_TEST_NO_COUNT=1 run --post-status
check "a run with no test count exits 1" test "$code" -eq 1
check "a run with no test count posts failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
FAKE_RENDER_FAILS=1 run --post-status
check "a failed render exits 1" test "$code" -eq 1
check "a failed render posts failure naming the render" posted_as failure "gate.sh: snapshot render failed"
FAKE_SHOTS="" run --post-status
check "a render with no images exits 1" test "$code" -eq 1
check "a render with no images posts failure" posted_as failure "gate.sh: snapshot render produced no PNGs"
FAKE_TEST_EXIT=2 run --post-status
check "a test command that exits 2 is an ordinary failure: exit 1" test "$code" -eq 1
check "a test command that exits 2 posts failure" posted_as failure "gate.sh: tests failed (run 1 of 1)"

# A step that ends the run says so and, with --post-status, posts its failure like the rest.
FAKE_BINPATH_FAILS=1 run --post-status
check "a failed bin path lookup exits 1" test "$code" -eq 1
check "a failed bin path lookup says so" has "FAIL could not find the release binary"
check "a failed bin path lookup posts failure" posted_as failure "gate.sh: snapshot render failed (no release binary)"
FAKE_RENDER_NO_DIR=1 run --post-status
check "a render that makes no output directory exits 1" test "$code" -eq 1
check "a render that makes no output directory says so" has "FAIL snapshot render produced no PNGs"
check "a render that makes no output directory shows no raw find error" lacks "find:"
check "a render that makes no output directory posts failure" posted_as failure "gate.sh: snapshot render produced no PNGs"
rmdir "$repo/docs/screens"
run --post-status
check "a missing docs/screens exits 1" test "$code" -eq 1
check "a missing docs/screens says so" has "FAIL docs/screens is missing"
check "a missing docs/screens shows no raw find error" lacks "find:"
check "a missing docs/screens posts failure" posted_as failure "gate.sh: docs/screens is missing"
run
check "a missing docs/screens fails a plain run the same way" test "$code" -eq 1
check "a missing docs/screens says so in a plain run" has "FAIL docs/screens is missing"
mkdir "$repo/docs/screens"

# An interrupted step (Ctrl-C or SIGTERM) says nothing about the commit: nothing is posted, and the
# run exits with the signal's status.
FAKE_TEST_EXIT=130 run --post-status
check "a test run cut short by Ctrl-C exits 130 and posts nothing" cut_short 130
check "a test run cut short by Ctrl-C says so" has "interrupted (exit 130): not posting a status"
check "a test run cut short by Ctrl-C is not a PASS" lacks "PASS "
FAKE_TEST_EXIT=143 run --post-status
check "a test run cut short by SIGTERM exits 143 and posts nothing" cut_short 143
FAKE_BUILD_EXIT=130 run --post-status
check "a build cut short exits 130 and posts nothing" cut_short 130
FAKE_RENDER_EXIT=143 run --post-status
check "a render cut short exits 143 and posts nothing" cut_short 143

# A problem posting is reported. On a green gate it fails the run; on a red one it never hides the red.
FAKE_GH_POST_FAILS=1 GH_TOKEN=token-marker run --post-status
check "a post that fails on a green gate exits 1" test "$code" -eq 1
check "a post that fails says why" has "FAIL could not post the local-gate success status: gh: Resource not accessible by personal access token (HTTP 403)"
check "a post that fails is not a PASS" lacks "PASS "
check "a post that fails comes after every step ran" has "images rendered to"
check "a post that fails records no status" test "$(gh_posts)" -eq 0
check "a post that fails prints no token" lacks "token-marker"
FAKE_GH_REPO_FAILS=1 run --post-status
check "a failed repository lookup exits 1" test "$code" -eq 1
check "a failed repository lookup says why" has "FAIL could not post the local-gate success status: gh: HTTP 401: Bad credentials"
check "a failed repository lookup is not a PASS" lacks "PASS "
check "a failed repository lookup posts nothing" test "$(gh_posts)" -eq 0
FAKE_GH_SILENT_FAILS=1 run --post-status
check "a gh that fails silently exits 1" test "$code" -eq 1
check "a gh that fails silently still says it could not post" has "FAIL could not post the local-gate success status: gh gave no reason"
check "a gh that fails silently is not a PASS" lacks "PASS "
FAKE_TEST_FAILS=1 FAKE_GH_POST_FAILS=1 run --post-status
check "a post that fails on a red gate still exits 1" test "$code" -eq 1
check "a post that fails on a red gate keeps the failing step visible" has "run 1 (log: "
check "a post that fails on a red gate is reported too" has "FAIL could not post the local-gate failure status"

# The status names the commit the run started on, so `success` is posted only if the run left that
# commit checked out and clean. Otherwise no success is posted, gh is never called, and the run exits 1.
FAKE_TEST_COMMIT_IN="$repo" run --post-status
check "a run that moved HEAD exits 1" test "$code" -eq 1
check "a run that moved HEAD says so" has "FAIL HEAD moved during the run (started on ${sha:0:7}, now "
check "a run that moved HEAD posts nothing and never calls gh" test "$(gh_calls)" -eq 0
check "a run that moved HEAD is not a PASS" lacks "PASS "
check "a run that moved HEAD ran every step first" has "images rendered to"
git -C "$repo" reset -q --hard "$sha"
FAKE_TEST_LEAVE_FILE_IN="$repo" run --post-status
check "a run that left a new file exits 1" test "$code" -eq 1
check "a run that left a new file says so" has "FAIL the run left uncommitted changes"
check "a run that left a new file lists it" has "?? leftover-1.txt"
check "a run that left a new file posts nothing and never calls gh" test "$(gh_calls)" -eq 0
check "a run that left a new file is not a PASS" lacks "PASS "
check "a run that left a new file ran every step first" has "images rendered to"
rm -f "$repo"/leftover-*.txt
FAKE_TEST_LEAVE_FILE_IN="$repo" FAKE_TEST_LEAVE_COUNT=7 run --post-status
check "a run that left seven files lists the first five" test "$(grep -c '^     ?? leftover-' <<<"$out")" -eq 5
check "a run that left seven files does not list the sixth" lacks "leftover-6.txt"
rm -f "$repo"/leftover-*.txt
run --post-status
check "a run that changes nothing posts again" posted_as success "$passed"

# A status describes one clean commit: any porcelain output is refused (exit 2) before anything is built.
: > "$repo/untracked.txt"
run --post-status
check "an untracked file is refused with exit 2" test "$code" -eq 2
check "the refusal says why" has "--post-status needs a clean tree"
check "a refused run builds, tests, renders and posts nothing, and makes no output dir" nothing_ran
rm "$repo/untracked.txt"
echo "# edit" >> "$repo/scripts/gate.sh"
run --post-status
check "a tracked edit is refused with exit 2" test "$code" -eq 2
check "a tracked edit builds and posts nothing" nothing_ran
git -C "$repo" checkout -q -- scripts/gate.sh
: > "$repo/staged.txt"
git -C "$repo" add staged.txt
run --post-status
check "a staged change is refused with exit 2" test "$code" -eq 2
check "a staged change builds and posts nothing" nothing_ran
git -C "$repo" rm -q -f --cached staged.txt
rm "$repo/staged.txt"
run --post-status
check "the refusal clears once the tree is clean" test "$code" -eq 0

# Is the volume holding the test files case-insensitive, as APFS is by default? Two names that differ
# only in case tell: the second mkdir fails when they are one.
mkdir "$dir/CaseProbe"
if mkdir "$dir/caseprobe" 2>/dev/null; then case_insensitive=0; rmdir "$dir/caseprobe"; else case_insensitive=1; fi
rmdir "$dir/CaseProbe"
if [ "$case_insensitive" -eq 1 ]; then
  echo "info the test volume is case-insensitive: the case-differing --out checks run"
else
  echo "info the test volume is case-sensitive: the case-differing --out checks are skipped"
fi

# The guards below must hold under macOS's own bash 3.2 as well as the bash on PATH. gate.sh starts
# with `#!/usr/bin/env bash`, so the test names the interpreter that runs it, and each pass says which.
regression_checks() {
  local t="[$interp]" v
  run --post-status
  check "$t --post-status posts one success for the tested commit" posted_as success "$passed"
  FAKE_TEST_FAILS=1 run --post-status
  check "$t a failing step exits 1 and posts failure" posted_as failure "gate.sh: tests failed (run 1 of 1)"
  check "$t a failing step exits 1" test "$code" -eq 1

  # --runs is 1 to 999 with no leading zero: "00" would be zero test runs, and "08" is no number to
  # bash's arithmetic. Each is refused before anything is built, with or without --post-status. The test
  # command fails at once, so a check that is missing ends the run in its first test, not in a long loop.
  for v in 0 00 08 09 0000 010 1000 99999999999999999999; do
    FAKE_TEST_FAILS=1 run --runs "$v"
    check "$t --runs $v is a usage error that builds nothing" refused
    check "$t --runs $v says what it accepts" has "--runs needs a number from 1 to 999"
    FAKE_TEST_FAILS=1 run --runs "$v" --post-status
    check "$t --runs $v with --post-status is refused and posts nothing" refused
  done

  # A git that cannot say whether the tree is clean is not a clean tree.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=1 run --post-status
  check "$t a git status that fails before the run is refused with exit 2" refused
  check "$t a git status that fails before the run says so" has "--post-status could not inspect the working tree (git status failed)"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=2 run --post-status
  check "$t a git status that fails after the run exits 1" test "$code" -eq 1
  check "$t a git status that fails after the run says so" has "FAIL could not inspect the working tree after the run"
  check "$t a git status that fails after the run posts nothing and never calls gh" test "$(gh_calls)" -eq 0
  check "$t a git status that fails after the run is not a PASS" lacks "PASS "
  check "$t a git status that fails after the run still ran every step" has "images rendered to"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=1 run
  check "$t a plain run goes on when git status fails" test "$code" -eq 0
  check "$t a plain run does not call the tree clean when git status fails" has "working tree unknown"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99 run --post-status
  check "$t every git status asks for untracked files explicitly" asks_for_untracked_normal
  git -C "$repo" config status.showUntrackedFiles no
  : > "$repo/untracked.txt"
  run --post-status
  check "$t status.showUntrackedFiles=no does not hide an untracked file" refused
  check "$t status.showUntrackedFiles=no still gets the clean-tree refusal" has "--post-status needs a clean tree"
  rm "$repo/untracked.txt"
  git -C "$repo" config --unset status.showUntrackedFiles

  # BELLHOP_GATE_SWIFT and BELLHOP_GATE_TEST are test seams: a real post (no fake gh) refuses them.
  SEAM_GH='' run --post-status
  check "$t both seams without the fake gh are refused before anything runs" refused
  check "$t the refusal names the test seams" has "test seams cannot be combined with a real status post"
  SEAM_GH='' SEAM_TEST='' run --post-status
  check "$t the swift seam alone is refused too" refused
  SEAM_GH='' SEAM_SWIFT='' run --post-status
  check "$t the test seam alone is refused too" refused
  SEAM_GH='' run
  check "$t without --post-status the seams are fine" test "$code" -eq 0
  check "$t without --post-status the seams reach no gh, fake or stub" no_gh_reached

  # --out must be a directory, and with --post-status one outside the checkout.
  run --out ""
  check "$t --out with an empty value is a usage error" refused
  check "$t --out with an empty value says so" has "--out needs a directory"
  run --out --post-status
  check "$t --out does not swallow the next option as its directory" refused
  check "$t --out followed by an option says so" has "--out needs a directory"
  # An --out inside the checkout is decided before anything is made, so a refusal creates nothing,
  # not even a/b of a/b/c.
  run --post-status --out "$repo/a/b/c"
  check "$t --post-status refuses an --out inside the checkout" refused
  check "$t --post-status says why" has "needs --out outside the checkout"
  check "$t a refusal inside the checkout creates nothing, not even a/b" test ! -e "$repo/a"
  ln -s "$repo" "$dir/linkrepo"
  run --post-status --out "$dir/linkrepo/gate-out"
  check "$t --post-status refuses an --out that reaches the checkout through a symlink" refused
  check "$t the symlinked --out creates nothing in the checkout" test ! -e "$repo/gate-out"
  mkdir "$repo/emptydir"
  run --post-status --out "$repo/emptydir"
  check "$t --post-status refuses an existing empty directory inside the checkout" refused
  check "$t that refusal names the checkout" has "needs --out outside the checkout"
  run --post-status --out "$dir/linkrepo/emptydir"
  check "$t --post-status refuses an existing empty directory inside the checkout through a symlink" refused
  rm -rf "$repo/emptydir"
  rm "$dir/linkrepo"
  if [ "$case_insensitive" -eq 1 ]; then
    run --post-status --out "$dir/REPO/gate-out"
    check "$t --post-status refuses an --out that spells the checkout's name in another case" refused
    check "$t the case-differing --out creates nothing in the checkout" test ! -e "$repo/gate-out"
  fi
  run --post-status --out "$repo-logs"
  check "$t an --out beside the checkout whose name starts like it is accepted" test "$code" -eq 0
  check "$t an --out beside the checkout is posted from" posted_as success "$passed"
  rm -rf "$repo-logs"
  run --out "$repo/gate-out"
  check "$t without --post-status an --out inside the checkout is allowed" test "$code" -eq 0
  rm -rf "$repo/gate-out"

  # --out must not exist yet, or be empty, with or without --post-status. SwiftPM warns only when it
  # compiles a file, so a rerun into the old release build would say "0 warnings".
  mkdir "$dir/used"; : > "$dir/used/old.log"
  run --out "$dir/used"
  check "$t an --out that holds files is refused" refused
  check "$t that refusal says to use a new, empty directory" has "use a new, empty directory"
  check "$t that refusal leaves the old files alone" test "$(ls -A "$dir/used")" = "old.log"
  run --post-status --out "$dir/used"
  check "$t an --out that holds files is refused with --post-status too" refused
  rm -rf "$dir/used"
  : > "$dir/afile"
  run --out "$dir/afile"
  check "$t an --out that is a file is refused" refused
  mkdir "$dir/empty"
  run --out "$dir/empty"
  check "$t an existing empty --out is accepted" test "$code" -eq 0
  rm -rf "$dir/empty"
  FAKE_BUILD_WARNS_ONCE=1 run --out "$dir/rerun"
  check "$t the first run into a new --out sees the compiler warning" test "$code" -eq 1
  check "$t the first run says so" has "FAIL 1 release warning(s)"
  FAKE_BUILD_WARNS_ONCE=1 run --out "$dir/rerun"
  check "$t a rerun into the same --out is refused, not passed with 0 warnings" refused
  rm -rf "$dir/rerun"

  # A path through a file, or one that uses .. below what exists, has no clear meaning: exit 2 and
  # nothing made. With no --out the default is made under TMPDIR, which gets the same care.
  run --out "$dir/afile/sub"
  check "$t an --out through a file is refused with exit 2" refused
  run --post-status --out "$dir/afile/sub"
  check "$t an --out through a file is refused with --post-status too" refused
  TMPDIR="$dir/afile" FAKE_NO_OUT=1 run
  check "$t a TMPDIR that is no directory is refused when no --out is given" refused
  rm -f "$dir/afile"
  run --out "$dir/missing/../elsewhere"
  check "$t an --out that uses .. below what exists is refused" refused
  check "$t that refusal makes nothing" test ! -e "$dir/missing"
  mkdir "$repo/tmpin"
  TMPDIR="$repo/tmpin" FAKE_NO_OUT=1 run --post-status
  check "$t --post-status refuses a TMPDIR inside the checkout when no --out is given" refused
  check "$t that refusal names TMPDIR" has "needs TMPDIR outside the checkout"
  check "$t that refusal does not talk about --out, which was not given" lacks "--out"
  check "$t that refusal creates nothing in it" test -z "$(ls -A "$repo/tmpin")"
  rm -rf "$repo/tmpin"
  mkdir "$dir/tmp"
  TMPDIR="$dir/tmp" FAKE_NO_OUT=1 run --post-status
  check "$t a default --out under a TMPDIR outside the checkout works" posted_as success "$passed"
  check "$t the default --out is made under TMPDIR" test "$(find "$dir/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq 1
  rm -rf "$dir/tmp"

  # A test count is a positive number of at most 11 characters: plain digits, which is how Swift Testing
  # prints it ("4683"), or comma-grouped ("4,683"). Anything else is a failed step however green the
  # run looks: "0 tests" ran nothing, and a leading zero or a stray comma is no count.
  for v in 0 00 04683 0,000 ',' 1,2 1234,567 1234567890 12345678901234567890 1,234,567,890; do
    FAKE_TEST_COUNT="$v" run --post-status
    check "$t a test count of \"$v\" exits 1" test "$code" -eq 1
    check "$t a test count of \"$v\" posts failure, never success" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
  done
  FAKE_TEST_COUNT=0 run
  check "$t a plain run with 0 tests exits 1" test "$code" -eq 1
  check "$t a plain run with 0 tests is not a PASS" lacks "PASS "
  for v in 1 7 999 4683 2870 12345 999999999 4,683 1,000 999,999,999; do
    FAKE_TEST_COUNT="$v" run --post-status
    check "$t a test count of \"$v\" is accepted and posted as printed" posted_as success "gate.sh: release 0 warnings, $v tests, snapshots rendered"
  done
  # The line a real run prints, verbatim, with and without the check mark in front of it.
  FAKE_TEST_LINE='Test run with 4683 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t a real Swift Testing count line is a success whose description holds the count" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
  check "$t a real Swift Testing count line is shown as the ok line" has "ok   Test run with 4683 tests in 451 suites passed"
  FAKE_TEST_LINE=$'\xe2\x9c\x94 Test run with 4683 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t a real count line behind the check mark is a success too" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
  FAKE_TEST_LINE='Test run with 4683 tests in 451 suites failed after 12.345 seconds with 1 issue.' run --post-status
  check "$t a real failed count line posts failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
  # test.sh runs swift test in two processes, so a run prints two count lines. The status carries their sum.
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites passed after 12.345 seconds.\nTest run with 615 tests in 46 suites passed after 16.362 seconds.' run --post-status
  check "$t two count lines post their sum" posted_as success "gate.sh: release 0 warnings, 5298 tests, snapshots rendered"
  check "$t two count lines show both ok lines" test "$(grep -c '^ok   Test run with ' <<<"$out")" -eq 2
  check "$t two count lines show the pass A line" has "ok   Test run with 4683 tests in 451 suites passed"
  check "$t two count lines show the pass B line" has "ok   Test run with 615 tests in 46 suites passed"
  FAKE_TEST_LINE=$'\xe2\x9c\x94 Test run with 3,129 tests in 451 suites passed after 12.345 seconds.\n\xe2\x9c\x94 Test run with 1,200 tests in 46 suites passed after 16.362 seconds.' run --post-status
  check "$t two comma-grouped count lines post their plain-digit sum" posted_as success "gate.sh: release 0 warnings, 4329 tests, snapshots rendered"
  FAKE_TEST_LINE='Test run with 3,129 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t one count line is still posted as printed" posted_as success "gate.sh: release 0 warnings, 3,129 tests, snapshots rendered"
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites passed after 12.345 seconds.\nTest run with 1 test in 1 suite passed after 0.1 seconds.' run --post-status
  check "$t a count line of one test is added too" posted_as success "gate.sh: release 0 warnings, 4684 tests, snapshots rendered"
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites failed after 12.345 seconds with 1 issue.\nTest run with 615 tests in 46 suites failed after 16.362 seconds with 1 issue.' run --post-status
  check "$t two failed count lines post failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"

  # The lookup of the release binary passes its status on like the other steps.
  FAKE_BINPATH_EXIT=130 run --post-status
  check "$t a bin path lookup cut short by Ctrl-C exits 130 and posts nothing" cut_short 130
  FAKE_BINPATH_EXIT=143 run --post-status
  check "$t a bin path lookup cut short by SIGTERM exits 143 and posts nothing" cut_short 143
  FAKE_BINPATH_FAILS=1 run --post-status
  check "$t a bin path lookup that fails posts failure" posted_as failure "gate.sh: snapshot render failed (no release binary)"

  # Reading HEAD after the run can fail too, and then nothing is posted.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=2 run --post-status
  check "$t a git rev-parse that fails after the run exits 1" test "$code" -eq 1
  check "$t a git rev-parse that fails after the run says so" has "FAIL could not read HEAD after the run"
  check "$t a git rev-parse that fails after the run posts nothing and never calls gh" test "$(gh_calls)" -eq 0
  check "$t a git rev-parse that fails after the run is not a PASS" lacks "PASS "
  check "$t a git rev-parse that fails after the run still ran every step" has "images rendered to"

  # HEAD is read before anything is made, so a HEAD that cannot be read is refused with exit 2 and
  # nothing left behind, with or without --post-status.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --post-status
  check "$t a HEAD that cannot be read is refused with exit 2 before anything runs" refused
  check "$t that refusal says so" has "could not read HEAD"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run
  check "$t a plain run refuses a HEAD that cannot be read too" refused
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --out "$dir/newout"
  check "$t that refusal makes no --out directory" test ! -e "$dir/newout"
  mkdir "$dir/tmp"
  TMPDIR="$dir/tmp" FAKE_NO_OUT=1 FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --post-status
  check "$t that refusal makes no default output directory under TMPDIR" test -z "$(find "$dir/tmp" -mindepth 1 -print -quit)"
  rm -rf "$dir/tmp"

  # A symlink followed by .. leads somewhere else than the same text does read lexically. Containment is
  # judged where the kernel goes: below, lnk/../newd is $repo/newd, inside the checkout.
  mkdir "$repo/sub"
  ln -s "$repo/sub" "$dir/lnk"
  run --post-status --out "$dir/lnk/../newd"
  check "$t --post-status refuses an --out whose .. leads back into the checkout through a symlink" refused
  check "$t that refusal creates nothing in the checkout" test ! -e "$repo/newd"
  check "$t that refusal creates nothing beside the symlink either" test ! -e "$dir/newd"
  rm -rf "$dir/lnk" "$repo/newd" "$repo/sub"
  # The same for a TMPDIR spelled through a symlink and .., with the lexical twin ($dir/tmpx) present.
  mkdir -p "$repo/sub" "$repo/tmpx" "$dir/tmpx"
  ln -s "$repo/sub" "$dir/lnk"
  TMPDIR="$dir/lnk/../tmpx" FAKE_NO_OUT=1 run --post-status
  check "$t --post-status refuses a TMPDIR that leads into the checkout through a symlink and .." refused
  check "$t that refusal creates nothing in it" test -z "$(find "$repo/tmpx" -mindepth 1 -print -quit)"
  rm -rf "$dir/lnk" "$repo/sub" "$repo/tmpx" "$dir/tmpx"
  mkdir -p "$dir/outside/sub" "$dir/newd"  # newd beside the symlink is the lexical twin of outside/newd
  ln -s "$dir/outside/sub" "$dir/lnk"
  run --post-status --out "$dir/lnk/../newd"
  check "$t an --out whose .. leads out of the checkout through a symlink is accepted" posted_as success "$passed"
  check "$t its logs are where the kernel put them" test -d "$dir/outside/newd/run-1/home"
  check "$t its logs are not written into the lexical twin" test -z "$(find "$dir/newd" -mindepth 1 -print -quit)"
  rm -rf "$dir/lnk" "$dir/outside" "$dir/newd"

  # A directory holding only a file named with a newline is not empty, though $(ls -A) would say so.
  mkdir "$dir/nl"; : > "$dir/nl/"$'\n'
  run --out "$dir/nl"
  check "$t an --out holding only a file named with a newline is refused" refused
  check "$t that refusal says it is not empty" has "is not empty"
  rm -rf "$dir/nl"
  mkdir "$dir/full"; : > "$dir/full/old.log"; ln -s "$dir/full" "$dir/fulllink"
  run --out "$dir/fulllink"
  check "$t an --out that is a symlink to a directory holding files is refused" refused
  rm -rf "$dir/full" "$dir/fulllink"
}
interps=(bash)
if [ -x /bin/bash ]; then interps+=(/bin/bash); fi
echo "info regression checks run under: $(for b in "${interps[@]}"; do printf '%s (%s)  ' "$b" "$(bash_version "$b")"; done)"
for interp in "${interps[@]}"; do regression_checks; done
interp=bash

# Defence in depth: with the --runs check cut out of a copy of gate.sh, "--runs 00" skips the test
# stage, and the run still cannot pass or post success.
loose="$dir/loose"
mkdir -p "$loose/scripts" "$loose/docs/screens"
# shellcheck disable=SC2016  # a literal pattern: the line that starts `case "$runs" in`
grep -v '^case "\$runs" in' "$repo/scripts/gate.sh" > "$loose/scripts/gate.sh"
chmod +x "$loose/scripts/gate.sh"
check "the loosened copy of gate.sh really lacks the --runs check" differs "$repo/scripts/gate.sh" "$loose/scripts/gate.sh"
git -C "$loose" init -q -b main
git -C "$loose" add -A
git -C "$loose" -c user.name=t -c user.email=t@example.com commit -q -m init
SCRIPT="$loose/scripts/gate.sh"
repo_sha="$sha"
sha="$(git -C "$loose" rev-parse HEAD)"
for interp in "${interps[@]}"; do
  run --runs 00 --post-status
  check "[$interp] with the --runs check gone, zero test runs exits 1" test "$code" -eq 1
  check "[$interp] with the --runs check gone, zero test runs says so" has "FAIL no test run reported a count"
  check "[$interp] with the --runs check gone, zero test runs posts failure and never success" posted_as failure "gate.sh: no test run reported a count"
  check "[$interp] with the --runs check gone, no test runs" test ! -e "$dir/test.log"
  run --runs 00
  check "[$interp] with the --runs check gone, a plain run with zero test runs exits 1" test "$code" -eq 1
  check "[$interp] with the --runs check gone, a plain run with zero test runs is not a PASS" lacks "PASS "
done
interp=bash
SCRIPT="$repo/scripts/gate.sh"
sha="$repo_sha"

# Usage errors, with and without the flag.
run --post-status --bogus
check "--post-status with an unknown option is a usage error" test "$code" -eq 2
check "the usage text lists --post-status" has "[--post-status]"
check "a usage error builds and posts nothing" nothing_ran
run --post-status --runs
check "--post-status with --runs but no value is a usage error" test "$code" -eq 2
check "--post-status with --runs but no value prints the usage" has "Usage: scripts/gate.sh"
run --post-status --out
check "--post-status with --out but no value is a usage error" test "$code" -eq 2
check "--post-status with --out but no value prints the usage" has "Usage: scripts/gate.sh"
SCRIPT="$PWD/scripts/gate.sh"
run --bogus
check "an unknown option is a usage error" test "$code" -eq 2
run --runs 0
check "--runs 0 is a usage error" test "$code" -eq 2
run --runs
check "--runs without a value is a usage error" test "$code" -eq 2

# No run, whatever its seams or arguments, got past the stubs to a real gh or swift.
check "no run reached a real gh or swift" test ! -e "$dir/leak.log"

[ "$fail" -eq 0 ] && echo "gate tests passed"
exit "$fail"
