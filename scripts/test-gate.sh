#!/usr/bin/env bash
# Tests scripts/gate.sh against a fake swift and a fake test command. Never builds or launches the app.
set -euo pipefail
# The throwaway repo's commit must not pick up the owner's signing, hooks or identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
# Runs nested inside test.sh and gate.sh, which export these; gate.sh reads some of them.
unset BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS BELLHOP_TEST_SWIFT \
      BELLHOP_TEST_STAGE_DIR BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM \
      BELLHOP_SWIFTPM_FLAGS BELLHOP_GATE_SWIFT BELLHOP_GATE_TEST
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/gate.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-gate-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd)"  # same spelling as gate.sh prints (TMPDIR may end in a slash)
fakes="$dir/fakes"
mkdir -p "$fakes/bin"

# Fake Bellhop: renders FAKE_SHOTS (space separated names) into the --snapshot dir, or fails.
cat > "$fakes/bin/Bellhop" <<'STUB'
#!/bin/bash
echo "Bellhop $*" >> "$FAKE_DIR/bellhop.log"
[ "${1:-}" = --snapshot ] && [ -n "${2:-}" ] || { echo "launched without --snapshot DIR" >&2; exit 9; }
[ -z "${FAKE_RENDER_FAILS:-}" ] || { echo "render failed" >&2; exit 134; }
mkdir -p "$2"
for n in $FAKE_SHOTS; do : > "$2/$n"; done
STUB
# Fake swift: logs its args; build prints FAKE_BUILD_OUTPUT and fails when FAKE_BUILD_FAILS is set.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/swift.log"
case " $* " in
  *" --show-bin-path "*) echo "$FAKE_DIR/fakes/bin" ;;
  *) echo "${FAKE_BUILD_OUTPUT:-Build complete!}"; [ -z "${FAKE_BUILD_FAILS:-}" ] ;;
esac
STUB
# Fake test command: records the homes it was given, prints no count line when FAKE_TEST_NO_COUNT is
# set, and fails when FAKE_TEST_FAILS is set.
cat > "$fakes/test.sh" <<'STUB'
#!/bin/bash
echo "HOME=$HOME BELLHOP_HOME=$BELLHOP_HOME CODEX_HOME=$CODEX_HOME CFFIXED_USER_HOME=$CFFIXED_USER_HOME PROVIDED=${BELLHOP_TEST_HOMES_PROVIDED:-} MIN=${BELLHOP_TEST_MIN_TESTS:-} SEAMS=${BELLHOP_TEST_SWIFT:-}${BELLHOP_TEST_STAGE_DIR:-}" >> "$FAKE_DIR/test.log"
if [ -n "${FAKE_TEST_FAILED_COUNT:-}" ]; then echo "Test run with 7 tests in 2 suites failed after 0.1 seconds with 1 issue."
elif [ -z "${FAKE_TEST_NO_COUNT:-}" ]; then echo "Test run with 7 tests in 2 suites passed after 0.1 seconds."; fi
[ -z "${FAKE_TEST_FAILS:-}" ]
STUB
chmod +x "$fakes"/swift "$fakes"/test.sh "$fakes"/bin/Bellhop

fail=0
out=""
code=0

# run ARGS... : fresh state; runs gate.sh with the fakes, output dir $dir/out.
run() {
  rm -rf "$dir/out" "$dir"/{swift.log,test.log,bellhop.log}
  code=0
  out="$(FAKE_DIR="$dir" FAKE_SHOTS="${FAKE_SHOTS-0-idle-notch.png zz-brand-new.png}" \
    BELLHOP_GATE_SWIFT="$fakes/swift" BELLHOP_GATE_TEST="$fakes/test.sh" \
    "$SCRIPT" --out "$dir/out" "$@" 2>&1)" || code=$?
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
BELLHOP_TEST_MIN_TESTS=0 BELLHOP_TEST_SWIFT=/bin/true BELLHOP_TEST_STAGE_DIR=/nowhere run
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

# Usage errors.
run --bogus
check "an unknown option is a usage error" test "$code" -eq 2
run --runs 0
check "--runs 0 is a usage error" test "$code" -eq 2
run --runs
check "--runs without a value is a usage error" test "$code" -eq 2

[ "$fail" -eq 0 ] && echo "gate tests passed"
exit "$fail"
