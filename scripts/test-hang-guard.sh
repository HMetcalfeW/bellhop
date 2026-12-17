#!/usr/bin/env bash
# Tests scripts/hang-guard.sh against fake commands, and that scripts/test.sh runs through it.
# Never builds anything. The guard's limits are in real seconds because time is what it measures.
set -euo pipefail
cd "$(dirname "$0")/.."
GUARD="$PWD/scripts/hang-guard.sh"
TEST_SH="$PWD/scripts/test.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-hang-guard-tests.XXXXXXXX")"
fakes="$dir/fakes"
mkdir -p "$fakes"
# Fakes that outlive a failed guard must not outlive the test.
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() {
  local f
  for f in "$dir"/*.pid; do
    [ -e "$f" ] || continue
    kill -KILL "$(cat "$f")" 2>/dev/null || true
  done
  rm -rf "$dir"
}
trap cleanup EXIT

fail=0
code=0
out=""
err=""

# run LIMIT GUARD_ARGS... : runs the guard with BELLHOP_TEST_HANG_SECONDS=LIMIT, output into files so
# a process that outlives the guard cannot hold the capture open.
run() {
  local limit="$1"; shift
  code=0
  BELLHOP_TEST_HANG_SECONDS="$limit" FAKE_DIR="$dir" "$GUARD" "$@" >"$dir/out" 2>"$dir/err" </dev/null || code=$?
  out="$(cat "$dir/out")"
  err="$(cat "$dir/err")"
}

check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else
    echo "FAIL $name (exit $code)"
    echo "  stdout: $(head -n 8 <<<"$out")"
    echo "  stderr: $(head -n 8 <<<"$err")"
    fail=1
  fi
}
# shellcheck disable=SC2329  # these are invoked through check
code_is() { [ "$code" -eq "$1" ]; }
# shellcheck disable=SC2329
out_has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
err_has() { case "$err" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
err_lacks() { ! err_has "$1"; }
# shellcheck disable=SC2329
err_empty() { [ -z "$err" ]; }
# shellcheck disable=SC2329
gone() { ! kill -0 "$(cat "$dir/$1.pid")" 2>/dev/null; }

# A fake whose output is the Swift Testing shape and which then goes quiet with a grandchild.
cat > "$fakes/hang" <<'STUB'
#!/bin/bash
echo $$ > "$FAKE_DIR/fake.pid"
sleep 300 &
echo $! > "$FAKE_DIR/grandchild.pid"
echo "◇ Test run started."
echo "◇ Suite Stuck started."
echo "◇ Test a() started."
echo "✔ Test a() passed after 0.001 seconds."
echo "◇ Test b() started."
echo "◇ Test c(_:) started."
echo "✔ Test c(_:) with 2 test cases passed after 0.002 seconds."
sleep 300
STUB
cat > "$fakes/talk" <<'STUB'
#!/bin/bash
echo "to stdout"
echo "to stderr" >&2
STUB
cat > "$fakes/exit3" <<'STUB'
#!/bin/bash
echo "about to fail"
exit 3
STUB
# Silent for three limits, then prints the marker and finishes.
cat > "$fakes/slow-build" <<'STUB'
#!/bin/bash
sleep "$FAKE_SILENCE"
echo "Test run started."
STUB
# Prints a line every 0.2 s for 4 s: a run that keeps making progress.
cat > "$fakes/steady" <<'STUB'
#!/bin/bash
for i in $(seq 20); do echo "progress $i"; sleep 0.2; done
STUB
cat > "$fakes/plain-hang" <<'STUB'
#!/bin/bash
for i in $(seq 25); do printf 'fakeline-%02d\n' "$i"; done
sleep 300
STUB
chmod +x "$fakes"/*

# 1. A command that passes: status 0, both streams relayed to stdout, nothing of the guard's own.
run 5 -- "$fakes/talk"
check "a passing command exits 0" code_is 0
check "its stdout is relayed" out_has "to stdout"
check "its stderr is relayed to stdout" out_has "to stderr"
check "the guard prints nothing of its own" err_empty
check "the guard prints no FAIL line" err_lacks "FAIL"

# 2. A failing command's status passes through.
run 5 -- "$fakes/exit3"
check "a failing command's status passes through" code_is 3
check "a failing command's output is relayed" out_has "about to fail"

# 3. A hang: exit 124, the unfinished tests named, the whole group gone.
run 2 --after "Test run started" -- "$fakes/hang"
check "a hang exits 124" code_is 124
check "a hang says how long it was silent" err_has "FAIL: no output for 2 s"
check "the unfinished suite is named" err_has "Suite Stuck"
check "the unfinished test is named" err_has "b()"
check "a finished test is not named" err_lacks "a()"
check "a finished parameterized test is not named" err_lacks "c(_:)"
check "the command is gone when the guard returns" gone fake
check "its grandchild is gone when the guard returns" gone grandchild
check "the output before the hang was relayed" out_has "Test b() started."

# 4. Silence before the marker does not count.
FAKE_SILENCE=3 run 1 --after "Test run started" -- "$fakes/slow-build"
check "silence before the marker is not a hang" code_is 0
check "the marker was relayed" out_has "Test run started."
FAKE_SILENCE=3 run 1 -- "$fakes/slow-build"
check "without --after the same silence is a hang" code_is 124

# 5. A line every 0.2 s outlasts a 3 s limit.
run 3 -- "$fakes/steady"
check "steady output for longer than the limit is not a hang" code_is 0
check "steady output is relayed to the end" out_has "progress 20"

# 6. No Swift Testing lines: the last 20 lines are the report.
run 1 -- "$fakes/plain-hang"
check "a hang without Swift Testing lines exits 124" code_is 124
check "the last line is in the report" err_has "fakeline-25"
check "the twentieth line from the end is in the report" err_has "fakeline-06"
check "older lines are not in the report" err_lacks "fakeline-05"

# 7. Usage errors.
run 5
check "no command is a usage error" code_is 2
run 5 --
check "an empty command is a usage error" code_is 2
run 5 --after
check "--after without a value is a usage error" code_is 2
run 5 "$fakes/talk"
check "a command without -- is a usage error" code_is 2
run abc -- "$fakes/talk"
check "a non-numeric limit is a usage error" code_is 2
run 0 -- "$fakes/talk"
check "a zero limit is a usage error" code_is 2
run "" -- "$fakes/talk"
check "an empty limit is a usage error" code_is 2
check "a usage error says what to pass" err_has "BELLHOP_TEST_HANG_SECONDS"

# 8. Wiring: scripts/test.sh runs swift through the guard, and both hook stages too.
mkdir -p "$fakes/bin"
cat > "$fakes/bin/swift" <<'STUB'
#!/bin/bash
echo $$ > "$FAKE_DIR/swift.pid"
echo "$*" > "$FAKE_DIR/swift.args"
while [ $# -gt 0 ]; do
  [ "$1" = --event-stream-output-path ] && events="$2"
  shift
done
echo '{"kind":"test","payload":{"id":"M.S/wiredThrough()/F.swift:1:1","kind":"function","name":"wiredThrough()"},"version":0}' >> "$events"
echo '{"kind":"event","payload":{"kind":"runStarted","messages":[{"symbol":"default","text":"Test run started."}]},"version":0}' >> "$events"
echo '{"kind":"event","payload":{"kind":"testStarted","testID":"M.S/wiredThrough()/F.swift:1:1"},"version":0}' >> "$events"
# Bounded so an unguarded run ends, with status 0, instead of hanging this test.
sleep 15
STUB
chmod +x "$fakes/bin/swift"
code=0
PATH="$fakes/bin:$PATH" FAKE_DIR="$dir" BELLHOP_TEST_HANG_SECONDS=1 "$TEST_SH" unit >"$dir/out" 2>"$dir/err" </dev/null || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
# test.sh records the stage as failed and exits 1; the guard's 124 shows in the stage's note.
check "test.sh fails a run whose swift test hangs" code_is 1
check "test.sh says the guard stopped swift test" out_has "swift test exited 124"
check "test.sh names the test that did not finish" out_has "wiredThrough()"
check "test.sh leaves no swift process behind" gone swift
check "test.sh gives swift test an event file" grep -q -- '--event-stream-output-path .* --event-stream-version 0' "$dir/swift.args"
# shellcheck disable=SC2016  # the $stages in each pattern is text in test.sh, not an expansion
check "test.sh runs test-hook.sh through the guard" grep -qF 'hang-guard.sh -- bash "$stages/test-hook.sh"' "$TEST_SH"
# shellcheck disable=SC2016
check "test.sh runs test-task-hook.py through the guard" grep -qF 'hang-guard.sh -- python3 -I "$stages/test-task-hook.py"' "$TEST_SH"
# shellcheck disable=SC2016
check "test.sh runs this test in the full run" grep -qF 'bash "$stages/test-hang-guard.sh"' "$TEST_SH"

# 9. A signal to the guard stops the group the same way. The guard is started with job control so it
# has its own process group, as a shell job has, and does not inherit an ignored SIGINT. INT-GROUP
# signals the guard's whole group, as a terminal's Ctrl-C does; the command is in another group.
for spec in TERM HUP INT INT-GROUP; do
  sig="${spec%%-*}"
  rm -f "$dir/fake.pid" "$dir/grandchild.pid"
  code=0
  set -m
  BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/hang" >"$dir/out" 2>"$dir/err" </dev/null &
  guard_pid=$!
  set +m
  # The fake writes its grandchild's pid first, so waiting on that file waits for the whole tree.
  until [ -s "$dir/grandchild.pid" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
  case "$spec" in
    INT-GROUP) kill -INT -- "-$guard_pid" 2>/dev/null || true ;;
    *) kill "-$sig" "$guard_pid" 2>/dev/null || true ;;
  esac
  wait "$guard_pid" || code=$?
  out="$(cat "$dir/out")"
  err="$(cat "$dir/err")"
  case "$sig" in TERM) want=143 ;; HUP) want=129 ;; INT) want=130 ;; esac
  check "SIG$spec stops the guard with $want" code_is "$want"
  check "SIG$spec stops the command" gone fake
  check "SIG$spec stops its grandchild" gone grandchild
done

# 10. swift test holds its console output back when stdout is a pipe; the event file is the live
# signal. The fake buffers its console output the same way (python, no flush) and writes events as
# they happen. It also starts a child in its own session, as swiftpm-testing-helper does.
cat > "$fakes/buffered" <<'STUB'
#!/usr/bin/env python3
import json
import os
import sys
import time

events = open(os.environ["FAKE_EVENTS"], "a")


def emit(kind, test_id=None, **extra):
    if kind in ("suite", "function"):
        record = {"kind": "test", "payload": {"id": test_id, "kind": kind, "name": extra["name"]}}
    else:
        record = {"kind": "event", "payload": {"kind": kind}}
        if kind == "runStarted":
            record["payload"]["messages"] = [{"symbol": "default", "text": "Test run started."}]
        if test_id:
            record["payload"]["testID"] = test_id
    events.write(json.dumps(record) + "\n")
    events.flush()


print("Test run started.")  # block-buffered: stdout is a pipe, and nothing flushes it
if os.environ.get("FAKE_ESCAPE") and os.fork() == 0:
    os.setsid()
    with open(os.environ["FAKE_DIR"] + "/escaped.pid", "w") as pid_file:
        pid_file.write(str(os.getpid()))
    time.sleep(300)
    sys.exit(0)
emit("suite", "M.Stuck", name="Stuck")
for name in ("a()", "b()", "c()"):
    emit("function", "M.Stuck/" + name, name=name)
emit("runStarted")
for test_id in ("M.Stuck", "M.Stuck/a()", "M.Stuck/b()", "M.Stuck/c()"):
    emit("testStarted", test_id)
emit("testEnded", "M.Stuck/a()")
emit("testSkipped", "M.Stuck/c()")
if os.environ.get("FAKE_STEADY"):
    for i in range(20):
        emit("testStarted", "M.Stuck/steady%d" % i)
        time.sleep(0.2)
    sys.exit(0)
time.sleep(20)  # bounded so a guard that never fires ends the run with status 0
STUB
chmod +x "$fakes/buffered"

: > "$dir/events.jsonl"
FAKE_EVENTS="$dir/events.jsonl" FAKE_ESCAPE=1 run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/buffered"
check "a hang is found from the event file while the console is silent" code_is 124
check "the console really was held back" test -z "$out"
check "an unfinished test is named from the events" err_has "Test b()"
check "the unfinished suite is named from the events" err_has "Suite Stuck"
check "a finished test is not named from the events" err_lacks "a()"
check "a skipped test is not named from the events" err_lacks "c()"
check "a child in its own session is gone when the guard returns" gone escaped

: > "$dir/events.jsonl"
FAKE_EVENTS="$dir/events.jsonl" FAKE_STEADY=1 run 3 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/buffered"
check "events keep a run alive while the console is silent" code_is 0

run 5 --events
check "--events without a file is a usage error" code_is 2

# 11. A report that cannot be built must not decide the exit status or leave the command running.
# The events hold records that are not JSON objects, one with a payload that is not an object, and
# an issue the run recorded before it hung.
cat > "$fakes/garbled" <<'STUB'
#!/bin/bash
echo $$ > "$FAKE_DIR/fake.pid"
sleep 300 &
echo $! > "$FAKE_DIR/grandchild.pid"
{
  echo '[1]'
  echo '"a bare string"'
  echo 'null'
  echo '{"kind":"event","payload":5}'
  echo '{"kind":"test","payload":{"id":"M.S/b()/F.swift:1:1","kind":"function","name":"b()"},"version":0}'
  echo '{"kind":"event","payload":{"kind":"runStarted","messages":[{"symbol":"default","text":"Test run started."}]},"version":0}'
  echo '{"kind":"event","payload":{"kind":"testStarted","testID":"M.S/b()/F.swift:1:1"},"version":0}'
  echo '{"kind":"event","payload":{"kind":"issueRecorded","testID":"M.S/b()/F.swift:1:1","issue":{"isKnown":false,"sourceLocation":{"fileID":"M/F.swift","_filePath":"/src/F.swift","line":7,"column":5}},"messages":[{"symbol":"fail","text":"Expectation failed: (x -> 1) == (y -> 2)"}]},"version":0}'
  echo '{"kind":"event","payload":{"kind":"issueRecorded","testID":"M.S/b()/F.swift:1:1","issue":{"isKnown":true},"messages":[{"symbol":"fail","text":"expected failure text"}]},"version":0}'
} >> "$FAKE_EVENTS"
sleep 300
STUB
chmod +x "$fakes/garbled"

: > "$dir/events.jsonl"
rm -f "$dir/fake.pid" "$dir/grandchild.pid"
FAKE_EVENTS="$dir/events.jsonl" run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/garbled"
check "events with non-object records still end in 124" code_is 124
check "events with non-object records leave no command" gone fake
check "events with non-object records leave no grandchild" gone grandchild
check "the report reads past non-object records" err_has "Test b()"
check "the report has no traceback" err_lacks "Traceback"
check "a recorded issue is printed" err_has "Expectation failed: (x -> 1) == (y -> 2)"
check "a recorded issue names its test" err_has "b(): Expectation failed"
check "a recorded issue gives its location" err_has "/src/F.swift:7"
check "a known issue is not printed" err_lacks "expected failure text"

# A reader that fails outright: the command is already gone when the report runs, and the exit is 124.
mkdir -p "$fakes/pybin"
cat > "$fakes/pybin/python3" <<'STUB'
#!/bin/bash
if kill -0 "$(cat "$FAKE_DIR/fake.pid")" 2>/dev/null; then echo alive > "$FAKE_DIR/py.state"; else echo gone > "$FAKE_DIR/py.state"; fi
echo "python3 broke" >&2
exit 1
STUB
chmod +x "$fakes/pybin/python3"
: > "$dir/events.jsonl"
rm -f "$dir/fake.pid" "$dir/grandchild.pid" "$dir/py.state"
PATH="$fakes/pybin:$PATH" FAKE_EVENTS="$dir/events.jsonl" run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/garbled"
check "a failing report reader still ends in 124" code_is 124
check "a failing report reader leaves no command" gone fake
check "a failing report reader leaves no grandchild" gone grandchild
check "the command is stopped before the report runs" grep -qx gone "$dir/py.state"
check "a failing report still says it was a hang" err_has "FAIL: no output for 2 s"

# Many issues are capped.
cat > "$fakes/many-issues" <<'STUB'
#!/bin/bash
echo $$ > "$FAKE_DIR/fake.pid"
{
  echo '{"kind":"event","payload":{"kind":"runStarted","messages":[{"symbol":"default","text":"Test run started."}]},"version":0}'
  for i in $(seq 30); do
    echo '{"kind":"event","payload":{"kind":"issueRecorded","issue":{"isKnown":false},"messages":[{"symbol":"fail","text":"issue-number-'"$i"'-end"}]},"version":0}'
  done
} >> "$FAKE_EVENTS"
sleep 300
STUB
chmod +x "$fakes/many-issues"
: > "$dir/events.jsonl"
FAKE_EVENTS="$dir/events.jsonl" run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/many-issues"
check "a run with many issues still ends in 124" code_is 124
check "the 20th issue is printed" err_has "issue-number-20-end"
check "the 21st issue is not printed" err_lacks "issue-number-21-end"
check "the report says how many were left out" err_has "and 10 more"

# 12. The guard gives the command its own short TMPDIR and, however the guard ends, stops every
# process whose command line names that directory, then removes it. A helper started detached is
# not in the command's process tree, so only its temp path ties it to the run.
cat > "$fakes/detach" <<'STUB'
#!/bin/bash
echo "$TMPDIR" > "$FAKE_DIR/tmpdir"
# A subshell that ends at once and a group of its own: the helper is reparented to launchd and is
# neither a descendant nor in the command's group, as the helpers the tests start are. Its command
# line names the path through $0.
(
  set -m
  sh -c 'while :; do sleep 1; done' "$TMPDIR/marker" >/dev/null 2>&1 &
  echo $! > "$FAKE_DIR/detached.pid"
)
if [ -n "${FAKE_HANG:-}" ]; then
  echo "detached"
  sleep 300
fi
exit "${FAKE_EXIT:-0}"
STUB
chmod +x "$fakes/detach"
# shellcheck disable=SC2329  # these are invoked through check
run_dir_gone() { [ -s "$dir/tmpdir" ] && [ ! -e "$(cat "$dir/tmpdir")" ]; }
# shellcheck disable=SC2329
run_dir_is_short() { [ "$(wc -c <"$dir/tmpdir")" -lt 40 ]; }
# shellcheck disable=SC2329
run_dir_is_ours() { case "$(cat "$dir/tmpdir")" in /tmp/bellhop-run.*/) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
run_dir_is_not_callers() { [ "$(cat "$dir/tmpdir")" != "${TMPDIR:-}" ]; }

# A bystander whose command line does not name the run directory must survive every sweep below.
sleep 1001 &
echo $! > "$dir/bystander.pid"
disown

# (a) A normal end: the detached helper is gone, the directory is removed, the status is the command's.
rm -f "$dir/detached.pid" "$dir/tmpdir"
run 5 -- "$fakes/detach"
check "a detached helper: a passing command exits 0" code_is 0
check "a detached helper is gone after a normal end" gone detached
check "the run directory is removed after a normal end" run_dir_gone
rm -f "$dir/detached.pid" "$dir/tmpdir"
FAKE_EXIT=3 run 5 -- "$fakes/detach"
check "a detached helper: a failing command's status passes through" code_is 3
check "a detached helper is gone after a failing end" gone detached
check "the run directory is removed after a failing end" run_dir_gone

# (b) A hang: 124, the detached helper gone, the directory removed.
rm -f "$dir/detached.pid" "$dir/tmpdir"
FAKE_HANG=1 run 1 -- "$fakes/detach"
check "a hang with a detached helper exits 124" code_is 124
check "a detached helper is gone after a hang" gone detached
check "the run directory is removed after a hang" run_dir_gone

# (c) A signal to the guard: the signal's status, the detached helper gone, the directory removed.
for sig in TERM HUP INT; do
  rm -f "$dir/detached.pid" "$dir/tmpdir"
  code=0
  set -m
  FAKE_HANG=1 BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/detach" >"$dir/out" 2>"$dir/err" </dev/null &
  guard_pid=$!
  set +m
  until [ -s "$dir/detached.pid" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
  kill "-$sig" "$guard_pid" 2>/dev/null || true
  wait "$guard_pid" || code=$?
  out="$(cat "$dir/out")"
  err="$(cat "$dir/err")"
  case "$sig" in TERM) want=143 ;; HUP) want=129 ;; INT) want=130 ;; esac
  check "SIG$sig with a detached helper exits $want" code_is "$want"
  check "SIG$sig removes a detached helper" gone detached
  check "SIG$sig removes the run directory" run_dir_gone
done

# (d) The command sees its own short TMPDIR, not the caller's.
rm -f "$dir/detached.pid" "$dir/tmpdir"
run 5 -- "$fakes/detach"
check "the command's TMPDIR is under /tmp/bellhop-run." run_dir_is_ours
check "the command's TMPDIR is short enough for a Unix socket path" run_dir_is_short
check "the command's TMPDIR is not the caller's" run_dir_is_not_callers

# (e) A process that does not name the run directory is left alone.
check "a process outside the run is not stopped" kill -0 "$(cat "$dir/bystander.pid")"
kill "$(cat "$dir/bystander.pid")" 2>/dev/null || true

[ "$fail" -eq 0 ] && echo "hang-guard tests passed"
exit "$fail"
