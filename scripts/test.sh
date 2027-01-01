#!/usr/bin/env bash
# Run the whole suite: Swift Testing, hook end-to-end, release packaging and cask generation.
#   scripts/test.sh                       everything (`all`); what scripts/gate.sh and a local run use
#   scripts/test.sh mac                   all but the portable stages: what CI runs on macOS
#   scripts/test.sh scripts               `mac` without the Swift tests
#   scripts/test.sh portable              check-banned, ci-workflows and ci-changes: no Swift, runs on Linux
#   scripts/test.sh unit [--filter PATTERN]   Swift tests only; --filter runs the matching ids in one process
#   scripts/test.sh hook                  scripts/test-task-hook.py and scripts/test-hook.sh only
# `mac` and `scripts` take --skip-runner-tests, which leaves out test-entry and hang-guard (they test only
# this script, hang-guard.sh and Tests/TestOrphanGuard). A new stage belongs to `mac` unless it is proven on a
# hosted Linux runner; scripts/test-test-entry.sh pins the groups.
#
# Every mode but `portable` first waits for one of two build slots shared by every session on the machine
# (scripts/build-slot.py), and holds it until it exits. What it runs does not wait again. SIGKILL of this script
# frees the slot while the build it started runs on.
#
# Exit status: 1 if a stage failed or a selected stage was not run (one failure does not stop the rest), 2 for
# a usage error or a bad setting, 129, 130 or 143 for SIGHUP, SIGINT or SIGTERM.
#
# A full Swift run is two processes over one build, because tests that block a thread can leave Swift
# Testing's pool with no free thread: pass A runs in parallel, then pass B runs the suites in
# scripts/blocking-test-suites.txt one at a time. BlockingTestRulesTests fails until a new blocking suite is
# listed there.
#
# Each pass must report a passing run of at least its floor of tests, which catches the Command Line Tools
# trap where plain `swift test` passes having run nothing (swift_pass adds the flags that avoid it).
#
# Environment:
#   BELLHOP_TEST_MIN_TESTS        one floor on the sum of both passes, instead of one each
#   BELLHOP_TEST_HANG_SECONDS     silence before hang-guard.sh stops a stage with exit 124 (default 300)
#   BELLHOP_SWIFTPM_FLAGS         extra SwiftPM flags; --disable-sandbox inside a sandbox
#   BELLHOP_TEST_HOMES_PROVIDED=1 use the given HOME, CFFIXED_USER_HOME, BELLHOP_HOME and CODEX_HOME, as
#                                 gate.sh does; otherwise every stage gets throwaway ones, which keep a run
#                                 away from the owner's real ~/.claude and ~/.codex
#   BELLHOP_TEST_REAL_HOME        the caller's HOME, only for test-hook.sh to find a bundled Codex
#   BELLHOP_BUILD_SLOTS=off       run without waiting for a build slot, as when GITHUB_ACTIONS is true
#   Test seams: BELLHOP_TEST_SWIFT, _BLOCKING_LIST, _STAGE_DIR, _MOUNT, _DETACH and _RM
set -euo pipefail
cd "$(dirname "$0")/.."
slot_command="scripts/test.sh${*:+ $*}"
usage="Usage: scripts/test.sh [all|mac|portable|unit|hook|scripts] [--filter PATTERN, unit only] [--skip-runner-tests, mac and scripts only]"
what="${1:-all}"
[ $# -eq 0 ] || shift
filter=()
skip_runner_tests=0
if [ "${1:-}" = --filter ]; then
  [ -n "${2:-}" ] && [ "$what" = unit ] || { echo "Usage: scripts/test.sh unit --filter PATTERN" >&2; exit 2; }
  filter=(--filter "$2")
  shift 2
elif [ "${1:-}" = --skip-runner-tests ]; then
  # An argument and not a variable, so that nothing inherited can leave stages out of a run.
  [ "$what" = mac ] || [ "$what" = scripts ] || { echo "Usage: scripts/test.sh mac|scripts --skip-runner-tests" >&2; exit 2; }
  skip_runner_tests=1
  shift
fi
[ $# -eq 0 ] || { echo "$usage" >&2; exit 2; }
case "$what" in all|mac|portable|unit|hook|scripts) ;; *) echo "$usage" >&2; exit 2 ;; esac

run_swift=0 run_hook=0 run_mac=0 run_portable=0
case "$what" in all|mac|unit) run_swift=1 ;; esac
case "$what" in all|mac|hook|scripts) run_hook=1 ;; esac
case "$what" in all|mac|scripts) run_mac=1 ;; esac
case "$what" in all|portable) run_portable=1 ;; esac
read -r -a swiftpm <<<"${BELLHOP_SWIFTPM_FLAGS:-}"
swift_cmd="${BELLHOP_TEST_SWIFT:-swift}"
stages="${BELLHOP_TEST_STAGE_DIR:-scripts}"
# Default floors, one per pass so that a large pass cannot hide a small one that lost its tests. To renew
# them, take 90% of each "ran N tests" line of a recent hosted run on main.
default_floor_a=6200
default_floor_b=560
floor_a=1
floor_b=1
min_tests="${BELLHOP_TEST_MIN_TESTS:-}"
if [ -z "$min_tests" ]; then
  floor_a=$default_floor_a
  floor_b=$default_floor_b
  min_tests=$((floor_a + floor_b))
fi
case "$min_tests" in ''|*[!0-9]*) echo "BELLHOP_TEST_MIN_TESTS must be a number of at least 1" >&2; exit 2 ;; esac
[ "$((10#$min_tests))" -ge 1 ] || { echo "BELLHOP_TEST_MIN_TESTS must be a number of at least 1" >&2; exit 2; }
[ ${#filter[@]} -eq 0 ] || min_tests=1

# The blocking suites as one regex over Swift Testing's `Module.Suite/test()` ids. Each name must
# follow a dot and be followed by a dot or a slash, so `Foo` never matches `FooBar`.
blocking_list="${BELLHOP_TEST_BLOCKING_LIST:-scripts/blocking-test-suites.txt}"
# Read before the wait for a build slot, so that a refusal is immediate, and again with the slot, because the
# list may change during the wait.
read_blocking_list() {
  blocking_regex=""
  [ "$run_swift" -eq 1 ] && [ ${#filter[@]} -eq 0 ] || return 0
  [ -r "$blocking_list" ] || { echo "cannot read the blocking suite list $blocking_list" >&2; exit 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -n "$line" ] || continue
    case "$line" in
      [0-9]*|*[!A-Za-z0-9_]*) echo "$blocking_list: \"$line\" is not a Swift suite name" >&2; exit 2 ;;
    esac
    blocking_regex="${blocking_regex:+$blocking_regex|}$line"
  done <"$blocking_list"
  [ -n "$blocking_regex" ] || { echo "$blocking_list names no suite, so pass B would run nothing" >&2; exit 2; }
  blocking_regex="\\.($blocking_regex)[./]"
}
read_blocking_list

# One slot per swift test process: pass A and pass B, or the one focused run in slot 0.
pass_n=0
pass_log=()
pass_events=()
pass_exit=()
pass_watchdog=()
pass_failure=()
pass_count=()
fifo_dir=""
guard_pid=""
tee_pid=""
slot_take_pid=""
pending_sig=""
tmp_home=""
mount_cmd="${BELLHOP_TEST_MOUNT:-mount}"
detach_cmd="${BELLHOP_TEST_DETACH:-hdiutil}"
rm_cmd="${BELLHOP_TEST_RM:-rm}"

# Detaches every mount under the temp home, deepest first: Xcode tools with HOME redirected can mount a
# disk image there (the Metal toolchain), which rm cannot remove. Matches /var and /private/var.
detach_mounts_under() { # DIR
  local dir="$1" canon prefixes mp p hit list
  canon="$(cd "$dir" && pwd -P)" || canon="$dir"
  prefixes="$dir"$'\n'"$canon"$'\n'
  for p in "$dir" "$canon"; do
    case "$p" in
      /private/*) prefixes="$prefixes${p#/private}"$'\n' ;;
      /var/*|/tmp/*|/etc/*) prefixes="$prefixes/private$p"$'\n' ;;
    esac
  done
  list="$("$mount_cmd" 2>/dev/null | sed -n 's/^[^ ]* on \(.*\) ([^()]*)$/\1/p' || true)"
  # Longest path first, so a mount inside another is detached before its parent.
  list="$(while IFS= read -r mp; do [ -z "$mp" ] || printf '%s %s\n' "${#mp}" "$mp"; done <<<"$list" | sort -rn | cut -d' ' -f2-)"
  while IFS= read -r mp; do
    [ -n "$mp" ] || continue
    hit=""
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      case "$mp" in "$p"|"$p"/*) hit=1 ;; esac
    done <<<"$prefixes"
    if [ -n "$hit" ] && { "$detach_cmd" detach "$mp" >/dev/null 2>&1 || "$detach_cmd" detach -force "$mp" >/dev/null 2>&1; }; then
      echo "note: detached $mp from the temp home" >&2
    fi
  done <<<"$list"
}

# Removes the temp home. A failure is one warning line and never changes the run's result.
remove_tmp_home() {
  local errs n rm_flags
  detach_mounts_under "$tmp_home"
  errs="$(mktemp "${TMPDIR:-/tmp}/bellhop-test-rm.XXXXXX")" || errs=/dev/null
  # Never cross into a volume that is still mounted (a detach that failed): BSD rm -x, GNU --one-file-system.
  case "$(uname -s)" in Darwin) rm_flags=(-rfx) ;; *) rm_flags=(-rf --one-file-system) ;; esac
  if "$rm_cmd" "${rm_flags[@]}" "$tmp_home" 2>"$errs" && [ ! -e "$tmp_home" ]; then
    [ "$errs" = /dev/null ] || rm -f "$errs"
    return 0
  fi
  n="$(wc -l <"$errs" | tr -d ' ')"
  [ "$errs" = /dev/null ] || rm -f "$errs"
  echo "warning: could not remove the temp home $tmp_home ($n error lines from rm); the run's result is unchanged" >&2
}

# Signals the guard and waits for it (it stops its command first), then ends tee, so nothing still writes
# to the temp files when they are removed.
stop_guard() { # SIGNAL
  # A wait for a build slot ends with TERM: a background job of a script ignores SIGINT. A TERM that comes
  # before the job has become the new program is lost, so it is sent until the job is gone.
  if [ -n "$slot_take_pid" ]; then
    while kill -TERM "$slot_take_pid" 2>/dev/null; do sleep 0.1 || true; done
    wait "$slot_take_pid" 2>/dev/null || true
    slot_take_pid=""
  fi
  if [ -n "$guard_pid" ]; then
    kill "-$1" "$guard_pid" 2>/dev/null || true
    wait "$guard_pid" 2>/dev/null || true
    guard_pid=""
  fi
  if [ -n "$tee_pid" ]; then
    kill -TERM "$tee_pid" 2>/dev/null || true
    wait "$tee_pid" 2>/dev/null || true
    tee_pid=""
  fi
}

remove_pass_files() {
  local i
  for ((i = 0; i < pass_n; i++)); do
    [ -z "${pass_log[i]:-}" ] || rm -f "${pass_log[i]}" || true
    [ -z "${pass_events[i]:-}" ] || rm -f "${pass_events[i]}" || true
    pass_log[i]=""
    pass_events[i]=""
  done
}

cleanup() {
  local status=$?
  stop_guard TERM
  [ -z "$fifo_dir" ] || rm -rf "$fifo_dir"
  remove_pass_files
  [ -z "$tmp_home" ] || remove_tmp_home || true
  exit "$status"
}
# Signals exit through the EXIT trap, so the temp files are removed. The guard runs in the background
# because bash holds a trap back while a foreground command runs.
trap cleanup EXIT
install_traps() {
  trap 'stop_guard HUP; exit 129' HUP
  trap 'stop_guard INT; exit 130' INT
  trap 'stop_guard TERM; exit 143' TERM
}
# While tee and the guard are being started their pids are not known yet, so a signal is only noted.
hold_traps() {
  pending_sig=""
  trap 'pending_sig=HUP' HUP
  trap 'pending_sig=INT' INT
  trap 'pending_sig=TERM' TERM
}
# Restores the traps, then acts on a signal noted while they were held. Every exit from that interval comes
# through here, failures included.
settle_signal() {
  install_traps
  case "$pending_sig" in
    HUP) stop_guard HUP; exit 129 ;;
    INT) stop_guard INT; exit 130 ;;
    TERM) stop_guard TERM; exit 143 ;;
  esac
}
install_traps

# Blocks until this run has a build slot, or needs none. The wait is in the background for the same reason as
# the guard: bash holds a trap back while a foreground command runs.
take_slot() {
  hold_traps
  # take inherits the whole environment on purpose: it needs PATH for python3 and reads the slot variables.
  python3 -I scripts/build-slot.py take --for $$ --command "$slot_command" >/dev/null &
  slot_take_pid=$!
  settle_signal
  wait "$slot_take_pid" || echo "build slots: not queueing, scripts/build-slot.py failed" >&2
  slot_take_pid=""
  export BELLHOP_BUILD_SLOT_HELD=1
}

if [ "${BELLHOP_TEST_HOMES_PROVIDED:-}" = 1 ]; then
  for var in HOME CFFIXED_USER_HOME BELLHOP_HOME CODEX_HOME; do
    [ -n "${!var:-}" ] || { echo "BELLHOP_TEST_HOMES_PROVIDED=1 needs $var set" >&2; exit 2; }
  done
else
  tmp_home="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-test-home.XXXXXX")"
  tmp_home="$(cd "$tmp_home" && pwd)"
  export BELLHOP_TEST_REAL_HOME="${BELLHOP_TEST_REAL_HOME:-$HOME}"
  mkdir -p "$tmp_home/bellhop" "$tmp_home/codex"
  export HOME="$tmp_home" CFFIXED_USER_HOME="$tmp_home" BELLHOP_HOME="$tmp_home/bellhop" CODEX_HOME="$tmp_home/codex"
fi

[ "$what" = portable ] || take_slot
read_blocking_list

failed=()
summary=()
left_out=()

record() { # NAME STATUS SECONDS
  echo "== $1: $2 ($3s)"
  summary+=("$(printf '%-8s %5ss  %s' "$2" "$3" "$1")")
  [ "$2" = PASS ] || failed+=("$1")
}
# stage NAME CMD...: run one stage and record it. The command runs inside `||`, so set -e is off
# in it: a stage function must check each step itself and return non-zero on failure.
stage() {
  local name="$1" started=$SECONDS status=PASS
  shift
  "$@" || status=FAIL
  record "$name" "$status" "$((SECONDS - started))"
}
skip_stage() { # NAME REASON
  echo "== $1: NOT RUN ($2)"
  summary+=("$(printf '%-8s %5s   %s' 'NOT RUN' - "$1")")
  failed+=("$1")
}
leave_out() { # NAME: a stage skipped on request is shown, and is not a failure
  echo "== $1: SKIPPED (--skip-runner-tests)"
  summary+=("$(printf '%-8s %5s   %s' SKIPPED - "$1")")
  left_out+=("$1")
}

# A message on its own line even when swift's last output had no trailing newline.
note() { printf '\n%s\n' "$*"; }

# guarded LOG GUARD_ARGS...: runs hang-guard.sh, copies its output to LOG and sets guard_code. The fifo to
# tee keeps the guard itself the background job, so a signal reaches it and its status is kept. set -m
# gives it its own process group and a SIGINT that is not ignored. Non-zero if the setup failed.
guarded() {
  local log="$1"
  shift
  guard_code=0
  hold_traps
  fifo_dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-test-fifo.XXXXXX")" || { settle_signal; return 1; }
  mkfifo "$fifo_dir/out" || { settle_signal; rm -rf "$fifo_dir"; fifo_dir=""; return 1; }
  tee "$log" <"$fifo_dir/out" &
  tee_pid=$!
  set -m
  scripts/hang-guard.sh "$@" >"$fifo_dir/out" 2>&1 </dev/null &
  guard_pid=$!
  set +m
  settle_signal
  wait "$guard_pid" || guard_code=$?
  guard_pid=""
  wait "$tee_pid" || true
  tee_pid=""
  rm -rf "$fifo_dir"; fifo_dir=""
}
# A script stage takes the same path as swift test, so a signal or the guard can stop it.
guarded_stage() { guarded /dev/null -- "$@" || return 1; return "$guard_code"; }

# Prefer Swift Testing's source fields. Older or incomplete event streams can fall back to
# verified console locations or suite declarations. The annotation messages are fixed.
annotate_swift_failures() { # EVENTS_FILE LOG WATCHDOG_FLAG EXIT_CODE
  python3 -I - "$1" "$2" "$3" "$4" 2>/dev/null <<'PY'
import json
from pathlib import Path
import re
import sys

def field(value, key):
    return value.get(key) if isinstance(value, dict) else None

def coordinate(value):
    return type(value) is int and 1 <= value <= 999999

root = Path("Tests/BellhopTests")
filename = r"[A-Za-z0-9_]+\.swift"
identifier = r"[A-Za-z_][A-Za-z0-9_]*"
watchdog = sys.argv[3] == "1"
exit_124 = sys.argv[4] == "124"

def test_file(name):
    if re.fullmatch(filename, name):
        file = root / name
        if not file.is_symlink() and file.is_file():
            return file
    return None

def records(events):
    for raw in events:
        try:
            record = json.loads(raw)
        except ValueError:
            continue
        yield field(record, "kind"), field(record, "payload")

def source_location(source):
    file_id = field(source, "fileID")
    if not isinstance(file_id, str) or not file_id.startswith("BellhopTests/"):
        return None
    file = test_file(file_id[len("BellhopTests/"):])
    source_path = field(source, "_filePath")
    if file is None or source_path not in (None, str(file), str(file.absolute())):
        return None
    line, column = field(source, "line"), field(source, "column")
    if not coordinate(line) or (column is not None and not coordinate(column)):
        return None
    return file, line, column

def issue_locations(events):
    for kind, payload in records(events):
        if kind != "event" or field(payload, "kind") != "issueRecorded":
            continue
        issue = field(payload, "issue")
        if field(issue, "isKnown") is not True and (location := source_location(field(issue, "sourceLocation"))):
            yield location

def unfinished_functions(events):
    tests, started, finished = {}, {}, set()
    for kind, payload in records(events):
        event = field(payload, "kind")
        if kind == "test" and isinstance(test_id := field(payload, "id"), str):
            tests[test_id] = payload
        elif kind == "event" and isinstance(test_id := field(payload, "testID"), str):
            if event == "testStarted":
                started[test_id] = None
            elif event in ("testEnded", "testSkipped"):
                finished.add(test_id)

    # A function ID ends in its declaration position. A suite ID has no such suffix.
    function_id = re.compile(
        rf"BellhopTests(?:\.{identifier})*/{identifier}\([\w:]*\)/({filename}):([1-9][0-9]{{0,5}}):([1-9][0-9]{{0,5}})"
    )
    for test_id in started:
        if test_id in finished:
            continue
        test = tests.get(test_id)
        if test is not None and field(test, "kind") != "function":
            continue
        source = field(test, "sourceLocation")
        if source is not None:
            if (location := source_location(source)):
                yield location
        elif (match := function_id.fullmatch(test_id)) and (file := test_file(match[1])):
            yield file, int(match[2]), int(match[3])

def console_locations(log):
    issue = re.compile(r'^✘ Test (?:[\w]+\([\w:]*\)|"[^"\r\n]+") recorded an issue (.*)$')
    position = re.compile(rf"(?:^|(?<= ))at (\S+\.swift):([1-9][0-9]{{0,5}})(?::([1-9][0-9]{{0,5}}))?(?=:(?: |$)|$)")
    for text in log:
        match = issue.match(text)
        if not match:
            continue
        detail = match[1]
        location = position.match(detail)
        if location is None and re.match(r"with [1-9][0-9]* arguments? ", detail):
            matches = list(position.finditer(detail))
            if len(matches) == 1:
                location = matches[0]
        if location and (file := test_file(location[1])):
            yield file, int(location[2]), int(location[3]) if location[3] else None

def suite_locations(log):
    failed_suite = re.compile(rf"✘ Suite ({identifier}) failed after [0-9]+(?:\.[0-9]+)? seconds?\b.*")
    unfinished_suite = re.compile(rf"  Suite ({identifier})")
    requests = {}
    unfinished = False
    for text in log:
        text = text.rstrip("\n")
        if watchdog and text == "Started and not finished:":
            unfinished = True
            continue
        if unfinished and not text.startswith("  "):
            unfinished = False
        if unfinished and (match := unfinished_suite.fullmatch(text)):
            requests[match[1]] = "Swift test watchdog reported an unfinished suite."
        if (match := failed_suite.fullmatch(text)):
            requests.setdefault(match[1], "Swift Testing reported a failed suite.")
    if not requests:
        return
    attribute = rf"@{identifier}(?:\([^\n)]*\))?\s+"
    declaration = re.compile(
        rf"(?m)^[ \t]*(?:{attribute})*@Suite(?:\([^\n)]*\))?\s+(?:{attribute})*"
        rf"(?:(?:final|private|fileprivate|internal|public)\s+)*(?:struct|class|enum) ({identifier})\b"
    )
    for path in sorted(root.glob("*.swift")):
        if not (file := test_file(path.name)):
            continue
        source = file.read_text(encoding="utf-8", errors="replace")
        for suite in declaration.finditer(source):
            if suite[1] in requests:
                yield file, source.count("\n", 0, suite.start(1)) + 1, requests[suite[1]]

def emit(locations):
    seen = set()
    for file, line, column, message in locations:
        location = f"file={file},line={line}" + (f",col={column}" if column is not None else "")
        if location in seen:
            continue
        seen.add(location)
        print(f"::error {location}::{message}")
        if len(seen) == 5:
            break
    return bool(seen)

def issue_annotations(locations):
    return ((*location, "Swift Testing recorded a failure.") for location in locations)

def event_annotations(events):
    if exit_124:
        for location in unfinished_functions(events):
            yield (*location, "Swift Testing started this test and did not report it finished before exit 124.")
        events.seek(0)
    yield from issue_annotations(issue_locations(events))

if sys.argv[1]:
    with open(sys.argv[1], "rb") as events:
        if emit(event_annotations(events)):
            sys.exit(0)
with open(sys.argv[2], encoding="utf-8", errors="replace") as log:
    if not emit(issue_annotations(console_locations(log))):
        log.seek(0)
        emit((file, line, None, message) for file, line, message in suite_locations(log))
PY
}

# With only the Command Line Tools, Swift Testing sits in a Frameworks directory SwiftPM does not search, and
# plain `swift test` runs nothing. The hook build takes the same flags: with others, it and the tests would each
# recompile the modules they share.
flags=()
CLT=/Library/Developer/CommandLineTools/Library/Developer
if [ -d "$CLT/Frameworks/Testing.framework" ]; then
  flags=(-Xswiftc -F"$CLT/Frameworks"
         -Xlinker -rpath -Xlinker "$CLT/Frameworks"
         -Xlinker -rpath -Xlinker "$CLT/usr/lib")
fi

# swift_pass SLOT LABEL MIN SHOW_FLOOR SWIFT_TEST_ARGS...: one swift test process, its result in the pass_*
# slot. Non-zero, with pass_failure set, if it failed, printed no passing count or ran under MIN.
# SHOW_FLOOR=1 (focused runs only) puts the floor in the count message.
swift_pass() {
  local i="$1" label="$2" min="$3" show_floor="$4" code count last
  shift 4
  pass_n=$((i + 1))
  pass_exit[i]=0
  pass_watchdog[i]=0
  pass_count[i]=""
  pass_log[i]=""
  pass_events[i]=""
  pass_failure[i]="$label could not start."
  pass_log[i]="$(mktemp "${TMPDIR:-/tmp}/bellhop-swift-test.XXXXXX")" || { pass_log[i]=""; return 1; }
  # swift test prints in big blocks into a pipe, so the guard watches the event file too.
  pass_events[i]="$(mktemp "${TMPDIR:-/tmp}/bellhop-test-events.XXXXXX")" || { pass_events[i]=""; return 1; }
  guarded "${pass_log[i]}" --after 'Test run started' --events "${pass_events[i]}" -- \
    "$swift_cmd" test ${swiftpm[@]+"${swiftpm[@]}"} "$@" ${flags[@]+"${flags[@]}"} \
    --event-stream-output-path "${pass_events[i]}" --event-stream-version 0 || return 1
  code=$guard_code
  pass_exit[i]=$code
  # The last "Test run with 2870 tests" line (no colour codes when piped), without thousands separators.
  last="$(grep -Eo 'Test run with [0-9,]+ tests?[^.]*' "${pass_log[i]}" | tail -n 1 || true)"
  count="$(grep -Eo 'with [0-9,]+' <<<"$last" | tr -dc '0-9' || true)"
  if [ "$code" -ne 0 ]; then
    pass_failure[i]="$label exited $code."
    if [ "$code" -eq 124 ] && grep -Eq '^FAIL: no output for [0-9]+ s$' "${pass_log[i]}"; then
      pass_failure[i]="$label exited 124 after the test watchdog timed out."
      pass_watchdog[i]=1
    fi
    note "$label exited $code"
    return 1
  fi
  if [ -z "$count" ]; then
    pass_failure[i]="$label exited 0 without reporting a test count."
    note "FAIL: $label printed no \"Test run with N tests\" line, so it may have run nothing (see the Command Line Tools note in AGENTS.md)"
    return 1
  fi
  case "$last" in *" passed"*) ;; *)
    pass_failure[i]="$label exited 0 but reported a failed test run."
    note "FAIL: $label exited 0 but its last count line does not say passed: $last"
    return 1 ;;
  esac
  if [ "$count" -lt "$min" ]; then
    pass_failure[i]="$label exited 0 but ran fewer tests than the configured minimum."
    if [ "$show_floor" -eq 1 ]; then
      note "FAIL: $label ran $count tests, below the floor of $min"
    elif [ "$count" -eq 0 ]; then
      note "FAIL: $label ran $count tests: a pass that runs nothing is not a pass"
    else
      note "FAIL: $label ran $count tests, below its floor of $min (the default floors in scripts/test.sh)"
    fi
    return 1
  fi
  pass_failure[i]=""
  pass_count[i]="$count"
  if [ "$show_floor" -eq 1 ]; then
    note "$label ran $count tests (floor $min)"
  else
    note "$label ran $count tests"
  fi
}

# The failures of every pass that failed, in order, in one line for the CI summary.
join_pass_failures() {
  local i text=""
  for ((i = 0; i < pass_n; i++)); do
    [ -z "${pass_failure[i]:-}" ] || text="${text:+$text }${pass_failure[i]}"
  done
  printf '%s' "$text"
}

# The full run is pass A (all but the blocking suites) and pass B (those, one at a time) on one build.
# B runs even when A fails, so one run shows every failure.
unit_stage() {
  local a=0 b=0 sum
  swift_failure="swift test could not start."
  if [ ${#filter[@]} -gt 0 ]; then
    swift_pass 0 "swift test" "$min_tests" 1 "${filter[@]}" || a=1
    swift_failure="$(join_pass_failures)"
    return "$a"
  fi
  note "swift test pass A: every test except the suites in $blocking_list"
  swift_pass 0 "swift test pass A" "$floor_a" 0 --skip "$blocking_regex" || a=1
  note "swift test pass B: only the suites in $blocking_list, one test at a time"
  swift_pass 1 "swift test pass B" "$floor_b" 0 --no-parallel --filter "$blocking_regex" || b=1
  if [ "$a" -ne 0 ] || [ "$b" -ne 0 ]; then
    swift_failure="$(join_pass_failures)"
    return 1
  fi
  sum=$((10#${pass_count[0]} + 10#${pass_count[1]}))
  if [ "$sum" -lt "$min_tests" ]; then
    swift_failure="swift test exited 0 but ran fewer tests than the configured minimum."
    note "FAIL: swift test ran $sum tests (pass A ${pass_count[0]}, pass B ${pass_count[1]}), below the floor of $min_tests (BELLHOP_TEST_MIN_TESTS)"
    return 1
  fi
  swift_failure=""
  note "swift test ran $sum tests (floor $min_tests): pass A ${pass_count[0]}, pass B ${pass_count[1]}"
}

# Run through the guard so that a signal reaches the build at once; the marker is the build's last
# line, so the guard never counts its silence.
hook_build_stage() {
  guarded /dev/null --after 'Build complete' -- \
    "$swift_cmd" build ${swiftpm[@]+"${swiftpm[@]}"} --product bellhop-hook ${flags[@]+"${flags[@]}"} || return 1
  return "$guard_code"
}

swift_failure=""
if [ "$run_swift" -eq 1 ]; then
  stage "swift tests" unit_stage
  if [ "${GITHUB_ACTIONS:-}" = true ] && [ -n "$swift_failure" ]; then
    for ((pass = 0; pass < pass_n; pass++)); do
      [ -n "${pass_failure[pass]}" ] || continue
      if [ "${pass_exit[pass]}" -eq 124 ]; then
        printf '::error::%s\n' "${pass_failure[pass]}"
      fi
      if [ -s "${pass_events[pass]}" ] || [ -s "${pass_log[pass]}" ]; then
        annotate_swift_failures "${pass_events[pass]}" "${pass_log[pass]}" "${pass_watchdog[pass]}" "${pass_exit[pass]}" || true
      fi
    done
  fi
  remove_pass_files
fi

if [ "$run_hook" -eq 1 ]; then
  # The two hook stages run the freshly built binary, never a stale one.
  hook_started=$SECONDS
  if hook_build_stage; then
    record "hook build" PASS "$((SECONDS - hook_started))"
    stage "task-hook" guarded_stage python3 -I "$stages/test-task-hook.py" .build/debug/bellhop-hook
    stage "hook" guarded_stage bash "$stages/test-hook.sh"
  else
    record "hook build" FAIL "$((SECONDS - hook_started))"
    skip_stage "task-hook" "hook build failed"
    skip_stage "hook" "hook build failed"
  fi
fi

if [ "$run_mac" -eq 1 ]; then
  stage "release" guarded_stage bash "$stages/test-release.sh"
  stage "release-workflow" guarded_stage bash "$stages/test-release-workflow.sh"
  stage "sign-update" guarded_stage bash "$stages/test-sign-update.sh"
  stage "check-newer-release" guarded_stage bash "$stages/test-check-newer-release.sh"
  stage "cask" guarded_stage bash "$stages/test-homebrew-cask.sh"
  stage "relaunch" guarded_stage bash "$stages/test-relaunch.sh"
  stage "build" guarded_stage bash "$stages/test-build.sh"
  stage "gate" guarded_stage bash "$stages/test-gate.sh"
  stage "worktree" guarded_stage bash "$stages/test-worktree.sh"
  stage "install-main" guarded_stage bash "$stages/test-install-main.sh"
  stage "build-slot" guarded_stage bash "$stages/test-build-slot.sh"
fi
if [ "$run_portable" -eq 1 ]; then
  stage "check-banned" guarded_stage bash "$stages/test-check-banned.sh"
  stage "ci-workflows" guarded_stage bash "$stages/test-ci-workflows.sh"
  stage "ci-changes" guarded_stage bash "$stages/test-ci-changes.sh"
fi
if [ "$run_mac" -eq 1 ]; then
  if [ "$skip_runner_tests" -eq 1 ]; then
    leave_out "test-entry"
    leave_out "hang-guard"
  else
    stage "test-entry" guarded_stage bash "$stages/test-test-entry.sh"
    stage "hang-guard" guarded_stage bash "$stages/test-hang-guard.sh"
  fi
fi

echo
echo "== summary"
printf '%s\n' "${summary[@]}"
if [ ${#failed[@]} -gt 0 ]; then
  names=""
  for n in "${failed[@]}"; do names="${names:+$names, }$n"; done
  echo "FAILED: $names"
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    printf '::error::Failed test stages: %s%s\n' "$names" "${swift_failure:+. $swift_failure}"
  fi
  exit 1
fi
if [ ${#left_out[@]} -gt 0 ]; then
  names=""
  for n in "${left_out[@]}"; do names="${names:+$names, }$n"; done
  echo "all stages that ran passed; skipped: $names"
else
  echo "all stages passed"
fi
