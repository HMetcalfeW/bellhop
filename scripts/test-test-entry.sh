#!/usr/bin/env bash
# Tests scripts/test.sh with a fake swift and fake stage scripts: no build, no real suite, no real homes.
# --caller-env runs only caller_env_cases, as its own nested run does.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."
only_caller_env=0
case "${1:-}" in
  '') ;;
  --caller-env) only_caller_env=1 ;;
  *) echo "Usage: scripts/test-test-entry.sh [--caller-env]" >&2; exit 2 ;;
esac
SCRIPT="$PWD/scripts/test.sh"
# This script runs as a stage of scripts/test.sh (and of gate.sh), which export their own homes and
# BELLHOP_TEST_* values. Scrub every variable test.sh reads so each case starts from a known state.
unset GITHUB_ACTIONS FAKE_SWIFT_EVENTS \
      BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS BELLHOP_TEST_SWIFT \
      BELLHOP_TEST_STAGE_DIR BELLHOP_SWIFTPM_FLAGS FAKE_SWIFT_OUTPUT FAKE_SWIFT_EXIT FAKE_SWIFT_KILL FAKE_SWIFT_KILL_B FAKE_SWIFT_SILENT_B \
      FAKE_BUILD_FAILS FAKE_BUILD_SILENT FAKE_BUILD_KILL FAKE_FAIL_STAGE FAKE_SWIFT_NO_NEWLINE FAKE_SWIFT_SILENT FAKE_SILENT_STAGE FAKE_STAGE_KILL \
      FAKE_MKFIFO_SIGNAL FAKE_SWIFT_OUTPUT_B FAKE_SWIFT_EXIT_B FAKE_SWIFT_EVENTS_B BELLHOP_TEST_BLOCKING_LIST \
      BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM FAKE_MOUNTS FAKE_DETACH_PLAIN_FAILS FAKE_DETACH_FAILS FAKE_RM_FAILS \
      BELLHOP_BUILD_SLOT_HELD BELLHOP_BUILD_SLOTS BELLHOP_BUILD_SLOTS_REPORT_SECONDS BELLHOP_BUILD_SLOTS_NO_KQUEUE FAKE_SLOT_PROBE

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-test-entry.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd)"
fakes="$dir/fakes"
mkdir -p "$fakes/stages" "$dir/tmp" "$dir/caller-home"
# Every test.sh run here queues in this directory, never for the slots real runs share.
export BELLHOP_BUILD_SLOTS_DIR="$dir/slots"
# Under FAKE_SLOT_PROBE, the fake swift and stages log how many slots are held and what marker they got.
cat > "$fakes/probe.py" <<'STUB'
import fcntl, os, sys
held = 0
for name in ("slot-1", "slot-2"):
    try:
        fd = os.open(os.path.join(os.environ["BELLHOP_BUILD_SLOTS_DIR"], name), os.O_RDWR)
    except OSError:
        continue
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        held += 1
    os.close(fd)
print("%s|%d|%s" % (sys.argv[1], held, os.environ.get("BELLHOP_BUILD_SLOT_HELD", "UNSET")))
STUB

# Fake swift: logs its args and homes. FAKE_SWIFT_* and FAKE_BUILD_* set its output, exit status, silence and
# the signal it sends test.sh. Pass B (--no-parallel) reads the _B variants and logs to test.args.B.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "$1|$*|$HOME|$BELLHOP_HOME" >> "$FAKE_DIR/swift.log"
[ -z "${FAKE_SLOT_PROBE:-}" ] || python3 -I "$FAKE_DIR/fakes/probe.py" "swift-$1" >> "$FAKE_DIR/slot.log"
case "$1" in
  test) pass=""
        for arg in "$@"; do [ "$arg" != --no-parallel ] || pass=_B; done
        out_var="FAKE_SWIFT_OUTPUT$pass"; exit_var="FAKE_SWIFT_EXIT$pass"; events_var="FAKE_SWIFT_EVENTS$pass"
        kill_var="FAKE_SWIFT_KILL$pass"; silent_var="FAKE_SWIFT_SILENT$pass"
        printf '%s\n' "$@" > "$FAKE_DIR/test.args${pass/_/.}"  # one argument per line, which "$*" in the log cannot show
        if [ -n "${!events_var:-}" ]; then
          while [ "$1" != --event-stream-output-path ]; do shift; done
          printf '%s\n' "${!events_var}" > "$2"
        fi
        printf '%b' "${!out_var}"; [ -n "${FAKE_SWIFT_NO_NEWLINE:-}" ] || echo
        [ -z "${!silent_var:-}" ] || echo $$ > "$FAKE_DIR/silent.pid"
        if [ -n "${!kill_var:-}" ]; then
          # Send the signal to the first ancestor outside the guard and its pipeline subshell.
          target="$PPID"
          while case "$(ps -o args= -p "$target")" in *hang-guard.sh*) true ;; *) false ;; esac; do
            target="$(ps -o ppid= -p "$target" | tr -d ' ')"
          done
          kill "-${!kill_var}" "$target"
        fi
        # exec, so that the pid recorded above is the process that sleeps and no child is left behind.
        [ -z "${!silent_var:-}" ] || exec /bin/sleep 300
        exit "${!exit_var:-0}" ;;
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
# Fake mount, detach and rm for the cleanup. FAKE_MOUNTS=1 lists two nested mounts under the temp HOME
# (outer first), a lookalike prefix and one elsewhere. FAKE_MOUNTS=canon lists one mount under HOME spelled
# the other way, with /private added or removed (/var/x and /private/var/x are the same folder).
# FAKE_DETACH_FAILS, FAKE_DETACH_PLAIN_FAILS and FAKE_RM_FAILS make them fail.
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
# Fake stage scripts, one per `bash "$stages/test-*.sh"` line read from test.sh. Each logs its homes and
# TMPDIR. FAKE_FAIL_STAGE fails one. The stage that FAKE_SILENT_STAGE names signals test.sh with
# FAKE_STAGE_KILL and stays silent. test-task-hook.py, the python stage, is faked below.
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
[ -z "${FAKE_SLOT_PROBE:-}" ] || python3 -I "$FAKE_DIR/fakes/probe.py" "$name" >> "$FAKE_DIR/slot.log"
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
GOOD="Test run with 6870 tests in 100 suites passed after 3.2 seconds."
GOOD_B="Test run with 660 tests in 5 suites passed after 1.2 seconds."

# run ARGS... : fresh state; runs test.sh with the fakes as a caller whose real HOME is
# $dir/caller-home. Extra variables come from the environment of the call (FAKE_*, BELLHOP_*).
run() {
  rm -rf "$dir"/{swift.log,test.args,test.args.B,stages.log,realhome.log,stagetmp.log,detach.log,rm.log,silent.pid,slot.log} "$dir/tmp" "$dir/caller-home"
  mkdir -p "$dir/tmp" "$dir/caller-home"
  code=0
  out="$(env -u BELLHOP_TEST_MIN_TESTS -u BELLHOP_TEST_HOMES_PROVIDED -u BELLHOP_SWIFTPM_FLAGS -u BELLHOP_TEST_REAL_HOME \
    FAKE_DIR="$dir" FAKE_SWIFT_OUTPUT="${FAKE_SWIFT_OUTPUT-$GOOD}" FAKE_SWIFT_OUTPUT_B="${FAKE_SWIFT_OUTPUT_B-$GOOD_B}" \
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
# shellcheck disable=SC2329
leftovers_none() { test -z "$(ls -A "$dir/tmp")"; }
detach_count() { if [ -f "$dir/detach.log" ]; then wc -l < "$dir/detach.log" | tr -d ' '; else echo 0; fi; }
stage_count() { if [ -f "$dir/stages.log" ]; then wc -l < "$dir/stages.log" | tr -d ' '; else echo 0; fi; }

# The compiler and linker flags of the last Swift test run, which the hook build must take too, and no others.
test_flags=""
read_test_flags() {
  test_flags="$(grep -xE -A 1 -- '-X(swiftc|linker)' "$dir/test.args" | grep -vx -- -- | paste -s -d ' ' - || true)"
}
# shellcheck disable=SC2329  # these are invoked through check
flags_match_toolchain() {
  if [ -d /Library/Developer/CommandLineTools/Library/Developer/Frameworks/Testing.framework ]; then
    [ -n "$test_flags" ]
  else
    [ -z "$test_flags" ]
  fi
}
# shellcheck disable=SC2329
hook_built_as() { test "$(grep '^build|' "$dir/swift.log" | cut -d'|' -f2)" = "$1${test_flags:+ $test_flags}"; }

prov="$dir/provided-home"

# Every probe of the last run saw exactly one slot held, and the marker.
# shellcheck disable=SC2329
one_slot_throughout() { [ -s "$dir/slot.log" ] && ! grep -qv '|1|1$' "$dir/slot.log"; }
# The holder goes just after test.sh does, so wait for it. The cap only bounds a broken run.
# shellcheck disable=SC2329
slot_released() {
  local end=$((SECONDS + 120))
  until [ "$(python3 -I "$fakes/probe.py" x | cut -d'|' -f2)" = 0 ]; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
slot_checks() { # MODE
  check "$1 holds one build slot throughout" one_slot_throughout
  check "$1 releases the slot" slot_released
}

# Cases whose result can depend on the caller's environment. The nested run at the end fills it with another
# test.sh's variables and runs only these, so between them they must read every variable it sets.
caller_env_cases() {
  local caller="$dir/caller-home" rm_flag
  FAKE_SLOT_PROBE=1 run
  read_test_flags
  check "the run holds one build slot, and what it runs is told so" one_slot_throughout
  check "the slot is released after the run" slot_released
  check "all green exits 0" test "$code" -eq 0
  check "the Swift tests get extra flags only where the framework needs them" flags_match_toolchain
  check "all green says so" has "all stages passed"
  check "all green leaves no temp file or temp home" leftovers_none
  check "the summed count and each pass are shown" has "swift test ran 7530 tests (floor 6760): pass A 6870, pass B 660"
  check "every scripted stage ran once" test "$(stage_count)" -eq "$n_stages"
  check "every script stage ran under the guard (its own TMPDIR)" test "$(grep -Ec '^/tmp/bellhop-run\.[A-Za-z0-9]+/$' "$dir/stagetmp.log")" -eq "$n_stages"
  check "a stage prints one line with name, result and seconds" grep -Eqx '== release: PASS \([0-9]+s\)' <<<"$out"
  check "the summary table has its own row for the release stage" grep -Eqx 'PASS +[0-9]+s  release' <<<"$out"
  check "the summary table has its own row for the swift stage" grep -Eqx 'PASS +[0-9]+s  swift tests' <<<"$out"
  check "the summary table follows the per-stage lines" grep -qx '== summary' <<<"$out"
  check "the hook binary is built before the hook stages, with the flags of the tests" hook_built_as "build --product bellhop-hook"

  check "stages do not run under the caller's HOME" test "$(grep -c "|$caller" "$dir/stages.log" || true)" -eq 0
  check "every stage gets a HOME under TMPDIR" test "$(grep -c "^[^|]*|$dir/tmp/bellhop-test-home\\.[^|/]*|" "$dir/stages.log")" -eq "$n_stages"
  check "BELLHOP_HOME and CODEX_HOME sit under that HOME" grep -Eq "^test-release\\.sh\\|($dir/tmp/[^|]*)\\|\\1/bellhop\\|\\1/codex\\|\\1\$" "$dir/stages.log"
  check "swift runs under the same temp home" grep -q "^test|.*|$dir/tmp/bellhop-test-home\\.[^|/]*|" "$dir/swift.log"
  check "the temp home is removed after the run" test -z "$(ls -A "$dir/tmp")"
  # The caller's original HOME is handed to the stages in BELLHOP_TEST_REAL_HOME (test-hook.sh looks
  # for the bundled Codex there) and is never written to.
  check "every stage gets the caller's original HOME as BELLHOP_TEST_REAL_HOME" \
    test "$(grep -cx "$caller" "$dir/realhome.log")" -eq "$n_shell"
  check "the caller's HOME is left empty" test -z "$(ls -A "$caller")"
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

  mkdir -p "$prov"
  RUN_HOME="$prov"
  RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1)
  run
  check "provided homes exit 0" test "$code" -eq 0
  check "provided homes reach every stage" test "$(grep -c "^[^|]*|$prov|$prov/bellhop|$prov/codex|$prov\$" "$dir/stages.log")" -eq "$n_stages"
  check "no temp home is made when homes are provided" test -z "$(ls -A "$dir/tmp")"
  check "provided homes are not removed" test -d "$prov"
  check "provided homes leave BELLHOP_TEST_REAL_HOME unset" test "$(grep -cx UNSET "$dir/realhome.log")" -eq "$n_shell"
  RUN_ENV=()
  RUN_HOME=""
}
caller_env_cases
if [ "$only_caller_env" -eq 1 ]; then exit "$fail"; fi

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

FAKE_SWIFT_OUTPUT='\xe2\x9c\x94 Test run with 6,870 tests in 100 suites passed after 3.2 seconds.' run unit
check "a glyph and a thousands comma still parse" has "swift test pass A ran 6870 tests"
check "a glyph and comma count passes" test "$code" -eq 0
FAKE_SWIFT_OUTPUT="Test run with 1 test in 1 suite passed after 0.1 seconds.
$GOOD" run unit
check "the last count line of a pass wins" has "swift test pass A ran 6870 tests"

FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run unit
check "zero tests exits non-zero" test "$code" -ne 0
check "zero tests in a pass says that pass ran nothing" has "swift test pass A ran 0 tests: a pass that runs nothing is not a pass"
check "zero tests names the swift stage" has "FAILED: swift tests"
FAKE_SWIFT_OUTPUT="Build complete!" run
check "no count line exits non-zero" test "$code" -ne 0
check "no count line says so, naming the pass" has "swift test pass A printed no \"Test run with N tests\" line"
check "no count line still runs the later stages" test "$(stage_count)" -eq "$n_stages"
FAKE_SWIFT_OUTPUT="" run unit
check "empty swift output exits non-zero" test "$code" -ne 0

# A count below a floor fails. Each pass has its own, so that neither can lose most of its tests behind the
# other, and BELLHOP_TEST_MIN_TESTS replaces both with one floor on their sum.
tests_passed() { echo "Test run with $1 tests in 9 suites passed after 1.2 seconds."; }
FAKE_SWIFT_OUTPUT="$(tests_passed 6200)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 560)" run unit
check "exactly the two default floors pass" test "$code" -eq 0
check "exactly the two default floors are shown as their sum" has "swift test ran 6760 tests (floor 6760): pass A 6200, pass B 560"
FAKE_SWIFT_OUTPUT="$(tests_passed 6199)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 5000)" run unit
check "a pass A one under its floor fails, however large pass B is" test "$code" -ne 0
check "a pass A under its floor says so" has "FAIL: swift test pass A ran 6199 tests, below its floor of 6200 (the default floors in scripts/test.sh)"
check "a pass A under its floor names the swift stage" has "FAILED: swift tests"
FAKE_SWIFT_OUTPUT="$(tests_passed 9000)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 559)" run unit
check "a pass B one under its floor fails, however large pass A is" test "$code" -ne 0
check "a pass B under its floor says so" has "FAIL: swift test pass B ran 559 tests, below its floor of 560 (the default floors in scripts/test.sh)"
check "a pass B under its floor is the only one reported" lacks "swift test pass A ran 9000 tests, below"
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=10)
FAKE_SWIFT_OUTPUT="$(tests_passed 8)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 4)" run unit
check "BELLHOP_TEST_MIN_TESTS replaces both default floors" test "$code" -eq 0
FAKE_SWIFT_OUTPUT="$(tests_passed 5)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 4)" run unit
check "BELLHOP_TEST_MIN_TESTS=10 fails 9 tests in total" test "$code" -ne 0
check "a sum under BELLHOP_TEST_MIN_TESTS says so, with both counts" has "ran 9 tests (pass A 5, pass B 4), below the floor of 10 (BELLHOP_TEST_MIN_TESTS)"
FAKE_SWIFT_OUTPUT="$(tests_passed 100)" FAKE_SWIFT_OUTPUT_B="$(tests_passed 0)" run unit
check "BELLHOP_TEST_MIN_TESTS still needs each pass to run a test" has "swift test pass B ran 0 tests: a pass that runs nothing is not a pass"
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=8000)
run unit
check "BELLHOP_TEST_MIN_TESTS raises the floor too" test "$code" -ne 0
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=)
FAKE_SWIFT_OUTPUT="$(tests_passed 6199)" run unit
check "an empty BELLHOP_TEST_MIN_TESTS keeps the default floors" test "$code" -ne 0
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
FAKE_SWIFT_EXIT=1 run unit
check "a failing swift test exits non-zero" test "$code" -ne 0
check "a failing swift test reports its exit code, naming the pass" has "swift test pass A exited 1"
FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT="E5RT encountered an exception" FAKE_SWIFT_EXIT=1 run unit
check "the exit message starts on its own line after unterminated output" grep -qx "swift test pass A exited 1" <<<"$out"
FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT="$GOOD" run unit
check "the count message starts on its own line after unterminated output" grep -qx "swift test pass A ran 6870 tests" <<<"$out"

# A count line that says failed does not pass, even when swift exits 0.
FAKE_SWIFT_OUTPUT="Test run with 6870 tests in 100 suites failed after 3.2 seconds with 1 issue." run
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
::error::Failed test stages: swift tests. swift test pass A exited 1."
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
::error::Failed test stages: swift tests. swift test pass A exited 86."

# test.sh looks for a suite's declaration in every test source, and a change to most of them does not
# run this file, so a name that must stay unfound is one no suite would be given.
suite_failure="✘ Suite NoSuchSuiteForAnnotationTest failed after 0.12 seconds with 1 issue.
✘ Suite IslandSurfaceTests failed after 0.12 seconds with 1 issue.
✘ Suite IslandSurfaceTests failed after 0.12 seconds with 1 issue."
suite_line="$(awk '/@Suite struct IslandSurfaceTests / { print NR; exit }' "Tests/$test_file")"
FAKE_SWIFT_OUTPUT="$suite_failure" FAKE_SWIFT_EXIT=1 run unit
check "CI links a failed suite to its verified declaration when issue locations are absent" \
  test "$(grep '^::error' <<<"$out")" = "::error file=Tests/$test_file,line=$suite_line::Swift Testing reported a failed suite.
::error::Failed test stages: swift tests. swift test pass A exited 1."
# A type without @Suite is not linked, even inside a suite. The fixtures are in a throwaway tree, scanned by
# a copy of test.sh, so a real type gaining the attribute cannot change the result.
fixture="$dir/fixture"
mkdir -p "$fixture/scripts" "$fixture/Tests/BellhopTests"
cp scripts/test.sh scripts/hang-guard.sh scripts/blocking-test-suites.txt "$fixture/scripts/"
printf '%s\n' '@Suite struct FixtureSuite {' '    private final class TypeWithoutSuiteAttribute {}' '}' \
  > "$fixture/Tests/BellhopTests/FixtureTests.swift"
fixture_failure="✘ Suite TypeWithoutSuiteAttribute failed after 0.12 seconds with 1 issue.
✘ Suite FixtureSuite failed after 0.12 seconds with 1 issue."
SCRIPT="$fixture/scripts/test.sh" FAKE_SWIFT_OUTPUT="$fixture_failure" FAKE_SWIFT_EXIT=1 run unit
check "CI does not link a failed name to a type that has no @Suite attribute" \
  test "$(grep '^::error' <<<"$out")" = "::error file=Tests/BellhopTests/FixtureTests.swift,line=1::Swift Testing reported a failed suite.
::error::Failed test stages: swift tests. swift test pass A exited 1."
FAKE_SWIFT_OUTPUT='FAIL: no output for 300 s
Started and not finished:
  Suite IslandSurfaceTests
  Suite NoSuchSuiteForAnnotationTest
  Test argument()
Issues recorded before the hang:
  Suite SetupFirstSessionTests' FAKE_SWIFT_EXIT=124 run unit
check "CI identifies the watchdog and links only a verified suite in its unfinished section" \
  test "$(grep '^::error' <<<"$out")" = "::error::swift test pass A exited 124 after the test watchdog timed out.
::error file=Tests/$test_file,line=$suite_line::Swift test watchdog reported an unfinished suite.
::error::Failed test stages: swift tests. swift test pass A exited 124 after the test watchdog timed out."
FAKE_SWIFT_OUTPUT='' FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_EXIT=124 run
check "CI reports exit 124 without inventing a watchdog report" \
  test "$(grep '^::error' <<<"$out")" = '::error::swift test pass A exited 124.
::error::Failed test stages: swift tests. swift test pass A exited 124.'
check "CI reports a Swift exit 124 before later stages and still returns failure" \
  test "$code:$(awk '/^::error::swift test pass A exited 124\.$/ { swift = NR } /^== hook build:/ && swift && NR > swift { print "early" }' <<<"$out")" = 1:early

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
  test "$(grep '^::error' <<<"$out")" = "::error::swift test pass A exited 124.
::error file=Tests/$test_file,line=19,col=6::Swift Testing started this test and did not report it finished before exit 124.
::error file=Tests/$test_file,line=$partial_line,col=6::Swift Testing started this test and did not report it finished before exit 124.
::error file=Tests/$test_file,line=29,col=9::Swift Testing recorded a failure.
::error file=Tests/$test_file,line=32::Swift Testing recorded a failure.
::error file=Tests/$test_file,line=33::Swift Testing recorded a failure.
::error::Failed test stages: swift tests. swift test pass A exited 124."
FAKE_SWIFT_EVENTS="$unfinished_events" FAKE_SWIFT_OUTPUT='' FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_EXIT=143 run unit
check "CI does not report unfinished functions on a Swift signal exit" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test pass A exited 143.'
FAKE_SWIFT_OUTPUT='Build complete!' run unit
check "CI distinguishes a successful Swift exit with no test count" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test pass A exited 0 without reporting a test count.'
FAKE_SWIFT_OUTPUT='Test run with 1 test passed after 0.1 seconds.' run unit
check "CI distinguishes a Swift test count below the floor" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test pass A exited 0 but ran fewer tests than the configured minimum.'
RUN_ENV=(GITHUB_ACTIONS=true BELLHOP_TEST_MIN_TESTS=8000)
run unit
check "CI distinguishes a sum of both passes below the floor" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: swift tests. swift test exited 0 but ran fewer tests than the configured minimum.'
RUN_ENV=(GITHUB_ACTIONS=true)
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$console_issues
$GOOD" run unit
check "CI passing Swift run emits no annotations" test -z "$(grep '^::error' <<<"$out")"
FAKE_BUILD_FAILS=1 run hook
check "CI hook failure emits one stage summary even without Swift" \
  test "$(grep '^::error' <<<"$out")" = '::error::Failed test stages: hook build, task-hook, hook'
RUN_ENV=()
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$console_issues" FAKE_SWIFT_EXIT=1 run unit
check "local Swift failure emits no annotations" test -z "$(grep '^::error' <<<"$out")"

FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter Foo
check "unit --filter with 3 tests exits 0" test "$code" -eq 0
check "unit --filter shows the floor of 1" has "swift test ran 3 tests (floor 1)"
check "unit --filter reaches swift test" grep -q "^test|test --filter Foo" "$dir/swift.log"
check "unit runs no stage script" test "$(stage_count)" -eq 0
check "unit does not build the hook" test "$(grep -c '^build|' "$dir/swift.log" || true)" -eq 0
FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run unit --filter Foo
check "unit --filter with 0 tests fails" test "$code" -ne 0
check "unit --filter with 0 tests names the floor of 1" grep -qx "FAIL: swift test ran 0 tests, below the floor of 1" <<<"$out"
check "unit --filter with 0 tests does not blame BELLHOP_TEST_MIN_TESTS" lacks BELLHOP_TEST_MIN_TESTS
RUN_ENV=(BELLHOP_TEST_MIN_TESTS=5)
FAKE_SWIFT_OUTPUT="Test run with 0 tests in 0 suites passed after 0.0 seconds." run unit --filter Foo
check "BELLHOP_TEST_MIN_TESTS does not change the floor of a --filter run" \
  grep -qx "FAIL: swift test ran 0 tests, below the floor of 1" <<<"$out"
RUN_ENV=()
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter 'Alpha test|Beta test'
check "a filter with a space and a | reaches swift test as one argument" \
  bash -c 'grep -qxF -- "Alpha test|Beta test" "$1" && [ "$(grep -cxF -- --filter "$1")" -eq 1 ] && [ "$(grep -c "Alpha\|Beta" "$1")" -eq 1 ]' _ "$dir/test.args"
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit
check "unit without a filter still uses the full floor" test "$code" -ne 0
run hook
check "hook runs the two hook stages only" test "$(stage_count)" -eq 2
check "hook does not run swift test" test "$(grep -c '^test|' "$dir/swift.log" || true)" -eq 0

FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter Foo
check "unit --filter runs swift test once" test "$(grep -c '^test|' "$dir/swift.log")" -eq 1
check "unit --filter passes neither --skip nor --no-parallel" test "$(grep -cxE -e '--skip|--no-parallel' "$dir/test.args" || true)" -eq 0
check "unit --filter needs no blocking list" test ! -e "$dir/test.args.B"
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$dir/no-such-list.txt")
FAKE_SWIFT_OUTPUT="Test run with 3 tests in 1 suite passed after 0.1 seconds." run unit --filter Foo
check "unit --filter does not read the blocking list" test "$code" -eq 0
run hook
check "hook does not read the blocking list" test "$code" -eq 0
RUN_ENV=()

# The full Swift stage is two processes against one build: pass A skips the blocking suites, pass B
# runs only them, one test at a time. The regex comes from the list and matches whole suite names.
suite_list="$dir/suites.txt"
printf '# heading\n\nFoo\n  Bar  # trailing\n   \n#Gamma\nBaz_2\n' > "$suite_list"
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$suite_list")
run unit
check "two passes exit 0" test "$code" -eq 0
check "two passes call swift test twice" test "$(grep -c '^test|' "$dir/swift.log")" -eq 2
check "each pass is named" has "swift test pass A ran 6870 tests"
check "pass B is named with its count" has "swift test pass B ran 660 tests"
check "the stage ends with one PASS line" test "$(grep -c '^== swift tests: ' <<<"$out")" -eq 1
check "the stage line says PASS" has "== swift tests: PASS ("
check "pass A passes --skip and the regex, and no --filter or --no-parallel" \
  bash -c 'a="$1"; [ "$(grep -cxF -- --skip "$a")" -eq 1 ] && grep -qxF -- "\.(Foo|Bar|Baz_2)[./]" "$a" && [ "$(grep -cxE -e "--filter|--no-parallel" "$a")" -eq 0 ]' _ "$dir/test.args"
check "pass B passes --no-parallel, --filter and the same regex, and no --skip" \
  bash -c 'b="$1"; [ "$(grep -cxF -- --no-parallel "$b")" -eq 1 ] && [ "$(grep -cxF -- --filter "$b")" -eq 1 ] && grep -qxF -- "\.(Foo|Bar|Baz_2)[./]" "$b" && [ "$(grep -cxF -- --skip "$b")" -eq 0 ]' _ "$dir/test.args.B"
check "a comment, a blank line and a commented name stay out of the regex" bash -c '! grep -qE "Gamma|heading|trailing" "$1" "$2"' _ "$dir/test.args" "$dir/test.args.B"
check "both passes get their own event file" bash -c '
  a="$(grep -A1 -xF -- --event-stream-output-path "$1" | tail -n 1)"; b="$(grep -A1 -xF -- --event-stream-output-path "$2" | tail -n 1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ]' _ "$dir/test.args" "$dir/test.args.B"
check "both passes get the same SwiftPM flags and event stream version" bash -c '
  keep() { grep -vxF -e --skip -e --filter -e --no-parallel -e "\.(Foo|Bar|Baz_2)[./]" "$1" | grep -v "bellhop-test-events"; }
  [ "$(keep "$1")" = "$(keep "$2")" ] && keep "$1" | grep -qxF -- --event-stream-version' _ "$dir/test.args" "$dir/test.args.B"
check "both passes run under the same temp home" test "$(grep '^test|' "$dir/swift.log" | awk -F'|' '{ print $(NF - 1) "|" $NF }' | sort -u | wc -l | tr -d ' ')" -eq 1
re="$(grep -xF -- '\.(Foo|Bar|Baz_2)[./]' "$dir/test.args" | head -n 1)"
check "the regex matches a suite id" bash -c 'echo "BellhopTests.Foo/test()" | grep -qE -- "$1"' _ "$re"
check "the regex matches a nested suite id" bash -c 'echo "BellhopTests.Outer.Bar/test(x:)" | grep -qE -- "$1"' _ "$re"
check "the regex does not match a longer name" bash -c '! echo "BellhopTests.FooBar/test()" | grep -qE -- "$1"' _ "$re"
check "the regex does not match a name that only ends the same" bash -c '! echo "BellhopTests.SuperFoo/test()" | grep -qE -- "$1"' _ "$re"
check "the regex does not match a test function of that name" bash -c '! echo "BellhopTests.Other/Foo()" | grep -qE -- "$1"' _ "$re"

FAKE_SWIFT_OUTPUT_B="Build complete!" run
check "a pass B with no count line exits non-zero" test "$code" -ne 0
check "a pass B with no count line names pass B" has "swift test pass B printed no \"Test run with N tests\" line"
check "a pass B with no count line fails the swift stage" has "== swift tests: FAIL ("
check "a pass B with no count line still runs the later stages" test "$(stage_count)" -eq "$n_stages"
check "a pass B with no count line says nothing about pass A" lacks "swift test pass A printed no"
FAKE_SWIFT_OUTPUT_B="" run unit
check "a pass B with empty output exits non-zero" test "$code" -ne 0
FAKE_SWIFT_OUTPUT_B="Test run with 660 tests in 5 suites failed after 1.2 seconds with 1 issue." run unit
check "a pass B with a failed count exits non-zero" test "$code" -ne 0
check "a pass B with a failed count says so" has "swift test pass B exited 0 but its last count line does not say passed"
FAKE_SWIFT_OUTPUT_B="Test run with 0 tests in 0 suites passed after 0.0 seconds." run unit
check "a pass B with no tests exits non-zero" test "$code" -ne 0
check "a pass B with no tests says it ran nothing" has "swift test pass B ran 0 tests: a pass that runs nothing is not a pass"
FAKE_SWIFT_OUTPUT_B="Test run with 1 test in 1 suite passed after 0.1 seconds." run unit
check "a pass B with one test is under its floor" has "swift test pass B ran 1 tests, below its floor of 560"
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$suite_list" BELLHOP_TEST_MIN_TESTS=1)
FAKE_SWIFT_OUTPUT_B="Test run with 1 test in 1 suite passed after 0.1 seconds." run unit
check "a pass B with one test passes when BELLHOP_TEST_MIN_TESTS replaces the floors" test "$code" -eq 0
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$suite_list")
FAKE_SWIFT_OUTPUT_B="Test run with 1,200 tests in 9 suites passed after 1.2 seconds." run unit
check "a thousands comma in pass B's count parses and is summed" has "swift test ran 8070 tests (floor 6760): pass A 6870, pass B 1200"
FAKE_SWIFT_EXIT_B=1 run unit
check "a failing pass B exits non-zero" test "$code" -ne 0
check "a failing pass B names itself" has "swift test pass B exited 1"
check "a failing pass B leaves pass A reported" has "swift test pass A ran 6870 tests"
FAKE_SWIFT_OUTPUT="Build complete!" run unit
check "a pass A with no count line names pass A" has "swift test pass A printed no \"Test run with N tests\" line"
check "a pass A with no count line still runs pass B" test "$(grep -c '^test|' "$dir/swift.log")" -eq 2
check "a pass A with no count line still reports pass B" has "swift test pass B ran 660 tests"
FAKE_SWIFT_EXIT=1 run unit
check "a failing pass A still runs pass B" test "$(grep -c '^test|' "$dir/swift.log")" -eq 2
check "a failing pass A still reports pass B's count" has "swift test pass B ran 660 tests"
check "a failing pass A exits non-zero" test "$code" -ne 0
check "a failing pass A is named in the failure" has "swift test pass A exited 1"
FAKE_SWIFT_EXIT=1 FAKE_SWIFT_EXIT_B=1 run unit
check "two failing passes are both named" test "$(grep -c 'swift test pass [AB] exited 1$' <<<"$out")" -eq 2
check "two failing passes end in one FAIL line" test "$(grep -c '^== swift tests: FAIL' <<<"$out")" -eq 1

# A hang in either pass is reported naming that pass; the annotations use that pass's own events and log.
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$suite_list" GITHUB_ACTIONS=true)
hang_output='FAIL: no output for 300 s
Started and not finished:
  Suite IslandSurfaceTests
Issues recorded before the hang:'
unfinished_b="$(test_definition function "$stalled_id" 19 "$PWD/Tests/$test_file")
$(lifecycle_event testStarted "$stalled_id")"
FAKE_SWIFT_OUTPUT_B="$hang_output" FAKE_SWIFT_EVENTS_B="$unfinished_b" FAKE_SWIFT_EXIT_B=124 run
check "an exit 124 in pass B exits non-zero" test "$code" -ne 0
check "an exit 124 in pass B is reported naming pass B" \
  test "$(grep '^::error' <<<"$out")" = "::error::swift test pass B exited 124 after the test watchdog timed out.
::error file=Tests/$test_file,line=19,col=6::Swift Testing started this test and did not report it finished before exit 124.
::error::Failed test stages: swift tests. swift test pass B exited 124 after the test watchdog timed out."
check "an exit 124 in pass B still ran pass A to its count" has "swift test pass A ran 6870 tests"
check "an exit 124 in pass B still runs the later stages" test "$(stage_count)" -eq "$n_stages"
FAKE_SWIFT_OUTPUT="$hang_output" FAKE_SWIFT_EXIT=124 FAKE_SWIFT_OUTPUT_B="" FAKE_SWIFT_EXIT_B=124 run unit
check "an exit 124 in both passes is reported once for each pass" \
  test "$(grep -c '^::error::swift test pass [AB] exited 124' <<<"$out")" -eq 2
check "an exit 124 in both passes names both in the summary" \
  has "Failed test stages: swift tests. swift test pass A exited 124 after the test watchdog timed out. swift test pass B exited 124."
FAKE_SWIFT_EVENTS="$swift_events" FAKE_SWIFT_OUTPUT="$console_issues
$GOOD" run unit
check "a passing two-pass run emits no annotations" test -z "$(grep '^::error' <<<"$out")"
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$suite_list")

# The list has to name at least one suite, with names that are Swift identifiers; a bad list runs nothing.
for bad in "" "# only a comment" "Foo Bar" "Foo-Bar" "9Foo" 'Foo|Bar' 'Foo.Bar'; do
  printf '%s\n' "$bad" > "$dir/bad-list.txt"
  RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$dir/bad-list.txt")
  run unit
  check "a list of '$bad' is a usage error" test "$code" -eq 2
  check "a list of '$bad' runs nothing" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0
done
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$dir/no-such-list.txt")
run unit
check "a missing list is a usage error" test "$code" -eq 2
check "a missing list says so" has "cannot read the blocking suite list"
check "a missing list runs nothing" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0
RUN_ENV=()
# The real list is read by default and every name in it reaches the regex.
run unit
check "the default list passes both passes" test "$code" -eq 0
check "the default list reaches the regex" grep -qF -- "DecisionServerTests" "$dir/test.args"
check "the default list has a regex alternative for every name in it" bash -c '
  n="$(sed -e "s/#.*//" -e "s/[[:space:]]//g" scripts/blocking-test-suites.txt | grep -c .)"
  r="$(grep -F -- "\\.(" "$1" | head -n 1)"
  [ "$n" -gt 10 ] && [ "$(tr -cd "|" <<<"$r" | wc -c | tr -d " ")" -eq "$((n - 1))" ]' _ "$dir/test.args"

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

FAKE_FAIL_STAGE=test-hook.sh run
check "the temp home is removed after a failing run" test -z "$(ls -A "$dir/tmp")"

prov_early="$dir/provided-early"
mkdir -p "$prov_early"
FAKE_MOUNTS=1 FAKE_DETACH_PLAIN_FAILS=1 run
check "a failed plain detach is retried with -force" test "$(grep -c '^detach -force ' "$dir/detach.log")" -eq 2
check "a forced detach lets the run exit 0" test "$code" -eq 0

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

RUN_ENV=(BELLHOP_TEST_REAL_HOME=/already/set)
run
check "an already-set BELLHOP_TEST_REAL_HOME is kept" test "$(grep -cx /already/set "$dir/realhome.log")" -eq "$n_shell"
RUN_ENV=()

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

# A signal to test.sh alone while swift test is silent must be passed on and leave nothing behind. A test.sh
# that waited on the guard in the foreground would not act on it, because bash holds the trap back, so the case runs
# under its own guard and cannot hang this file.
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
# no later stage runs. It too runs under a guard of its own, so this file cannot hang.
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

# The hook build too: a signal stops it at once and no hook stage runs. It never prints "Build complete", so
# the guard does not count its silence and only the signal can end it.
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

# The same for pass B, after pass A passed: a signal, and a silence once the run has started. Pass B has its
# own cleanup path, because pass A's log and event file are finished by then.
# shellcheck disable=SC2329
pass_b_reached() { [ -f "$dir/test.args.B" ]; }
for spec in $silent_specs; do
  sig="${spec%%:*}"
  want="${spec#*:}"
  FAKE_SWIFT_KILL_B="$sig" run
  check "SIG$sig during pass B exits $want" test "$code" -eq "$want"
  check "SIG$sig during pass B came after pass A passed" has "swift test pass A ran 6870 tests"
  check "SIG$sig during pass B was sent in pass B" pass_b_reached
  check "SIG$sig during pass B runs no stage after it" test "$(stage_count)" -eq 0
  check "SIG$sig during pass B leaves no temp file or temp home" leftovers_none
  RUN_WRAP=("$PWD/scripts/hang-guard.sh" -- env "TMPDIR=$dir/tmp")
  RUN_ENV=(BELLHOP_TEST_HANG_SECONDS=20)
  FAKE_SWIFT_SILENT_B=1 FAKE_SWIFT_NO_NEWLINE=1 FAKE_SWIFT_OUTPUT_B="" FAKE_SWIFT_KILL_B="$sig" run unit
  check "SIG$sig to test.sh alone, with a silent pass B, exits $want" test "$code" -eq "$want"
  check "SIG$sig to test.sh alone had a pass B to stop" silent_fake_started
  check "SIG$sig to test.sh alone stops pass B" silent_fake_gone
  check "SIG$sig to test.sh alone, in pass B, leaves no temp file or temp home" leftovers_none
  if [ -s "$dir/silent.pid" ] && running "$(cat "$dir/silent.pid")"; then kill -KILL "$(cat "$dir/silent.pid")" 2>/dev/null || true; fi
  RUN_WRAP=()
  RUN_ENV=()
done
RUN_ENV=(BELLHOP_TEST_HANG_SECONDS=1)
FAKE_SWIFT_SILENT_B=1 FAKE_SWIFT_OUTPUT_B="Test run started." run
check "a pass B that goes silent exits 1" test "$code" -eq 1
check "a pass B that goes silent is stopped by the guard" has "FAIL: no output for 1 s"
check "a pass B that goes silent is reported as exit 124 of pass B" has "swift test pass B exited 124"
check "a pass B that goes silent is not reported against pass A" lacks "swift test pass A exited"
check "a pass B that goes silent still had a pass A that passed" has "swift test pass A ran 6870 tests"
check "a pass B that goes silent still runs the later stages" test "$(stage_count)" -eq "$n_stages"
check "a pass B that goes silent is stopped" silent_fake_gone
check "a pass B that goes silent leaves no temp file or temp home" leftovers_none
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

# No swift log is left in provided homes, and each of the four home variables has to be set.
RUN_HOME="$prov"
RUN_ENV=(BELLHOP_TEST_HOMES_PROVIDED=1)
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

RUN_ENV=(BELLHOP_SWIFTPM_FLAGS=--disable-sandbox)
run
check "BELLHOP_SWIFTPM_FLAGS reaches swift test" grep -q "^test|test --disable-sandbox" "$dir/swift.log"
check "BELLHOP_SWIFTPM_FLAGS reaches the hook build" hook_built_as "build --disable-sandbox --product bellhop-hook"
RUN_ENV=()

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
run mac --filter Foo
check "--filter with mac is a usage error" test "$code" -eq 2
check "--filter with mac runs nothing" test "$(stage_count)" -eq 0
run portable --filter Foo
check "--filter with portable is a usage error" test "$code" -eq 2
check "--filter with portable runs nothing" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0
run scripts --filter Foo
check "--filter with scripts is a usage error" test "$code" -eq 2
check "--filter with scripts runs nothing" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0
for group in all portable unit hook; do
  run "$group" --skip-runner-tests
  check "--skip-runner-tests with $group is a usage error" test "$code" -eq 2
  check "--skip-runner-tests with $group runs nothing" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0
done
run --skip-runner-tests
check "--skip-runner-tests without a group is a usage error" test "$code" -eq 2
run mac --skip-runner-tests extra
check "an argument after --skip-runner-tests is a usage error" test "$code" -eq 2
check "it runs nothing either" test "$(stage_count)$([ -e "$dir/swift.log" ] && echo swift)" = 0

# Stage groups: `mac` and `portable` (the hosted macOS and Linux jobs) must add up to `all`, with no
# stage twice or lost. test-ci-workflows.sh pins which job runs which group.
portable_stages="test-check-banned.sh
test-ci-changes.sh
test-ci-workflows.sh"
# The stages that ran, one name per line, sorted.
ran_stages() { if [ -f "$dir/stages.log" ]; then cut -d'|' -f1 "$dir/stages.log" | sort; fi; }
all_stages="$(printf '%s\n' "${shell_stages[@]}" test-task-hook.py | sort)"
mac_stages="$(comm -23 <(echo "$all_stages") <(echo "$portable_stages"))"
# shellcheck disable=SC2329  # invoked through check
ran_exactly() { test "$(ran_stages)" = "$1"; }
# shellcheck disable=SC2329
swift_calls() { if [ -f "$dir/swift.log" ]; then wc -l < "$dir/swift.log" | tr -d ' '; else echo 0; fi; }

check "every portable stage is a stage test.sh runs" test "$(comm -12 <(echo "$all_stages") <(echo "$portable_stages") | wc -l | tr -d ' ')" -eq 3

run
check "all runs every stage" ran_exactly "$all_stages"
check "all runs each stage once" test "$(stage_count)" -eq "$n_stages"
all_ran="$(ran_stages)"
run mac
check "mac exits 0" test "$code" -eq 0
check "mac says all stages passed" has "all stages passed"
check "mac runs every stage except the three portable ones" ran_exactly "$mac_stages"
check "mac runs each of those once" test "$(stage_count)" -eq "$((n_stages - 3))"
for name in $portable_stages; do
  check "mac never runs $name" never_ran "$name"
done
check "mac runs the Swift tests" grep -q '^test|' "$dir/swift.log"
check "mac builds the hook" hook_built_as "build --product bellhop-hook"
check "mac prints a row for the swift stage" has "== swift tests: PASS ("
check "mac prints no row for a portable stage" lacks "== check-banned:"
mac_ran="$(ran_stages)"
check "mac keeps test-entry" grep -qx 'test-test-entry.sh' <<<"$mac_ran"
check "mac keeps hang-guard" grep -qx 'test-hang-guard.sh' <<<"$mac_ran"
check "mac keeps worktree" grep -qx 'test-worktree.sh' <<<"$mac_ran"
check "mac keeps install-main" grep -qx 'test-install-main.sh' <<<"$mac_ran"
FAKE_SLOT_PROBE=1 run portable
portable_ran="$(ran_stages)"
check "portable exits 0" test "$code" -eq 0
check "portable takes no slot" test "$(cut -d'|' -f2,3 "$dir/slot.log" | sort -u)" = "0|UNSET"
check "portable says all stages passed" has "all stages passed"
check "portable runs exactly the three portable stages" ran_exactly "$portable_stages"
check "portable runs each once" test "$(stage_count)" -eq 3
check "portable never calls swift" test "$(swift_calls)" -eq 0
check "portable prints one row for each of the three stages" test "$(grep -Ec '^== (check-banned|ci-workflows|ci-changes): PASS \(' <<<"$out")" -eq 3
check "portable prints no swift or hook row" bash -c '! grep -Eq "^== (swift tests|hook build|task-hook|hook):" <<<"$1"' _ "$out"
check "portable runs its stages under the guard (its own TMPDIR)" test "$(grep -Ec '^/tmp/bellhop-run\.[A-Za-z0-9]+/$' "$dir/stagetmp.log")" -eq 3
check "portable leaves no temp file or temp home" leftovers_none
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$dir/no-such-list.txt" BELLHOP_TEST_SWIFT=/usr/bin/false)
run portable
check "portable does not read the blocking list and needs no working swift" test "$code" -eq 0
RUN_ENV=()
FAKE_FAIL_STAGE=test-ci-changes.sh run portable
check "a failing portable stage fails the run" test "$code" -eq 1
check "a failing portable stage is named" has "FAILED: ci-changes"
check "a failing portable stage does not stop the others" ran_exactly "$portable_stages"
FAKE_FAIL_STAGE=test-ci-changes.sh run mac
check "a portable stage failing does not matter to mac, which never runs it" test "$code" -eq 0
# `mac --skip-runner-tests` is `mac` without the two stages that test only the test runner, and it says
# so. No run leaves them out unasked.
runner_stages="test-hang-guard.sh
test-test-entry.sh"
run mac --skip-runner-tests
check "mac --skip-runner-tests exits 0" test "$code" -eq 0
check "mac --skip-runner-tests runs mac without test-entry and hang-guard" ran_exactly "$(comm -23 <(echo "$mac_stages") <(echo "$runner_stages"))"
check "mac --skip-runner-tests runs each of those once" test "$(stage_count)" -eq "$((n_stages - 5))"
check "mac --skip-runner-tests still runs both Swift passes" test "$(grep -c '^test|' "$dir/swift.log")" -eq 2
check "it says it skipped test-entry" grep -qx '== test-entry: SKIPPED (--skip-runner-tests)' <<<"$out"
check "it says it skipped hang-guard" grep -qx '== hang-guard: SKIPPED (--skip-runner-tests)' <<<"$out"
check "the summary has a SKIPPED row for each" test "$(grep -Ec '^SKIPPED +- +(test-entry|hang-guard)$' <<<"$out")" -eq 2
check "the last line names what was skipped" test "$(tail -n 1 <<<"$out")" = "all stages that ran passed; skipped: test-entry, hang-guard"
check "it does not say that all stages passed" lacks "all stages passed"
FAKE_FAIL_STAGE=test-hook.sh run mac --skip-runner-tests
check "a failing stage still fails a run that skips" test "$code" -eq 1
check "a skipped stage is not named as failed" grep -qx 'FAILED: hook' <<<"$out"
for group in all mac; do
  FAKE_SLOT_PROBE=1 run "$group"
  slot_checks "$group"
  check "$group without the option skips nothing" lacks "SKIPPED"
  check "$group without the option runs test-entry and hang-guard" test "$(ran_stages | grep -cxF -e "test-test-entry.sh" -e "test-hang-guard.sh")" -eq 2
done
run
check "a run with no arguments skips nothing" lacks "SKIPPED"
check "a run with no arguments runs test-entry and hang-guard" test "$(ran_stages | grep -cxF -e "test-test-entry.sh" -e "test-hang-guard.sh")" -eq 2

# The groups as they actually ran, not as derived above.
check "the stages mac and portable ran, together, are exactly the stages all ran" \
  test "$(printf '%s\n%s\n' "$mac_ran" "$portable_ran" | sort)" = "$all_ran"
check "no stage ran in both mac and portable" test -z "$(comm -12 <(echo "$mac_ran") <(echo "$portable_ran"))"
# Against the disk, not against test.sh's own list, so a stage dropped from one group is caught even if `all` lost it too.
disk_stages="$(printf '%s\n' "$disk_list" test-task-hook.py | sort)"
check "the stages mac and portable ran, together, are every test script on disk" \
  test "$(printf '%s\n%s\n' "$mac_ran" "$portable_ran" | sort)" = "$disk_stages"

# The hosted workflow splits `mac` into `unit` and `scripts`: a stage in neither never runs there, one in both
# runs twice. stage_rows reads the reported names, so the Swift stage and hook build count too.
stage_rows() { sed -n 's/^== \(.*\): [A-Z ]*[ ][(].*$/\1/p' <<<"$out"; }
# Which runs take a slot: each one that does Swift or release work, and no other. The whole-group runs above and
# below check theirs too.
for mode in hook "unit --filter Foo"; do
  # shellcheck disable=SC2086  # the mode is words
  FAKE_SLOT_PROBE=1 run $mode
  check "$mode exits 0 with the queue on" test "$code" -eq 0
  slot_checks "$mode"
done
FAKE_SLOT_PROBE=1 FAKE_FAIL_STAGE=test-hook.sh run hook
check "a failing run keeps exit 1 with a slot" test "$code" -eq 1
check "a failing run releases the slot" slot_released
RUN_ENV=("BELLHOP_BUILD_SLOTS_DIR=$dir/unused-slots")
for bad in bogus "unit extra" "hook --filter x"; do
  # shellcheck disable=SC2086  # the mode is words
  run $bad
  check "'$bad' is a usage error that never queues" test "$code$([ -e "$dir/unused-slots" ] && echo ,queued)" = 2
done
RUN_ENV=()

run mac
check "mac runs the build-slot stage" ran test-build-slot.sh
mac_rows="$(stage_rows)"
split_rows=""
for group in unit scripts; do
  FAKE_SLOT_PROBE=1 run "$group"
  check "$group exits 0" test "$code" -eq 0
  slot_checks "$group"
  check "$group says all stages passed" has "all stages passed"
  check "$group leaves no temp file or temp home" leftovers_none
  case "$group" in
    unit)
      check "unit runs only the Swift stage" test "$(stage_rows)" = "swift tests"
      check "unit runs no stage script" test "$(stage_count)" -eq 0 ;;
    scripts)
      check "scripts builds the hook" hook_built_as "build --product bellhop-hook"
      check "scripts calls swift for nothing else" test "$(grep -c '' "$dir/swift.log")" -eq 1
      check "scripts runs every script stage of mac" ran_exactly "$mac_stages" ;;
  esac
  split_rows="$split_rows${split_rows:+$'\n'}$(stage_rows)"
done
check "mac reports its stages" test "$(grep -c . <<<"$mac_rows")" -eq "$((n_stages - 3 + 2))"
check "unit and scripts have no stage in both" test -z "$(sort <<<"$split_rows" | uniq -d)"
check "unit and scripts together are exactly mac, in mac's order" test "$split_rows" = "$mac_rows"
run scripts --skip-runner-tests
check "scripts --skip-runner-tests exits 0" test "$code" -eq 0
check "scripts --skip-runner-tests runs scripts without test-entry and hang-guard" \
  ran_exactly "$(comm -23 <(echo "$mac_stages") <(echo "$runner_stages"))"
check "scripts --skip-runner-tests runs no Swift test" test "$(grep -c '^test|' "$dir/swift.log" || true)" -eq 0
check "scripts --skip-runner-tests says what it skipped" \
  test "$(tail -n 1 <<<"$out")" = "all stages that ran passed; skipped: test-entry, hang-guard"
RUN_ENV=(BELLHOP_TEST_BLOCKING_LIST="$dir/no-such-list.txt")
run scripts
check "scripts does not read the blocking list" test "$code" -eq 0
RUN_ENV=()
FAKE_FAIL_STAGE=test-hang-guard.sh run scripts
check "a failing runner stage fails the scripts group and is named" \
  test "$code:$(grep -x 'FAILED: .*' <<<"$out")" = "1:FAILED: hang-guard"
FAKE_BUILD_FAILS=1 run scripts
check "a failed hook build fails the scripts group" test "$code" -eq 1
check "a failed hook build leaves the hook stages not run, and the rest still run" \
  test "$(grep -x 'FAILED: .*' <<<"$out")$(never_ran test-hook.sh && ran test-release.sh && ran test-hang-guard.sh && echo ,rest-ran)" = "FAILED: hook build, task-hook, hook,rest-ran"

# Self-check: caller_env_cases again in a nested run, with the caller's environment full of another test.sh's
# homes and BELLHOP_TEST_* values. A dot per line keeps the guard around this script seeing output.
nested=0
mkdir -p "$dir/nested-home/bellhop" "$dir/nested-home/codex"
BELLHOP_TEST_REAL_HOME=/somewhere/else BELLHOP_TEST_HOMES_PROVIDED=1 \
  HOME="$dir/nested-home" CFFIXED_USER_HOME="$dir/nested-home" BELLHOP_HOME="$dir/nested-home/bellhop" \
  CODEX_HOME="$dir/nested-home/codex" BELLHOP_TEST_MIN_TESTS=1 BELLHOP_TEST_SWIFT=/usr/bin/false \
  BELLHOP_TEST_STAGE_DIR=/nowhere BELLHOP_TEST_MOUNT=/usr/bin/false BELLHOP_TEST_DETACH=/usr/bin/false \
  BELLHOP_TEST_RM=/usr/bin/false BELLHOP_BUILD_SLOT_HELD=1 BELLHOP_BUILD_SLOTS=off FAKE_MOUNTS=1 FAKE_RM_FAILS=1 BELLHOP_SWIFTPM_FLAGS=--bogus FAKE_FAIL_STAGE=test-hook.sh \
  bash "$0" --caller-env 2>&1 | tee "$dir/nested.log" | while IFS= read -r _; do printf .; done || nested=$?
echo
code=$nested; out="$(grep -v '^ok' "$dir/nested.log" | tail -n 14 || true)" # a passing nested run prints only ok lines
check "the cases pass with another test.sh's environment in their caller" test "$nested" -eq 0
check "the nested run reached its last case" grep -qx 'ok   provided homes leave BELLHOP_TEST_REAL_HOME unset' "$dir/nested.log"

[ "$fail" -eq 0 ] && echo "test entry tests passed"
exit "$fail"
