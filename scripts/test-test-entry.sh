#!/usr/bin/env bash
# Tests scripts/test.sh against a fake swift and fake stage scripts (BELLHOP_TEST_SWIFT and
# BELLHOP_TEST_STAGE_DIR). Never builds, never runs the real suite, never touches the real homes.
set -euo pipefail
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/test.sh"
# This script runs as a stage of scripts/test.sh (and of gate.sh), which export their own homes and
# BELLHOP_TEST_* values. Scrub every variable test.sh reads so each case starts from a known state.
unset GITHUB_ACTIONS FAKE_SWIFT_EVENTS \
      BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS BELLHOP_TEST_SWIFT \
      BELLHOP_TEST_STAGE_DIR BELLHOP_SWIFTPM_FLAGS FAKE_SWIFT_OUTPUT FAKE_SWIFT_EXIT FAKE_SWIFT_KILL \
      FAKE_BUILD_FAILS FAKE_BUILD_SILENT FAKE_BUILD_KILL FAKE_FAIL_STAGE FAKE_SWIFT_NO_NEWLINE FAKE_SWIFT_SILENT FAKE_SILENT_STAGE FAKE_STAGE_KILL \
      FAKE_MKFIFO_SIGNAL \
      BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM FAKE_MOUNTS FAKE_DETACH_PLAIN_FAILS FAKE_DETACH_FAILS FAKE_RM_FAILS

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-test-entry.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd)"
fakes="$dir/fakes"
mkdir -p "$fakes/stages" "$dir/tmp" "$dir/caller-home"

# Fake swift: logs its args and homes. `test` prints FAKE_SWIFT_OUTPUT (printf %b, so it can hold
# glyph bytes), with no trailing newline when FAKE_SWIFT_NO_NEWLINE is set, and exits FAKE_SWIFT_EXIT, after sending test.sh the signal named in
# FAKE_SWIFT_KILL; `build` fails when FAKE_BUILD_FAILS is set. With FAKE_SWIFT_SILENT set, `test`
# stays alive and silent after the signal until it is stopped, and records its pid in silent.pid; `build`
# does the same with FAKE_BUILD_SILENT set, signalling test.sh with FAKE_BUILD_KILL.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "$1|$*|$HOME|$BELLHOP_HOME" >> "$FAKE_DIR/swift.log"
case "$1" in
  test) printf '%s\n' "$@" > "$FAKE_DIR/test.args"  # one argument per line, which "$*" in the log cannot show
        if [ -n "${FAKE_SWIFT_EVENTS:-}" ]; then
          while [ "$1" != --event-stream-output-path ]; do shift; done
          printf '%s\n' "$FAKE_SWIFT_EVENTS" > "$2"
        fi
        printf '%b' "$FAKE_SWIFT_OUTPUT"; [ -n "${FAKE_SWIFT_NO_NEWLINE:-}" ] || echo
        [ -z "${FAKE_SWIFT_SILENT:-}" ] || echo $$ > "$FAKE_DIR/silent.pid"
        if [ -n "${FAKE_SWIFT_KILL:-}" ]; then
          # Send the signal to the first ancestor outside the guard and its pipeline subshell.
          target="$PPID"
          while case "$(ps -o args= -p "$target")" in *hang-guard.sh*) true ;; *) false ;; esac; do
            target="$(ps -o ppid= -p "$target" | tr -d ' ')"
          done
          kill "-$FAKE_SWIFT_KILL" "$target"
        fi
        # exec, so that the pid recorded above is the process that sleeps and no child is left behind.
        [ -z "${FAKE_SWIFT_SILENT:-}" ] || exec /bin/sleep 300
        exit "${FAKE_SWIFT_EXIT:-0}" ;;
  build) if [ -n "${FAKE_BUILD_SILENT:-}" ]; then
           echo $$ > "$FAKE_DIR/silent.pid"
           target="$PPID"
           while case "$(ps -o args= -p "$target")" in *hang-guard.sh*) true ;; *) false ;; esac; do
             target="$(ps -o ppid= -p "$target" | tr -d ' ')"
           done
           kill "-$FAKE_BUILD_KILL" "$target"
           exec /bin/sleep 300
         fi
         [ -z "${FAKE_BUILD_FAILS:-}" ] ;;
  *) echo "unexpected swift $*" >&2; exit 9 ;;
esac
STUB
# Fake mount, detach and rm for test.sh's cleanup. mount lists FAKE_MOUNTS mounts, under the temp home
# (HOME at cleanup) and not: 1 = two nested under it (outer listed first), a lookalike prefix and one
# elsewhere; canon = one under the home spelled the other way (/private/var vs /var). detach logs its
# args and whether the home still exists, and fails a plain detach when FAKE_DETACH_PLAIN_FAILS is set, every detach when FAKE_DETACH_FAILS is.
# rm fails with noise when FAKE_RM_FAILS is set, else is the real rm.
cat > "$fakes/mount" <<'STUB'
#!/bin/bash
echo "/dev/disk1s1 on / (apfs, local, journaled)"
case "${FAKE_MOUNTS:-}" in
  1) echo "/dev/disk4s1 on $HOME/Library/Developer/DVTDownloads/MetalToolchain/mounts/abc (hfs, local)"
     echo "/dev/disk5s1 on $HOME/Library/Developer/DVTDownloads/MetalToolchain/mounts/abc/inner (hfs, local)"
     echo "/dev/disk6s1 on $HOME-other/mnt (hfs, local)"
     echo "/dev/disk7s1 on $FAKE_DIR/caller-home/x (hfs, local)" ;;
  canon) case "$HOME" in
           /private/*) echo "/dev/disk4s1 on ${HOME#/private}/mnt (hfs, local)" ;;
           *) echo "/dev/disk4s1 on /private$HOME/mnt (hfs, local)" ;;
         esac ;;
esac
STUB
cat > "$fakes/detach" <<'STUB'
#!/bin/bash
echo "$* home=$([ -d "$HOME" ] && echo present || echo gone)" >> "$FAKE_DIR/detach.log"
[ -z "${FAKE_DETACH_FAILS:-}" ] || exit 1
[ -z "${FAKE_DETACH_PLAIN_FAILS:-}" ] || [ "$2" = -force ]
STUB
cat > "$fakes/rm" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/rm.log"
if [ -n "${FAKE_RM_FAILS:-}" ]; then
  for i in 1 2 3 4 5; do echo "rm: ${!#}/Library/air-opt-$i: Read-only file system" >&2; done
  exit 1
fi
exec /bin/rm "$@"
STUB
# Fake stage scripts: one per `bash "$stages/test-*.sh"` stage in test.sh (read from it, so a new
# stage needs no edit here), each logging the homes it ran under and the TMPDIR it saw (the guard
# gives its command a directory of its own), and failing when FAKE_FAIL_STAGE names it. The stage that
# FAKE_SILENT_STAGE names stays alive and silent after sending test.sh the signal in FAKE_STAGE_KILL,
# and records its pid in silent.pid. test-task-hook.py is the one python stage, faked below.
shell_stages=()
# shellcheck disable=SC2016  # the $stages in the pattern is text to match, not an expansion
while IFS= read -r name; do shell_stages+=("$name"); done \
  < <(sed -n 's/^.*bash "\$stages\/\(test-[a-z-]*\.sh\)".*$/\1/p' "$SCRIPT")
n_shell=${#shell_stages[@]}
n_stages=$((n_shell + 1))
[ "$n_shell" -ge 9 ] || { echo "FAIL could not read the stage list from test.sh (found $n_shell)"; exit 1; }
for name in "${shell_stages[@]}"; do
  cat > "$fakes/stages/$name" <<'STUB'
#!/bin/bash
name="$(basename "$0")"
echo "$name|$HOME|$BELLHOP_HOME|$CODEX_HOME|$CFFIXED_USER_HOME" >> "$FAKE_DIR/stages.log"
echo "${BELLHOP_TEST_REAL_HOME-UNSET}" >> "$FAKE_DIR/realhome.log"
echo "${TMPDIR-UNSET}" >> "$FAKE_DIR/stagetmp.log"
if [ "${FAKE_SILENT_STAGE:-}" = "$name" ]; then
  echo $$ > "$FAKE_DIR/silent.pid"
  # The stage runs under the guard, so the signal goes to the first ancestor that is not the guard.
  target="$PPID"
  while case "$(ps -o args= -p "$target")" in *hang-guard.sh*) true ;; *) false ;; esac; do
    target="$(ps -o ppid= -p "$target" | tr -d ' ')"
  done
  kill "-$FAKE_STAGE_KILL" "$target"
  exec /bin/sleep 300
fi
[ "${FAKE_FAIL_STAGE:-}" != "$name" ]
STUB
done
cat > "$fakes/stages/test-task-hook.py" <<'STUB'
import os, sys
name = "test-task-hook.py"
if not sys.argv[1].endswith(".build/debug/bellhop-hook"):
    sys.exit("task-hook stage got the wrong binary: %s" % sys.argv[1:])
with open(os.environ["FAKE_DIR"] + "/stages.log", "a") as f:
    f.write("|".join([name, os.environ["HOME"], os.environ["BELLHOP_HOME"], os.environ["CODEX_HOME"], os.environ["CFFIXED_USER_HOME"]]) + "\n")
with open(os.environ["FAKE_DIR"] + "/stagetmp.log", "a") as f:
    f.write(os.environ.get("TMPDIR", "UNSET") + "\n")
sys.exit(1 if os.environ.get("FAKE_FAIL_STAGE") == name else 0)
STUB
chmod +x "$fakes/mount" "$fakes/detach" "$fakes/rm" "$fakes/swift" "$fakes"/stages/*

fail=0
out=""
code=0
GOOD="Test run with 2870 tests in 100 suites passed after 3.2 seconds."

# run ARGS... : fresh state; runs test.sh with the fakes as a caller whose real HOME is
# $dir/caller-home. Extra variables come from the environment of the call (FAKE_*, BELLHOP_*).
run() {
  rm -rf "$dir"/{swift.log,stages.log,realhome.log,stagetmp.log,detach.log,rm.log,silent.pid} "$dir/tmp" "$dir/caller-home"
  mkdir -p "$dir/tmp" "$dir/caller-home"
  code=0
  out="$(env -u BELLHOP_TEST_MIN_TESTS -u BELLHOP_TEST_HOMES_PROVIDED -u BELLHOP_SWIFTPM_FLAGS -u BELLHOP_TEST_REAL_HOME \
    FAKE_DIR="$dir" FAKE_SWIFT_OUTPUT="${FAKE_SWIFT_OUTPUT-$GOOD}" \
    HOME="${RUN_HOME:-$dir/caller-home}" CFFIXED_USER_HOME="${RUN_HOME:-$dir/caller-home}" \
    BELLHOP_HOME="${RUN_HOME:-$dir/caller-home}/bellhop" CODEX_HOME="${RUN_HOME:-$dir/caller-home}/codex" \
    TMPDIR="$dir/tmp" BELLHOP_TEST_SWIFT="$fakes/swift" BELLHOP_TEST_STAGE_DIR="$fakes/stages" \
    BELLHOP_TEST_MOUNT="$fakes/mount" BELLHOP_TEST_DETACH="$fakes/detach" BELLHOP_TEST_RM="$fakes/rm" \
    ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
    ${RUN_WRAP[@]+"${RUN_WRAP[@]}"} "$SCRIPT" "$@" 2>&1)" || code=$?
}
RUN_ENV=()
RUN_WRAP=()
RUN_HOME=""

check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $(tail -n 14 <<<"$out")"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
# shellcheck disable=SC2329
ran() { [ -f "$dir/stages.log" ] && grep -q "^$1|" "$dir/stages.log"; }
# shellcheck disable=SC2329
never_ran() { ! ran "$1"; }
detach_count() { if [ -f "$dir/detach.log" ]; then wc -l < "$dir/detach.log" | tr -d ' '; else echo 0; fi; }
stage_count() { if [ -f "$dir/stages.log" ]; then wc -l < "$dir/stages.log" | tr -d ' '; else echo 0; fi; }

# The stage list is read from test.sh, so also check it against the disk: a stage line lost from
# test.sh, or a new scripts/test-*.sh never wired in, must fail here.
stage_list="$(printf '%s\n' "${shell_stages[@]}" | sort)"
disk_list="$(find scripts -maxdepth 1 -name 'test-*.sh' -exec basename {} \; | sort)"
out="on disk but not a stage: $(comm -13 <(echo "$stage_list") <(echo "$disk_list") | tr '\n' ' ')
a stage with no script on disk: $(comm -23 <(echo "$stage_list" | uniq) <(echo "$disk_list") | tr '\n' ' ')
listed more than once: $(echo "$stage_list" | uniq -d | tr '\n' ' ')"
check "test.sh runs every scripts/test-*.sh on disk as a stage" test "$stage_list" = "$disk_list"
check "test.sh lists no stage script twice" test -z "$(echo "$stage_list" | uniq -d)"
# shellcheck disable=SC2016  # the $stages is literal text in test.sh
check "test.sh runs the python task-hook stage" grep -qF 'python3 -I "$stages/test-task-hook.py"' "$SCRIPT"
check "the python task-hook script is on disk" test -f scripts/test-task-hook.py

# (a) A count above the floor passes, every stage runs once, and each reports a line.
run
check "all green exits 0" test "$code" -eq 0
check "all green says so" has "all stages passed"
check "the count is shown" has "swift test ran 2870 tests (floor 2000)"
check "every scripted stage ran once" test "$(stage_count)" -eq "$n_stages"
check "every script stage ran under the guard (its own TMPDIR)" test "$(grep -Ec '^/tmp/bellhop-run\.[A-Za-z0-9]+/$' "$dir/stagetmp.log")" -eq "$n_stages"
check "a stage prints one line with name, result and seconds" grep -Eqx '== release: PASS \([0-9]+s\)' <<<"$out"
check "the summary table has its own row for the release stage" grep -Eqx 'PASS +[0-9]+s  release' <<<"$out"
check "the summary table has its own row for the swift stage" grep -Eqx 'PASS +[0-9]+s  swift tests' <<<"$out"
check "the summary table follows the per-stage lines" grep -qx '== summary' <<<"$out"
check "the hook binary is built before the hook stages" grep -q "^build|build --product bellhop-hook|" "$dir/swift.log"
FAKE_SWIFT_OUTPUT='\xe2\x9c\x94 Test run with 2,870 tests in 100 suites passed after 3.2 seconds.' run
check "a glyph and a thousands comma still parse" has "swift test ran 2870 tests"
check "a glyph and comma count passes" test "$code" -eq 0
FAKE_SWIFT_OUTPUT="Test run with 1 test in 1 suite passed after 0.1 seconds.
$GOOD" run
check "the last count line wins" has "swift test ran 2870 tests"

# (b) Zero tests, or no count line at all, fails the Swift stage and the run.
FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run
check "zero tests exits non-zero" test "$code" -ne 0
check "zero tests is below the floor" has "ran 0 tests, below the floor of 2000"
check "zero tests names the swift stage" has "FAILED: swift tests"
FAKE_SWIFT_OUTPUT="Build complete!" run
check "no count line exits non-zero" test "$code" -ne 0
check "no count line says so" has "printed no \"Test run with N tests\" line"
check "no count line still runs the later stages" test "$(stage_count)" -eq "$n_stages"
FAKE_SWIFT_OUTPUT="" run
check "empty swift output exits non-zero" test "$code" -ne 0

# (c) Below the floor fails; the floor can be overridden.
FAKE_SWIFT_OUTPUT="Test run with 1999 tests in 90 suites passed after 3.2 seconds." run
check "one under the default floor exits non-zero" test "$code" -ne 0
check "one under the default floor says so" has "ran 1999 tests, below the floor of 2000"
FAKE_SWIFT_OUTPUT="Test run with 2000 tests in 90 suites passed after 3.2 seconds." run
check "exactly the default floor passes" test "$code" -eq 0
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=10)
FAKE_SWIFT_OUTPUT="Test run with 12 tests in 2 suites passed after 0.1 seconds." run
check "BELLHOP_TEST_MIN_TESTS lowers the floor" test "$code" -eq 0
FAKE_SWIFT_OUTPUT="Test run with 9 tests in 2 suites passed after 0.1 seconds." run
check "BELLHOP_TEST_MIN_TESTS=10 fails 9 tests" test "$code" -ne 0
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=many)
run
check "a non-numeric floor is a usage error" test "$code" -eq 2
for floor in 0 00; do
  RUN_ENV=("BELLHOP_TEST_MIN_TESTS=$floor")
  FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run
  check "a floor of '$floor' is a usage error" test "$code" -eq 2
  check "a floor of '$floor' runs nothing" test "$(stage_count)" -eq 0
done
RUN_ENV=()
FAKE_SWIFT_EXIT=1 run
check "a failing swift test exits non-zero" test "$code" -ne 0
check "a failing swift test reports its exit code" has "swift test exited 1"
FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT="E5RT encountered an exception" FAKE_SWIFT_EXIT=1 run
check "the exit message starts on its own line after unterminated output" grep -qx "swift test exited 1" <<<"$out"
FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT="$GOOD" run
check "the count message starts on its own line after unterminated output" grep -qx "swift test ran 2870 tests (floor 2000)" <<<"$out"

# A count line that says failed does not pass, even when swift exits 0.
FAKE_SWIFT_OUTPUT="Test run with 2870 tests in 100 suites failed after 3.2 seconds with 1 issue." run
check "a failed count line exits non-zero" test "$code" -ne 0
check "a failed count line says so" has "does not say passed"
check "a failed count line still runs the later stages" test "$(stage_count)" -eq "$n_stages"

# CI prefers Swift Testing issue events and validates console fallbacks against test sources.
issue_event() {
  printf '{"kind":"event","payload":{"kind":"issueRecorded","issue":{"isKnown":%s,"sourceLocation":{"fileID":"%s","line":%s%s}},"messages":[{"text":"Untrusted test message and argument"}]},"version":0}' \
    "${4:-false}" "$1" "$2" "${3:-}"
}
test_file=BellhopTests/IslandSurfaceTests.swift
location_fields=",\"column\":9,\"_filePath\":\"$PWD/Tests/$test_file\""
swift_events="$(issue_event "$test_file" 29 "$location_fields")"
swift_events="$swift_events
broken JSON
[]
$(issue_event "$test_file" 29 "$location_fields")
$(issue_event "$test_file" 30 ',"column":9' true)
$(issue_event "$test_file" '"31"')
$(issue_event "$test_file" true)
$(issue_event "$test_file" 31 ',"column":0')
$(issue_event "$test_file" 31 ',"_filePath":"/outside/IslandSurfaceTests.swift"')
$(issue_event 'BellhopTests/../IslandSurfaceTests.swift' 31)
$(issue_event 'BellhopTests/IslandSurfaceTests.swift%0A' 31)
$(issue_event 'BellhopTests/DoesNotExist.swift' 31)
$(issue_event "$test_file" 32 ",\"_filePath\":\"Tests/$test_file\"")"
for line in 33 34 35 36 37; do
  swift_events="$swift_events
$(issue_event "$test_file" "$line")"
done
swift_noise='✘ Test spoof() recorded an issue at IslandSurfaceTests.swift:42:9: Console noise'
RUN_ENV=(GITHUB_ACTIONS=true)
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$swift_noise" FAKE_SWIFT_EXIT=1 run unit
check "CI Swift failure preserves exit 1" test "$code" -eq 1
expected_annotations="::error file=Tests/$test_file,line=29,col=9::Swift Testing recorded a failure."
for line in 32 33 34 35; do
  expected_annotations="$expected_annotations
::error file=Tests/$test_file,line=$line::Swift Testing recorded a failure."
done
expected_annotations="$expected_annotations
::error::Failed test stages: swift tests. swift test exited 1."
check "CI uses only bounded unique test source locations and a fixed summary" \
  test "$(grep '^::error' <<<"$out")" = "$expected_annotations"
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT='' FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_EXIT=1 run unit
check "CI annotates structured Swift failures even when the console is empty" \
  test "$(grep '^::error' <<<"$out")" = "$expected_annotations"

console_issues="noise $swift_noise
✘ Test wrongFolder() recorded an issue at /outside/IslandSurfaceTests.swift:32:9: Untrusted message
✘ Test malformed() recorded an issue at IslandSurfaceTests.swift:0:9: Untrusted message
✘ Test ambiguous(value:) recorded an issue with 1 argument value → at IslandSurfaceTests.swift:41:9: at IslandSurfaceTests.swift:42:9: Untrusted message
✘ Test suitePass() passed after 0.01 seconds.
✘ Test standard() recorded an issue at IslandSurfaceTests.swift:26:9: Untrusted message
✘ Test standard() recorded an issue at IslandSurfaceTests.swift:26:9: Untrusted message
✘ Test parameterized(value:) recorded an issue with 1 argument value → untrusted at IslandSurfaceTests.swift:27:5: Untrusted message"
FAKE_SWIFT_EVENTS='{"payload":{"kind":"issueRecorded","issue":{"sourceLocation":{"line":6}}}}' \
  FAKE_SWIFT_OUTPUT="$console_issues" FAKE_SWIFT_EXIT=86 run unit
check "CI uses safe deduplicated console locations when Swift issue events have no source" \
  test "$(grep '^::error' <<<"$out")" = "::error file=Tests/$test_file,line=26,col=9::Swift Testing recorded a failure.
::error file=Tests/$test_file,line=27,col=5::Swift Testing recorded a failure.
::error::Failed test stages: swift tests. swift test exited 86."

suite_failure="✘ Suite UnverifiedTests failed after 0.12 seconds with 1 issue.
✘ Suite Defaults failed after 0.12 seconds with 1 issue.
✘ Suite IslandSurfaceTests failed after 0.12 seconds with 1 issue.
✘ Suite IslandSurfaceTests failed after 0.12 seconds with 1 issue."
suite_line="$(awk '/@Suite struct IslandSurfaceTests / { print NR; exit }' "Tests/$test_file")"
FAKE_SWIFT_OUTPUT="$suite_failure" FAKE_SWIFT_EXIT=1 run unit
check "CI links a failed suite to its verified declaration when issue locations are absent" \
  test "$(grep '^::error' <<<"$out")" = "::error file=Tests/$test_file,line=$suite_line::Swift Testing reported a failed suite.
::error::Failed test stages: swift tests. swift test exited 1."
FAKE_SWIFT_OUTPUT='FAIL: no output for 300 s
Started and not finished:
  Suite IslandSurfaceTests
  Suite UnverifiedTests
  Test argument()
Issues recorded before the hang:
  Suite SetupFirstSessionTests' FAKE_SWIFT_EXIT=124 run unit
check "CI identifies the watchdog and links only a verified suite in its unfinished section" \
  test "$(grep '^::error' <<<"$out")" = "::error::swift test exited 124 after the test watchdog timed out.
::error file=Tests/$test_file,line=$suite_line::Swift test watchdog reported an unfinished suite.
::error::Failed test stages: swift tests. swift test exited 124 after the test watchdog timed out."
FAKE_SWIFT_OUTPUT='' FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_EXIT=124 run
check "CI reports exit 124 without inventing a watchdog report" \
  test "$(grep '^::error' <<<"$out")" = '::error::swift test exited 124.
::error::Failed test stages: swift tests. swift test exited 124.'
check "CI reports a Swift exit 124 before later stages and still returns failure" \
  test "$code:$(awk '/^::error::swift test exited 124\.$/ { swift = NR } /^== hook build:/ && swift && NR > swift { print "early" }' <<<"$out")" = 1:early

lifecycle_event() {
  printf '{"kind":"event","payload":{"kind":"%s","testID":"%s","messages":[{"text":"Untrusted test arguments"}]},"version":0}' "$1" "$2"
}
test_definition() {
  printf '{"kind":"test","payload":{"kind":"%s","id":"%s","sourceLocation":{"fileID":"%s","line":%s,"column":6,"_filePath":"%s"}},"version":0}' \
    "$1" "$2" "$test_file" "$3" "$4"
}
suite_id=BellhopTests.IslandSurfaceTests
stalled_id="$suite_id/loadsBeforeTheFirstGearPressAndSharesAnInstanceWithSettings()/IslandSurfaceTests.swift:19:6"
partial_test=fullListWithApprovalReservesOnlyTheMeasuredUsageHeight
partial_line="$(awk -v name="$partial_test" '
  $1 == "func" && index($2, name "(") == 1 && previous ~ /^[[:blank:]]*@Test\(/ { print NR - 1; exit }
  { previous = $0 }
' "Tests/$test_file")"
partial_id="$suite_id/$partial_test(count:)/${test_file##*/}:$partial_line:6"
ended_id="$suite_id/ended()/IslandSurfaceTests.swift:26:6"
skipped_id="$suite_id/skipped()/IslandSurfaceTests.swift:27:6"
outside_id="$suite_id/outside()/IslandSurfaceTests.swift:28:6"
unfinished_events="$(test_definition function "$stalled_id" 19 "$PWD/Tests/$test_file")
$(test_definition function "$outside_id" 28 /outside/IslandSurfaceTests.swift)
$(test_definition suite "$suite_id" "$suite_line" "$PWD/Tests/$test_file")
$(lifecycle_event testStarted "$suite_id")
$(lifecycle_event testStarted "$ended_id")
$(lifecycle_event testEnded "$ended_id")
$(lifecycle_event testStarted "$stalled_id")
$(lifecycle_event testStarted "$stalled_id")
$(lifecycle_event testStarted "$skipped_id")
$(lifecycle_event testSkipped "$skipped_id")
$(lifecycle_event testStarted "$partial_id")
$(lifecycle_event testCaseEnded "$partial_id")
$(lifecycle_event testStarted "$outside_id")
$(lifecycle_event testStarted "$suite_id/invalid()/../IslandSurfaceTests.swift:18:6")
$(lifecycle_event testStarted "$suite_id/invalid()/DoesNotExist.swift:18:6")
{\"kind\":\"event\",\"payload\":{\"kind\":\"testStarted\",\"testID\":[]}}
{\"kind\":\"event\",\"payload\":{\"kind\":\"testEnded\""
FAKE_SWIFT_EVENTS="$swift_events
$unfinished_events" FAKE_SWIFT_OUTPUT="$suite_failure" FAKE_SWIFT_EXIT=124 run unit
check "CI exit 124 prioritizes unfinished functions over earlier issues and omits ended, skipped, suites and invalid records" \
  test "$(grep '^::error' <<<"$out")" = "::error::swift test exited 124.
::error file=Tests/$test_file,line=19,col=6::Swift Testing started this test and did not report it finished before exit 124.
::error file=Tests/$test_file,line=$partial_line,col=6::Swift Testing started this test and did not report it finished before exit 124.
::error file=Tests/$test_file,line=29,col=9::Swift Testing recorded a failure.
::error file=Tests/$test_file,line=32::Swift Testing recorded a failure.
::error file=Tests/$test_file,line=33::Swift Testing recorded a failure.
::error::Failed test stages: swift tests. swift test exited 124."
FAKE_SWIFT_EVENTS="$unfinished_events" FAKE_SWIFT_OUTPUT='' FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_EXIT=143 run unit
check "CI does not report unfinished functions on a Swift signal exit" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test exited 143.'
FAKE_SWIFT_OUTPUT='Build complete!' run unit
check "CI distinguishes a successful Swift exit with no test count" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test exited 0 without reporting a test count.'
FAKE_SWIFT_OUTPUT='Test run with 1 test passed after 0.1 seconds.' run unit
check "CI distinguishes a Swift test count below the floor" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test exited 0 but ran fewer tests than the configured minimum.'
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$console_issues
$GOOD" run unit
check "CI passing Swift run emits no annotations" test -z "$(grep '^::error' <<<"$out")"
FAKE_BUILD_FAILS=1 run hook
check "CI hook failure emits one stage summary even without Swift" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: hook build, task-hook, hook'
RUN_ENV=()
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$console_issues" FAKE_SWIFT_EXIT=1 run unit
check "local Swift failure emits no annotations" test -z "$(grep '^::error' <<<"$out")"

# (d) A focused run needs only one test, runs only the Swift stage, and passes the filter on.
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter Foo
check "unit --filter with 3 tests exits 0" test "$code" -eq 0
check "unit --filter shows the floor of 1" has "swift test ran 3 tests (floor 1)"
check "unit --filter reaches swift test" grep -q "^test|test --filter Foo" "$dir/swift.log"
check "unit runs no stage script" test "$(stage_count)" -eq 0
check "unit does not build the hook" test "$(grep -c '^build|' "$dir/swift.log" || true)" -eq 0
FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run unit --filter Foo
check "unit --filter with 0 tests fails" test "$code" -ne 0
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter 'Alpha test|Beta test'
check "a filter with a space and a | reaches swift test as one argument" \
  bash -c 'grep -qxF -- "Alpha test|Beta test" "$1" && [ "$(grep -cxF -- --filter "$1")" -eq 1 ] && [ "$(grep -c "Alpha\|Beta" "$1")" -eq 1 ]' _ "$dir/test.args"
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit
check "unit without a filter still uses the full floor" test "$code" -ne 0
run hook
check "hook runs the two hook stages only" test "$(stage_count)" -eq 2
check "hook does not run swift test" test "$(grep -c '^test|' "$dir/swift.log" || true)" -eq 0

# (e) A failing stage no longer hides the later ones.
FAKE_FAIL_STAGE=test-hook.sh run
check "a failing stage exits non-zero" test "$code" -ne 0
check "the failing stage is reported FAIL" has "== hook: FAIL ("
check "the summary names the failed stage" has "FAILED: hook"
check "a stage after the failure still ran" ran test-release.sh
check "the last stage still ran" ran test-test-entry.sh
check "stages before the failure passed" has "== task-hook: PASS ("
FAKE_FAIL_STAGE=test-release-workflow.sh run
check "a failing release-workflow stage is named" has "FAILED: release-workflow"
check "the stage after release-workflow still ran" ran test-homebrew-cask.sh
FAKE_FAIL_STAGE=test-task-hook.py run
check "a failing python stage exits non-zero" test "$code" -ne 0
check "a failing python stage still lets the hook stage run" ran test-hook.sh
FAKE_SWIFT_EXIT=1 run
check "a failing swift stage does not stop the stages after it" test "$(stage_count)" -eq "$n_stages"
FAKE_FAIL_STAGE=test-release.sh FAKE_SWIFT_EXIT=1 run
check "two failures are both named" has "FAILED: swift tests, release"
FAKE_BUILD_FAILS=1 run
check "a failed hook build exits non-zero" test "$code" -ne 0
check "a failed hook build is reported" has "== hook build: FAIL ("
check "the failed build and both skipped stages are named in FAILED" has "FAILED: hook build, task-hook, hook"
check "a NOT RUN stage has its own summary row" grep -Eqx 'NOT RUN +- +task-hook' <<<"$out"
check "the hook stages are NOT RUN after a failed build" has "== hook: NOT RUN (hook build failed)"
check "the task-hook stage is NOT RUN after a failed build" has "== task-hook: NOT RUN (hook build failed)"
check "the hook test never ran against a stale binary" never_ran test-hook.sh
check "later stages still ran after a failed build" ran test-release.sh

# (f) Stages run under throwaway homes, not the caller's, and the homes are removed afterwards.
run
caller="$dir/caller-home"
check "stages do not run under the caller's HOME" test "$(grep -c "|$caller" "$dir/stages.log" || true)" -eq 0
check "every stage gets a HOME under TMPDIR" test "$(grep -c "^[^|]*|$dir/tmp/bellhop-test-home\\.[^|/]*|" "$dir/stages.log")" -eq "$n_stages"
check "BELLHOP_HOME and CODEX_HOME sit under that HOME" grep -Eq "^test-release\\.sh\\|($dir/tmp/[^|]*)\\|\\1/bellhop\\|\\1/codex\\|\\1\$" "$dir/stages.log"
check "swift runs under the same temp home" grep -q "^test|.*|$dir/tmp/bellhop-test-home\\.[^|/]*|" "$dir/swift.log"
check "the temp home is removed after the run" test -z "$(ls -A "$dir/tmp")"
FAKE_FAIL_STAGE=test-hook.sh run
check "the temp home is removed after a failing run" test -z "$(ls -A "$dir/tmp")"

prov_early="$dir/provided-early"
mkdir -p "$prov_early"
# Cleanup: a mount under the temp home (Xcode mounts the Metal toolchain image there) is detached
# before the home is removed, deepest first; mounts elsewhere are left alone.
check "no mounts, no detach" test ! -e "$dir/detach.log"
check "no mounts, no note" lacks "note: detached"
FAKE_MOUNTS=1 run
check "a run with mounts under the temp home exits 0" test "$code" -eq 0
check "exactly the two mounts under the temp home are detached" test "$(detach_count)" -eq 2
check "the inner mount is detached first" grep -Eq "^detach $dir/tmp/bellhop-test-home\\.[^/]*/Library/Developer/DVTDownloads/MetalToolchain/mounts/abc/inner home=present\$" <(sed -n 1p "$dir/detach.log")
check "the outer mount is detached second" grep -Eq "^detach $dir/tmp/bellhop-test-home\\.[^/]*/Library/Developer/DVTDownloads/MetalToolchain/mounts/abc home=present\$" <(sed -n 2p "$dir/detach.log")
check "a lookalike prefix and a mount elsewhere are not detached" test "$(grep -c -e '-other' -e caller-home "$dir/detach.log" || true)" -eq 0
check "the temp home is removed after detaching" test -z "$(ls -A "$dir/tmp")"
check "each detach prints one note on stderr (inner)" test "$(grep -c '^note: detached .*/mounts/abc/inner from the temp home$' <<<"$out")" -eq 1
check "each detach prints one note on stderr (outer)" test "$(grep -c '^note: detached .*/mounts/abc from the temp home$' <<<"$out")" -eq 1
check "no note for a mount outside the temp home" test "$(grep -c '^note: detached' <<<"$out")" -eq 2
case "$(uname -s)" in
  Darwin) rm_flag=-rfx ;;
  *) rm_flag="-rf --one-file-system" ;;
esac
check "rm never crosses a mount point ($rm_flag)" grep -q "^$rm_flag $dir/tmp/bellhop-test-home\\." "$dir/rm.log"
FAKE_MOUNTS=1 FAKE_DETACH_PLAIN_FAILS=1 run
check "a failed plain detach is retried with -force" test "$(grep -c '^detach -force ' "$dir/detach.log")" -eq 2
check "a forced detach lets the run exit 0" test "$code" -eq 0
# A detach that fails both ways prints no note, leaves the removal to warn once, and keeps the status.
FAKE_MOUNTS=1 FAKE_DETACH_FAILS=1 FAKE_RM_FAILS=1 run
check "a detach that fails both ways is tried plain and forced for each mount" test "$(detach_count)" -eq 4
check "a detach that fails both ways prints no detached note" lacks "note: detached"
check "a detach that fails both ways leaves one removal warning" test "$(grep -c '^warning: could not remove the temp home ' <<<"$out")" -eq 1
check "a detach that fails both ways does not change a passing run" test "$code" -eq 0
FAKE_MOUNTS=1 FAKE_DETACH_FAILS=1 FAKE_RM_FAILS=1 FAKE_FAIL_STAGE=test-hook.sh run
check "a detach that fails both ways does not change a failing run" test "$code" -eq 1
check "a failing run with a failed detach prints no detached note" lacks "note: detached"
case "$dir" in
  /var/*|/tmp/*|/private/*)
    case "$dir" in /private/*) other="${dir#/private}" ;; *) other="/private$dir" ;; esac
    FAKE_MOUNTS=canon run
    check "a mount spelled the other way (/private) is still found" grep -Eq "^detach $other/tmp/bellhop-test-home\\.[^/]*/mnt home=present\$" "$dir/detach.log" ;;
esac
RUN_HOME="$prov_early"
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1)
FAKE_MOUNTS=1 FAKE_RM_FAILS=1 run
check "provided homes are never detached" test ! -e "$dir/detach.log"
check "provided homes are never removed" test -d "$prov_early"
check "provided homes print no cleanup warning" lacks "could not remove"
RUN_ENV=()
RUN_HOME=""

# A removal that fails prints one warning and never changes the exit status.
FAKE_RM_FAILS=1 run
check "a passing run still exits 0 when removal fails" test "$code" -eq 0
check "a passing run still says all stages passed" has "all stages passed"
check "one warning names the leftover temp home" test "$(grep -c '^warning: could not remove the temp home '"$dir"'/tmp/bellhop-test-home\.' <<<"$out")" -eq 1
check "the warning counts rm's lines instead of printing them" has "(5 error lines from rm)"
check "none of rm's own output is shown" lacks "Read-only file system"
FAKE_RM_FAILS=1 FAKE_FAIL_STAGE=test-hook.sh run
check "a failing run keeps exit 1 when removal fails" test "$code" -eq 1
check "a failing run still warns once" test "$(grep -c '^warning: could not remove' <<<"$out")" -eq 1
FAKE_RM_FAILS=1 FAKE_SWIFT_KILL=TERM run
check "SIGTERM keeps exit 143 when removal fails" test "$code" -eq 143

# The caller's original HOME is handed to the stages in BELLHOP_TEST_REAL_HOME (test-hook.sh looks
# for the bundled Codex there) and is never written to.
run
check "every stage gets the caller's original HOME as BELLHOP_TEST_REAL_HOME" \
  test "$(grep -cx "$caller" "$dir/realhome.log")" -eq "$n_shell"
check "the caller's HOME is left empty" test -z "$(ls -A "$caller")"
RUN_ENV=(BELLHOP_TEST_REAL_HOME=/already/set)
run
check "an already-set BELLHOP_TEST_REAL_HOME is kept" test "$(grep -cx /already/set "$dir/realhome.log")" -eq "$n_shell"
RUN_ENV=()

# No swift log is left behind, after a pass, a failure, or a signal.
check "no swift log remains after a passing run" test -z "$(ls -A "$dir/tmp")"
FAKE_SWIFT_EXIT=1 run
check "no swift log remains after a failing run" test -z "$(ls -A "$dir/tmp")"
FAKE_SWIFT_KILL=TERM run
check "SIGTERM exits 143" test "$code" -eq 143
check "SIGTERM leaves no swift log or temp home" test -z "$(ls -A "$dir/tmp")"
check "SIGTERM stops before the later stages" test "$(stage_count)" -eq 0
# A shell started in the background (cron, `&` in a script) inherits SIGINT ignored and cannot trap it.
if [ "$(bash -c 'kill -INT $$; echo ignored' 2>/dev/null)" = ignored ]; then
  echo "skip SIGINT checks: SIGINT is ignored in this environment"
else
  FAKE_SWIFT_KILL=INT run
  check "SIGINT exits 130" test "$code" -eq 130
  check "SIGINT leaves no swift log or temp home" test -z "$(ls -A "$dir/tmp")"
fi
FAKE_SWIFT_KILL=HUP run
check "SIGHUP exits 129" test "$code" -eq 129
check "SIGHUP leaves no swift log or temp home" test -z "$(ls -A "$dir/tmp")"

# A signal sent to test.sh alone (not to its process group) while swift test is running and silent:
# test.sh must pass it on, stop swift test and exit with the signal's status, leaving no temp file and
# no fake behind. Bash holds a trap back while a foreground command runs, so a test.sh that waits on
# the guard in the foreground does not act until swift test ends. The fake is silent and never prints
# the run marker, so nothing ends it but the signal; the case runs under a guard of its own so that a
# test.sh that does not react fails the check, instead of hanging this file, once the guard has seen
# no output for BELLHOP_TEST_HANG_SECONDS.
running() { # PID: alive and not a zombie
  local state
  kill -0 "$1" 2>/dev/null || return 1
  state="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1
  case "$state" in ''|Z*) return 1 ;; *) return 0 ;; esac
}
# shellcheck disable=SC2329
silent_fake_started() { [ -s "$dir/silent.pid" ]; }
# shellcheck disable=SC2329
silent_fake_gone() { silent_fake_started && ! running "$(cat "$dir/silent.pid")"; }
# shellcheck disable=SC2329
leftovers_none() { test -z "$(ls -A "$dir/tmp")"; }
silent_specs="TERM:143 HUP:129"
if [ "$(bash -c 'kill -INT $$; echo ignored' 2>/dev/null)" != ignored ]; then silent_specs="INT:130 $silent_specs"; fi
for spec in $silent_specs; do
  sig="${spec%%:*}"
  want="${spec#*:}"
  RUN_WRAP=("$PWD/scripts/hang-guard.sh" -- env "TMPDIR=$dir/tmp")
  RUN_ENV=(BELLHOP_TEST_HANG_SECONDS=20)
  FAKE_SWIFT_SILENT=1 FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT="" FAKE_SWIFT_KILL="$sig" run unit
  check "SIG$sig to test.sh alone, with a silent swift test, exits $want" test "$code" -eq "$want"
  check "SIG$sig to test.sh alone had a swift test to stop" silent_fake_started
  check "SIG$sig to test.sh alone stops swift test" silent_fake_gone
  check "SIG$sig to test.sh alone leaves no temp file or temp home" leftovers_none
  if [ -s "$dir/silent.pid" ] && running "$(cat "$dir/silent.pid")"; then kill -KILL "$(cat "$dir/silent.pid")" 2>/dev/null || true; fi
done
RUN_WRAP=()
RUN_ENV=()

# The same for a script stage: a signal to test.sh alone while a stage is silent stops the stage, and
# no later stage runs. The case runs under a guard of its own so that a test.sh that does not react
# fails the check instead of hanging this file.
for spec in $silent_specs; do
  sig="${spec%%:*}"
  want="${spec#*:}"
  RUN_WRAP=("$PWD/scripts/hang-guard.sh" -- env "TMPDIR=$dir/tmp")
  RUN_ENV=(BELLHOP_TEST_HANG_SECONDS=20)
  FAKE_SILENT_STAGE=test-hook.sh FAKE_STAGE_KILL="$sig" run
  check "SIG$sig to test.sh alone, with a silent script stage, exits $want" test "$code" -eq "$want"
  check "SIG$sig to test.sh alone had a script stage to stop" silent_fake_started
  check "SIG$sig to test.sh alone stops the script stage" silent_fake_gone
  check "SIG$sig to test.sh alone is acted on at once, not when the guard gives up on the stage" lacks "no output for"
  check "SIG$sig to test.sh alone runs no stage after the silent one" never_ran test-release.sh
  check "SIG$sig to test.sh alone, in a script stage, leaves no temp file or temp home" leftovers_none
  if [ -s "$dir/silent.pid" ] && running "$(cat "$dir/silent.pid")"; then kill -KILL "$(cat "$dir/silent.pid")" 2>/dev/null || true; fi
done
RUN_WRAP=()
RUN_ENV=()

# The hook build is guarded too: a signal to test.sh alone while the build is silent stops the build
# at once, and no hook stage runs. The build never prints "Build complete", so the guard does not
# count its silence: only the signal can end it.
for spec in $silent_specs; do
  sig="${spec%%:*}"
  want="${spec#*:}"
  RUN_WRAP=("$PWD/scripts/hang-guard.sh" -- env "TMPDIR=$dir/tmp")
  RUN_ENV=(BELLHOP_TEST_HANG_SECONDS=20)
  FAKE_BUILD_SILENT=1 FAKE_BUILD_KILL="$sig" run
  check "SIG$sig to test.sh alone, with a silent hook build, exits $want" test "$code" -eq "$want"
  check "SIG$sig to test.sh alone had a hook build to stop" silent_fake_started
  check "SIG$sig to test.sh alone stops the hook build" silent_fake_gone
  check "SIG$sig to test.sh alone is acted on at once during the hook build" lacks "no output for"
  check "SIG$sig to test.sh alone runs no hook stage after the silent build" never_ran test-hook.sh
  check "SIG$sig to test.sh alone, in the hook build, leaves no temp file or temp home" leftovers_none
  if [ -s "$dir/silent.pid" ] && running "$(cat "$dir/silent.pid")"; then kill -KILL "$(cat "$dir/silent.pid")" 2>/dev/null || true; fi
done
RUN_WRAP=()
RUN_ENV=()

# A signal that arrives while a stage is being set up is acted on even when the setup then fails: the
# fake mkfifo sends test.sh the signal and fails. Without a signal the failure is the stage's only.
mkdir -p "$fakes/mkfifobin"
cat > "$fakes/mkfifobin/mkfifo" <<'STUB'
#!/bin/bash
[ -z "${FAKE_MKFIFO_SIGNAL:-}" ] || kill "-$FAKE_MKFIFO_SIGNAL" "$PPID"
exit 1
STUB
chmod +x "$fakes/mkfifobin/mkfifo"
RUN_ENV=("PATH=$fakes/mkfifobin:$PATH")
for spec in TERM:143 HUP:129; do
  sig="${spec%%:*}"
  want="${spec#*:}"
  FAKE_MKFIFO_SIGNAL="$sig" run
  check "SIG$sig during a failed stage setup exits $want" test "$code" -eq "$want"
  check "SIG$sig during a failed stage setup runs no stage" test "$(stage_count)" -eq 0
  check "SIG$sig during a failed stage setup leaves no temp file or temp home" test -z "$(ls -A "$dir/tmp")"
done
run
check "a failed stage setup without a signal fails the stage" has "== swift tests: FAIL ("
check "a failed stage setup without a signal does not stop the run" has "== hang-guard: FAIL ("
check "a failed stage setup without a signal exits 1" test "$code" -eq 1
RUN_ENV=()

# (g) Homes made by the gate are used as given, and none are created.
prov="$dir/provided-home"
mkdir -p "$prov"
RUN_HOME="$prov"
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1)
run
check "provided homes exit 0" test "$code" -eq 0
check "provided homes reach every stage" test "$(grep -c "^[^|]*|$prov|$prov/bellhop|$prov/codex|$prov\$" "$dir/stages.log")" -eq "$n_stages"
check "no temp home is made when homes are provided" test -z "$(ls -A "$dir/tmp")"
check "provided homes are not removed" test -d "$prov"
check "provided homes leave BELLHOP_TEST_REAL_HOME unset" test "$(grep -cx UNSET "$dir/realhome.log")" -eq "$n_shell"
FAKE_SWIFT_EXIT=1 run
check "no swift log remains after a failing run with provided homes" test -z "$(ls -A "$dir/tmp")"
check "provided homes get no swift log either" test -z "$(ls -A "$prov")"
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1 BELLHOP_TEST_REAL_HOME=/owner/home)
run
check "provided homes keep an already-set BELLHOP_TEST_REAL_HOME" test "$(grep -cx /owner/home "$dir/realhome.log")" -eq "$n_shell"
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1)
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1 BELLHOP_HOME=)
run
check "provided homes with an empty variable is a usage error" test "$code" -eq 2
check "the empty variable is named" has "needs BELLHOP_HOME set"
check "nothing ran after the empty-variable error" test "$(stage_count)" -eq 0
RUN_ENV=()
RUN_HOME=""

# BELLHOP_SWIFTPM_FLAGS reaches both the test and the hook build calls.
RUN_ENV=(BELLHOP_SWIFTPM_FLAGS=--disable-sandbox)
run
check "BELLHOP_SWIFTPM_FLAGS reaches swift test" grep -q "^test|test --disable-sandbox" "$dir/swift.log"
check "BELLHOP_SWIFTPM_FLAGS reaches the hook build" grep -q "^build|build --disable-sandbox --product bellhop-hook" "$dir/swift.log"
RUN_ENV=()

# (h) Usage errors.
run --bogus
check "an unknown option is a usage error" test "$code" -eq 2
run bogus
check "an unknown stage is a usage error" test "$code" -eq 2
run unit extra
check "an extra argument is a usage error" test "$code" -eq 2
run unit --filter
check "--filter without a pattern is a usage error" test "$code" -eq 2
run hook --filter Foo
check "--filter outside unit is a usage error" test "$code" -eq 2
run all --filter Foo
check "--filter with all is a usage error" test "$code" -eq 2
check "a usage error runs nothing" test "$(stage_count)" -eq 0

# Self-check: the same script, started the way a nested run is, with the caller's environment full of
# another test.sh's homes and BELLHOP_TEST_* values, must still pass.
# One dot per line of the nested run, so that the guard test.sh runs this script under sees output.
if [ -z "${BELLHOP_TEST_ENTRY_NESTED:-}" ]; then
  nested=0
  mkdir -p "$dir/nested-home/bellhop" "$dir/nested-home/codex"
  BELLHOP_TEST_ENTRY_NESTED=1 BELLHOP_TEST_REAL_HOME=/somewhere/else BELLHOP_TEST_HOMES_PROVIDED=1 \
    HOME="$dir/nested-home" CFFIXED_USER_HOME="$dir/nested-home" BELLHOP_HOME="$dir/nested-home/bellhop" \
    CODEX_HOME="$dir/nested-home/codex" BELLHOP_TEST_MIN_TESTS=1 BELLHOP_TEST_SWIFT=/usr/bin/false \
    BELLHOP_TEST_STAGE_DIR=/nowhere BELLHOP_TEST_MOUNT=/usr/bin/false BELLHOP_TEST_DETACH=/usr/bin/false \
    BELLHOP_TEST_RM=/usr/bin/false FAKE_MOUNTS=1 FAKE_RM_FAILS=1 BELLHOP_SWIFTPM_FLAGS=--bogus FAKE_FAIL_STAGE=test-hook.sh \
    bash "$0" 2>&1 | tee "$dir/nested.log" | while IFS= read -r _; do printf .; done || nested=$?
  echo
  code=$nested; out="$(grep -v '^ok' "$dir/nested.log" | tail -n 14)"
  check "the script passes with another test.sh's environment in its caller" test "$nested" -eq 0
fi

[ "$fail" -eq 0 ] && echo "test entry tests passed"
exit "$fail"
