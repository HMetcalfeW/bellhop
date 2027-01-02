#!/usr/bin/env bash
# Tests scripts/hang-guard.sh against fake commands, and that scripts/test.sh runs through it.
# Then tests the guard that the test bundle carries (Tests/TestOrphanGuard) in small C programs. Runs no Swift
# build. The guard's limits are in real seconds because time is what it measures.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."
# shellcheck source=/dev/null
. scripts/test-linked-fakes.bash
GUARD="$PWD/scripts/hang-guard.sh"
TEST_SH="$PWD/scripts/test.sh"
# Runs of test.sh in here use a fake swift, so they must not wait for or use up a real build slot.
export BELLHOP_BUILD_SLOTS=off

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-hang-guard-tests.XXXXXXXX")"
fakes="$dir/fakes"
mkdir -p "$fakes"
# Fakes that outlive a failed guard must not outlive the test.
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() {
  local f pid
  for f in "$dir"/*.pid; do
    [ -e "$f" ] || continue
    pid="$(cat "$f")"
    case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
    kill -KILL "$pid" 2>/dev/null || true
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
not() { ! "$@"; }
# running PID: 0 running, 1 not running, 2 cannot tell (ps failed). kill -0 succeeds on a zombie, so the
# state decides.
# shellcheck disable=SC2329  # invoked through alive and gone
running() { # PID
  local state
  kill -0 "$1" 2>/dev/null || return 1
  state="$(ps -o stat= -p "$1" 2>/dev/null)" || { kill -0 "$1" 2>/dev/null || return 1; return 2; }
  case "$state" in ''|Z*) return 1 ;; *) return 0 ;; esac
}
# shellcheck disable=SC2329
alive() { running "$(cat "$dir/$1.pid")"; }
# Gone means recorded with a valid pid, alive when recorded, and definitely not running now.
# shellcheck disable=SC2329
gone() {
  local pid state=0
  [ -s "$dir/$1.pid" ] && [ -e "$dir/$1.alive" ] || return 1
  pid="$(cat "$dir/$1.pid")"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  running "$pid" || state=$?
  [ "$state" -eq 1 ]
}
# Ends each named helper by its exact pid and forgets it, so a failed case cannot leave one running.
forget() { # NAME...
  local name pid
  for name in "$@"; do
    if [ -s "$dir/$name.pid" ]; then
      pid="$(cat "$dir/$name.pid")"
      case "$pid" in
        ''|*[!0-9]*) ;;
        # A child of this script is reaped here so that its death is not reported on stderr.
        *) if kill -KILL "$pid" 2>/dev/null; then { wait "$pid"; } 2>/dev/null || true; fi ;;
      esac
    fi
    rm -f "$dir/$name.pid" "$dir/$name.alive"
  done
}
# The linked fakes themselves. The copies of the helper and the runner sit in a directory with spaces, and a
# check that writes to a link can then only harm the copy.
copy="$dir/a checkout/scripts"
own="$dir/own fakes"
mkdir -p "$copy" "$own"
copy="$(cd "$copy" && pwd)"
cp scripts/test-linked-fakes.bash scripts/test-fake-runner "$copy/"
chmod 755 "$copy/test-fake-runner"
# shellcheck disable=SC2016  # the text is for the fake to expand
printf '%s\n' '#!/bin/bash' 'printf "<%s>" "$0" "$@"; IFS= read -r line; echo " stdin=$line"; exit 7' > "$own/echoes"
# It ends by itself if it cannot write its file, so the wait for that file ends too, and after about five minutes.
# shellcheck disable=SC2016
printf '%s\n' '#!/bin/bash' ': > "$1" || exit; for ((i = 0; i < 3000; i++)); do /bin/sleep 0.1; done' > "$own/waits"
printf '%s\n' '#!/bin/sh' 'echo from-sh' > "$own/sh-fake"
printf '%s\n' '#!/bin/bash -e' 'false; echo unreachable' > "$own/options-fake"
# shellcheck source=/dev/null
link_in_copy() { ( . "$copy/test-linked-fakes.bash" && link_fakes "$@" ); }
# shellcheck disable=SC2329  # these are invoked through check
linked() { local f; for f in "$@"; do [ -L "$f" ] && [ "$(readlink "$f")" = "$PWD/scripts/test-fake-runner" ] || return 1; done; }
# shellcheck disable=SC2329
linked_to_copy() { [ -L "$1" ] && [ "$(readlink "$1")" = "$copy/test-fake-runner" ]; }
# shellcheck disable=SC2329
plain_executable() { [ -f "$1" ] && [ ! -L "$1" ] && [ -x "$1" ] && [ ! -e "$1.body" ]; }
# shellcheck disable=SC2329
write_to() { { echo 'echo overwritten' > "$1"; } 2>/dev/null; }
chmod +x "$own/echoes"
link_in_copy "$own"/*
check "a linked fake is a symlink to the runner" linked_to_copy "$own/echoes"
check "its text is beside it, not executable" test -f "$own/echoes.body" -a ! -x "$own/echoes.body"
check "a sh script is left as a plain executable" plain_executable "$own/sh-fake"
check "a script whose first line has options is left as a plain executable" plain_executable "$own/options-fake"
link_in_copy "$own"/*
check "linking a directory again leaves its links and bodies alone" test ! -e "$own/echoes.body.body" -a ! -x "$own/echoes.body"
check "a missing file is an error" not link_in_copy "$own/no-such-fake" 2>/dev/null
code=0
out="$(echo "one line" | "$own/echoes" "a b" "" c)" || code=$?
check "a linked fake gets its \$0, arguments and stdin" test "$out" = "<$own/echoes><a b><><c> stdin=one line"
check "a linked fake's exit status is its own" code_is 7
code=0
mkdir "$dir/decoys"
echo 'echo wrong text' > "$dir/decoys/echoes.body"
out="$(cd "$own" && echo x | PATH="$dir/decoys:$PATH" bash echoes)" || code=$?
check "a linked fake run by bare name finds its own text, not one on PATH" test "$out" = "<echoes> stdin=x"
"$own/waits" "$own/started" &
echo $! > "$dir/waits.pid"
until [ -e "$own/started" ] || ! kill -0 "$(cat "$dir/waits.pid")" 2>/dev/null; do sleep 0.05; done
out="$(ps -ww -o args= -p "$(cat "$dir/waits.pid")")" || out=""
check "ps shows a linked fake under its own name" test "$out" = "/bin/bash $own/waits $own/started"
forget waits
check "writing to a linked fake fails" not write_to "$own/echoes"
check "the failed write leaves the runner as it was" cmp -s scripts/test-fake-runner "$copy/test-fake-runner"
rm -f "$own/echoes"
printf '%s\n' '#!/bin/bash' 'echo second text' > "$own/echoes"
link_in_copy "$own/echoes"
check "a fake written again is a link again" linked_to_copy "$own/echoes"
check "a fake written again runs its new text" test "$("$own/echoes")" = "second text"

# record NAME PID, from a fake: the pid is written after the liveness mark, so a reader that sees the
# pid file also sees whether the helper was alive.
cat > "$fakes/record" <<'STUB'
#!/bin/bash
if kill -0 "$2" 2>/dev/null; then echo alive > "$FAKE_DIR/$1.alive"; fi
echo "$2" > "$FAKE_DIR/$1.pid"
STUB
link_fakes "$fakes/record"

# Swift Testing output, then silence, with a grandchild. It ends in `exec sleep`, so the pid it records for
# itself is the process that sleeps.
cat > "$fakes/hang" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
sleep 300 &
"$FAKE_DIR/fakes/record" grandchild $!
echo "◇ Test run started."
echo "◇ Suite Stuck started."
echo "◇ Test a() started."
echo "✔ Test a() passed after 0.001 seconds."
echo "◇ Test b() started."
echo "◇ Test c(_:) started."
echo "✔ Test c(_:) with 2 test cases passed after 0.002 seconds."
exec sleep 300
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
# Silent, then the marker: after FAKE_SILENCE seconds, or once FAKE_HOLD's file exists (at most 60 s, so a
# guard that never fires ends with status 0 instead of hanging this test).
cat > "$fakes/slow-build" <<'STUB'
#!/bin/bash
if [ -n "${FAKE_HOLD:-}" ]; then
  n=0
  until [ -e "$FAKE_HOLD" ] || [ $((n += 1)) -gt 600 ]; do /bin/sleep 0.1; done
else
  sleep "$FAKE_SILENCE"
fi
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
link_fakes "$fakes"/*
check "the fakes of this suite are links to the one runner" linked "$fakes"/{record,hang,talk,exit3,slow-build,steady,plain-hang}

run 5 -- "$fakes/talk"
check "a passing command exits 0" code_is 0
check "its stdout is relayed" out_has "to stdout"
check "its stderr is relayed to stdout" out_has "to stderr"
check "the guard prints nothing of its own" err_empty
check "the guard prints no FAIL line" err_lacks "FAIL"

run 5 -- "$fakes/exit3"
check "a failing command's status passes through" code_is 3
check "a failing command's output is relayed" out_has "about to fail"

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

FAKE_SILENCE=3 run 1 --after "Test run started" -- "$fakes/slow-build"
check "silence before the marker is not a hang" code_is 0
check "the marker was relayed" out_has "Test run started."
# The command is held until the test has seen the guard report, so how long the guard's ticks take
# decides nothing: the command cannot end before the guard has counted its silence.
rm -f "$dir/release"
BELLHOP_TEST_HANG_SECONDS=1 FAKE_DIR="$dir" FAKE_HOLD="$dir/release" "$GUARD" -- "$fakes/slow-build" >"$dir/out" 2>"$dir/err" </dev/null &
held_pid=$!
until grep -q 'FAIL: no output' "$dir/err" 2>/dev/null || ! kill -0 "$held_pid" 2>/dev/null; do sleep 0.1; done
: > "$dir/release"
code=0
wait "$held_pid" || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
check "without --after the same silence is a hang" code_is 124
check "without --after the hang is reported" err_has "FAIL: no output for 1 s"

run 3 -- "$fakes/steady"
check "steady output for longer than the limit is not a hang" code_is 0
check "steady output is relayed to the end" out_has "progress 20"

# No Swift Testing lines: the last 20 lines are the report. 5 s, because on a busy Mac the fake can take over a
# second to print, and a 1 s limit could leave the report empty.
run 5 -- "$fakes/plain-hang"
check "a hang without Swift Testing lines exits 124" code_is 124
check "the last line is in the report" err_has "fakeline-25"
check "the twentieth line from the end is in the report" err_has "fakeline-06"
check "older lines are not in the report" err_lacks "fakeline-05"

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

# Wiring: scripts/test.sh runs swift through the guard, and every script stage too.
mkdir -p "$fakes/bin"
cat > "$fakes/bin/swift" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" swift $$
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
link_fakes "$fakes/bin/swift"
code=0
PATH="$fakes/bin:$PATH" FAKE_DIR="$dir" BELLHOP_TEST_HANG_SECONDS=1 "$TEST_SH" unit >"$dir/out" 2>"$dir/err" </dev/null || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
# test.sh records the stage as failed and exits 1; the guard's 124 shows in the stage's note.
check "test.sh fails a run whose swift test hangs" code_is 1
check "test.sh says the guard stopped swift test" out_has "swift test pass A exited 124"
check "test.sh names the test that did not finish" out_has "wiredThrough()"
check "test.sh leaves no swift process behind" gone swift
check "test.sh gives swift test an event file" grep -q -- '--event-stream-output-path .* --event-stream-version 0' "$dir/swift.args"
# Every script stage in test.sh goes through the one guarded_stage helper, which runs the guard.
# shellcheck disable=SC2016  # the $stages in each pattern is text in test.sh, not an expansion
stage_lines="$(grep -cF '"$stages/' "$TEST_SH" || true)"
# shellcheck disable=SC2016
guarded_lines="$(grep -cE '^ *stage "[a-z-]+" guarded_stage .*"\$stages/' "$TEST_SH" || true)"
check "test.sh has a stage line for every stage script" test "$stage_lines" -ge 14
check "test.sh runs every script stage through the guard" test "$stage_lines" -eq "$guarded_lines"
check "the guarded stage helper runs the guard" grep -qE '^guarded_stage\(\) \{ guarded /dev/null -- ' "$TEST_SH"
check "the guarded helper starts scripts/hang-guard.sh" grep -qF 'scripts/hang-guard.sh "$@"' "$TEST_SH"
# shellcheck disable=SC2016
check "test.sh runs test-hook.sh through the guard" grep -qE 'stage "hook" guarded_stage bash "\$stages/test-hook.sh"' "$TEST_SH"
# shellcheck disable=SC2016
check "test.sh runs test-task-hook.py through the guard" grep -qF 'guarded_stage python3 -I "$stages/test-task-hook.py"' "$TEST_SH"
# shellcheck disable=SC2016
check "test.sh runs this test in the full run" grep -qE 'stage "hang-guard" guarded_stage bash "\$stages/test-hang-guard.sh"' "$TEST_SH"

# A signal to the guard stops the group too. INT-GROUP signals the guard's own group, as Ctrl-C would. A
# shell started in the background ignores SIGINT even with job control, so the INT cases are skipped there.
if [ "$(bash -c 'kill -INT $$; echo ignored' 2>/dev/null)" = ignored ]; then
  sigint_ignored=1
  echo "SKIP SIGINT and SIGINT-GROUP cases: SIGINT is ignored in this environment"
else
  sigint_ignored=0
fi
# shellcheck disable=SC2329  # reached through the loops below
skip_int() { # SIGNAL NAME: true, after saying so, when SIGINT cannot be delivered
  [ "$sigint_ignored" -eq 1 ] && [ "$1" = INT ] || return 1
  echo "SKIP $2"
}
for spec in TERM HUP INT INT-GROUP; do
  sig="${spec%%-*}"
  ! skip_int "$sig" "SIG$spec stops the guard" || continue
  forget fake grandchild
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

# swift test holds console output back when stdout is a pipe, so the event file is the live signal. The fake
# does the same, and with FAKE_ESCAPE starts a child in its own session, as swiftpm-testing-helper does.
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
if os.environ.get("FAKE_ESCAPE"):
    # The first event is not written until the child has recorded itself, or has died trying: the
    # guard counts silence from that event.
    ready_read, ready_write = os.pipe()
    if os.fork() == 0:
        os.close(ready_read)
        os.setsid()
        with open(os.environ["FAKE_DIR"] + "/escaped.alive", "w") as alive_file:
            alive_file.write("alive")
        with open(os.environ["FAKE_DIR"] + "/escaped.pid", "w") as pid_file:
            pid_file.write(str(os.getpid()))
        os.write(ready_write, b"1")
        time.sleep(300)
        sys.exit(0)
    os.close(ready_write)
    os.read(ready_read, 1)
    os.close(ready_read)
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

# A report that cannot be built must not decide the exit status or leave the command running.
cat > "$fakes/garbled" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
sleep 300 &
"$FAKE_DIR/fakes/record" grandchild $!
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
exec sleep 300
STUB
link_fakes "$fakes/garbled"

: > "$dir/events.jsonl"
forget fake grandchild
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

mkdir -p "$fakes/pybin"
cat > "$fakes/pybin/python3" <<'STUB'
#!/bin/bash
if kill -0 "$(cat "$FAKE_DIR/fake.pid")" 2>/dev/null; then echo alive > "$FAKE_DIR/py.state"; else echo gone > "$FAKE_DIR/py.state"; fi
echo "python3 broke" >&2
exit 1
STUB
link_fakes "$fakes/pybin/python3"
: > "$dir/events.jsonl"
forget fake grandchild
rm -f "$dir/py.state"
PATH="$fakes/pybin:$PATH" FAKE_EVENTS="$dir/events.jsonl" run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/garbled"
check "a failing report reader still ends in 124" code_is 124
check "a failing report reader leaves no command" gone fake
check "a failing report reader leaves no grandchild" gone grandchild
check "the command is stopped before the report runs" grep -qx gone "$dir/py.state"
check "a failing report still says it was a hang" err_has "FAIL: no output for 2 s"

cat > "$fakes/many-issues" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
{
  echo '{"kind":"event","payload":{"kind":"runStarted","messages":[{"symbol":"default","text":"Test run started."}]},"version":0}'
  for i in $(seq 30); do
    echo '{"kind":"event","payload":{"kind":"issueRecorded","issue":{"isKnown":false},"messages":[{"symbol":"fail","text":"issue-number-'"$i"'-end"}]},"version":0}'
  done
} >> "$FAKE_EVENTS"
exec sleep 300
STUB
link_fakes "$fakes/many-issues"
: > "$dir/events.jsonl"
FAKE_EVENTS="$dir/events.jsonl" run 2 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/many-issues"
check "a run with many issues still ends in 124" code_is 124
check "the 20th issue is printed" err_has "issue-number-20-end"
check "the 21st issue is not printed" err_lacks "issue-number-21-end"
check "the report says how many were left out" err_has "and 10 more"

# The command gets its own short TMPDIR. However the guard ends, it stops the run's processes that name that
# directory on their command line (nothing else ties a detached helper to the run), then removes the
# directory. A process whose live parent is outside the run is left alone.
cat > "$fakes/detach" <<'STUB'
#!/bin/bash
echo "$TMPDIR" > "$FAKE_DIR/tmpdir"
# A subshell that ends at once and a group of its own: the helper is reparented to launchd and is
# neither a descendant nor in the command's group, as the helpers the tests start are. Its command
# line names the path through $0.
(
  set -m
  sh -c 'while :; do sleep 1; done' "$TMPDIR/marker" >/dev/null 2>&1 &
  "$FAKE_DIR/fakes/record" detached $!
)
if [ -n "${FAKE_HANG:-}" ]; then
  echo "detached"
  "$FAKE_DIR/fakes/record" fake $$
  exec sleep 300
fi
exit "${FAKE_EXIT:-0}"
STUB
link_fakes "$fakes/detach"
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

forget detached fake
rm -f "$dir/tmpdir"
run 5 -- "$fakes/detach"
check "a detached helper: a passing command exits 0" code_is 0
check "a detached helper is gone after a normal end" gone detached
check "the run directory is removed after a normal end" run_dir_gone
forget detached fake
rm -f "$dir/tmpdir"
FAKE_EXIT=3 run 5 -- "$fakes/detach"
check "a detached helper: a failing command's status passes through" code_is 3
check "a detached helper is gone after a failing end" gone detached
check "the run directory is removed after a failing end" run_dir_gone

forget detached fake
rm -f "$dir/tmpdir"
FAKE_HANG=1 run 1 -- "$fakes/detach"
check "a hang with a detached helper exits 124" code_is 124
check "a detached helper is gone after a hang" gone detached
check "the run directory is removed after a hang" run_dir_gone

for sig in TERM HUP INT; do
  ! skip_int "$sig" "SIG$sig with a detached helper" || continue
  forget detached fake
  rm -f "$dir/tmpdir"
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

forget detached fake
rm -f "$dir/tmpdir"
run 5 -- "$fakes/detach"
check "the command's TMPDIR is under /tmp/bellhop-run." run_dir_is_ours
check "the command's TMPDIR is short enough for a Unix socket path" run_dir_is_short
check "the command's TMPDIR is not the caller's" run_dir_is_not_callers

check "a process outside the run is not stopped" kill -0 "$(cat "$dir/bystander.pid")"
kill "$(cat "$dir/bystander.pid")" 2>/dev/null || true

# The helper checks themselves: a helper that was never recorded, or recorded with an empty or
# invalid pid, is not "gone", and a live one is not either.
forget never probe
check "a helper that was never recorded is not gone" not gone never
: > "$dir/never.pid"
echo alive > "$dir/never.alive"
check "an empty pid file is not gone" not gone never
echo notapid > "$dir/never.pid"
check "a pid file that is not a number is not gone" not gone never
forget never
sleep 300 >/dev/null 2>&1 &
probe_pid=$!
FAKE_DIR="$dir" "$fakes/record" probe "$probe_pid"
check "a live recorded helper is not gone" not gone probe
kill -KILL "$probe_pid"
wait "$probe_pid" 2>/dev/null || true
check "a recorded helper that has ended is gone" gone probe
forget probe

mkdir -p "$fakes/psfail"
cat > "$fakes/psfail/ps" <<'STUB'
#!/bin/bash
exit 1
STUB
link_fakes "$fakes/psfail/ps"
# shellcheck disable=SC2329  # invoked through check
with_failing_ps() {
  local saved="$PATH" status=0
  PATH="$fakes/psfail:$PATH"
  "$@" || status=$?
  PATH="$saved"
  return "$status"
}
# shellcheck disable=SC2329
running_status_is() { local status=0; with_failing_ps running "$1" || status=$?; [ "$status" -eq "$2" ]; }
sleep 300 >/dev/null 2>&1 &
probe_pid=$!
FAKE_DIR="$dir" "$fakes/record" probe "$probe_pid"
check "a live process is not gone when ps fails" not with_failing_ps gone probe
check "a live process is unknown, not gone, when ps fails" running_status_is "$probe_pid" 2
kill -KILL "$probe_pid"
wait "$probe_pid" 2>/dev/null || true
check "a process that has ended is gone even when ps fails" with_failing_ps gone probe
forget probe

# Cleanup stays inside the run: a process naming the run directory with a live parent outside it, and one
# naming a lookalike path, must survive. An orphan naming it must not.
cat > "$fakes/bystand" <<'STUB'
#!/bin/bash
echo "$TMPDIR" > "$FAKE_DIR/tmpdir"
until [ -e "$FAKE_DIR/go" ]; do /bin/sleep 0.1; done
STUB
link_fakes "$fakes/bystand"
forget live lookalike orphan
rm -f "$dir/tmpdir" "$dir/go"
code=0
set -m
BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/bystand" >"$dir/out" 2>"$dir/err" </dev/null &
guard_pid=$!
set +m
until [ -s "$dir/tmpdir" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
run_dir_path="$(cat "$dir/tmpdir")"
run_dir_path="${run_dir_path%/}"
# The parent of this one is this script: alive, and outside the run.
sh -c 'while :; do /bin/sleep 1; done' "$run_dir_path/live-bystander" >/dev/null 2>&1 </dev/null &
FAKE_DIR="$dir" "$fakes/record" live $!
# The parents of these two end at once, so both are orphans.
( sh -c 'while :; do /bin/sleep 1; done' "${run_dir_path}X/lookalike" >/dev/null 2>&1 </dev/null &
  FAKE_DIR="$dir" "$fakes/record" lookalike $! )
( sh -c 'while :; do /bin/sleep 1; done' "$run_dir_path/orphan" >/dev/null 2>&1 </dev/null &
  FAKE_DIR="$dir" "$fakes/record" orphan $! )
: > "$dir/go"
wait "$guard_pid" || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
check "the guard ends with the command's status" code_is 0
check "an orphan that names the run directory is stopped" gone orphan
check "a process that names the run directory and has a live parent outside the run survives" alive live
check "an orphan that names a lookalike path survives" alive lookalike
forget live lookalike orphan

# A failing ps costs the descendant list and nothing else: the group is still stopped and the
# exit status stays 124 or the signal's.
forget fake grandchild
PATH="$fakes/psfail:$PATH" run 2 --after "Test run started" -- "$fakes/hang"
check "a hang with a failing ps exits 124" code_is 124
check "a hang with a failing ps still says how long it was silent" err_has "FAIL: no output for 2 s"
check "a hang with a failing ps stops the command" gone fake
check "a hang with a failing ps stops its grandchild" gone grandchild
forget fake grandchild
for sig in TERM HUP INT; do
  ! skip_int "$sig" "SIG$sig with a failing ps" || continue
  forget fake grandchild
  code=0
  set -m
  PATH="$fakes/psfail:$PATH" BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/hang" >"$dir/out" 2>"$dir/err" </dev/null &
  guard_pid=$!
  set +m
  until [ -s "$dir/grandchild.pid" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
  kill "-$sig" "$guard_pid" 2>/dev/null || true
  wait "$guard_pid" || code=$?
  out="$(cat "$dir/out")"
  err="$(cat "$dir/err")"
  case "$sig" in TERM) want=143 ;; HUP) want=129 ;; INT) want=130 ;; esac
  check "SIG$sig with a failing ps exits $want" code_is "$want"
  check "SIG$sig with a failing ps stops the command" gone fake
  check "SIG$sig with a failing ps stops its grandchild" gone grandchild
done
forget fake grandchild

# A signal between the launch and the guard noting the command's group is still acted on. A copy of the
# guard signals itself just before that note.
# shellcheck disable=SC2016  # the inserted text is for the copy to expand
insert_before() { # LINE TEXT OUTFILE
  local line
  while IFS= read -r line; do
    if [ "$line" = "$1" ]; then printf '%s\n' "$2"; fi
    printf '%s\n' "$line"
  done <"$GUARD" >"$3"
  chmod +x "$3"
}
# shellcheck disable=SC2016
insert_before 'leader=$!' 'echo "$!" > "$FAKE_DIR/leader.pid"; kill -0 -- "-$!" && echo alive > "$FAKE_DIR/leader.alive"; kill -TERM $$' "$dir/guard-early-signal.sh"
check "the early-signal copy of the guard differs from the guard" not cmp -s "$GUARD" "$dir/guard-early-signal.sh"
forget fake grandchild leader
code=0
BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$dir/guard-early-signal.sh" -- "$fakes/hang" >"$dir/out" 2>"$dir/err" </dev/null || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
check "a signal before the group is noted exits 143" code_is 143
check "a signal before the group is noted still stops the command's group" gone leader
forget fake grandchild leader

# A shutting-down command may start a helper (from its TERM handler, in its own session) after the first
# list of descendants. The guard stops that one too. The guard counts silence from the fake's "ready".
cat > "$fakes/forker" <<'STUB'
#!/usr/bin/env python3
import os
import signal
import subprocess
import time

fake_dir = os.environ["FAKE_DIR"]
started = []


def record(name, pid):
    with open(fake_dir + "/" + name + ".alive", "w") as alive_file:
        alive_file.write("alive")
    with open(fake_dir + "/" + name + ".pid", "w") as pid_file:
        pid_file.write(str(pid))


def on_term(signum, frame):
    if not started:
        helper = subprocess.Popen(["/bin/sleep", "300"], start_new_session=True)
        started.append(helper)
        record("helper", helper.pid)


record("fake", os.getpid())
signal.signal(signal.SIGTERM, on_term)
print("ready", flush=True)
while True:
    time.sleep(0.1)
STUB
chmod +x "$fakes/forker"
forget fake helper
run 1 --after ready -- "$fakes/forker"
check "a hang whose command starts a helper while stopping exits 124" code_is 124
check "the command is gone" gone fake
check "a helper started during the stop is gone" gone helper
forget fake helper

# A command that ends during the last tick has not hung: the guard's fifth sleep waits until it is reaped
# (then fails under FAKE_SLEEP_FAIL). A failed group lookup fails a check instead of waiting.
mkdir -p "$fakes/sleepbin"
cat > "$fakes/sleepbin/sleep" <<'STUB'
#!/bin/bash
n=0
[ ! -s "$FAKE_DIR/sleeps" ] || n="$(cat "$FAKE_DIR/sleeps")"
n=$((n + 1))
echo "$n" > "$FAKE_DIR/sleeps"
if [ "$n" -eq 5 ]; then
  : > "$FAKE_DIR/go"
  until [ -s "$FAKE_DIR/pgid" ]; do /bin/sleep 0.05; done
  case "$(cat "$FAKE_DIR/pgid")" in
    ''|*[!0-9]*) ;;
    *) while kill -0 -- "-$(cat "$FAKE_DIR/pgid")" 2>/dev/null; do /bin/sleep 0.05; done ;;
  esac
  [ -z "${FAKE_SLEEP_FAIL:-}" ] || exit 1
fi
exec /bin/sleep "$@"
STUB
cat > "$fakes/finish-late" <<'STUB'
#!/bin/bash
pgid="$(ps -o pgid= -p $$ | tr -d ' ')" || pgid=""
echo "${pgid:-lookup-failed}" > "$FAKE_DIR/pgid"
until [ -e "$FAKE_DIR/go" ]; do /bin/sleep 0.05; done
exit "${FAKE_EXIT:-0}"
STUB
link_fakes "$fakes/sleepbin/sleep" "$fakes/finish-late"
# shellcheck disable=SC2329  # invoked through check
found_its_group() { case "$(cat "$dir/pgid" 2>/dev/null)" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
rm -f "$dir/sleeps" "$dir/go" "$dir/pgid"
PATH="$fakes/sleepbin:$PATH" run 1 -- "$fakes/finish-late"
check "the fifth tick was the one the command ended in" test "$(cat "$dir/sleeps")" -eq 5
check "the command found its process group" found_its_group
check "a command that ends in the last tick exits with its own status" code_is 0
check "a command that ends in the last tick is not called a hang" err_lacks "FAIL"

rm -f "$dir/sleeps" "$dir/go" "$dir/pgid"
PATH="$fakes/sleepbin:$fakes/psfail:$PATH" run 1 -- "$fakes/finish-late"
check "a failed group lookup is a failed check" not found_its_group
check "a failed group lookup still ends the run" test -s "$dir/sleeps"

# A run-started or test-started record in the event file arms the guard when the console has no
# marker text, whatever the JSON spacing. Events with neither leave it unarmed.
cat > "$fakes/structured" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
{
  echo '{"kind":"test","payload":{"id":"M.S/b()/F.swift:1:1","kind":"function","name":"b()"},"version":0}'
  case "${FAKE_RECORDS:-compact}" in
    compact) echo '{"kind":"event","payload":{"kind":"runStarted"},"version":0}'
             echo '{"kind":"event","payload":{"kind":"testStarted","testID":"M.S/b()/F.swift:1:1"},"version":0}' ;;
    spaced)  echo '{ "kind" : "event", "payload" : { "kind" : "runStarted" }, "version" : 0 }'
             echo '{ "kind" : "event", "payload" : { "kind" : "testStarted", "testID" : "M.S/b()/F.swift:1:1" }, "version" : 0 }' ;;
    started-only) echo '{ "kind" : "event", "payload" : { "kind" : "testStarted", "testID" : "M.S/b()/F.swift:1:1" }, "version" : 0 }' ;;
    none) ;;
  esac
} >> "$FAKE_EVENTS"
# Bounded so a guard that never fires ends the run with status 0.
exec /bin/sleep "${FAKE_SILENCE:-15}"
STUB
link_fakes "$fakes/structured"
for records in compact spaced started-only; do
  : > "$dir/events.jsonl"
  forget fake
  FAKE_RECORDS="$records" FAKE_EVENTS="$dir/events.jsonl" run 1 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/structured"
  check "$records event records arm the guard" code_is 124
  check "the armed guard names the unfinished test ($records)" err_has "Test b()"
done
forget fake
: > "$dir/events.jsonl"
FAKE_RECORDS=none FAKE_SILENCE=3 FAKE_EVENTS="$dir/events.jsonl" run 1 --after "Test run started" --events "$dir/events.jsonl" -- "$fakes/structured"
check "events without a run-started or test-started record leave the guard unarmed" code_is 0
forget fake

# A failure inside the guard stops the command and everything it started before the guard ends,
# so a reader of the guard's output (test.sh's tee on a fifo) is never left waiting.
cat > "$fakes/quiet" <<'STUB'
#!/bin/bash
echo "$TMPDIR" > "$FAKE_DIR/tmpdir"
"$FAKE_DIR/fakes/record" fake $$
/bin/sleep 300 &
"$FAKE_DIR/fakes/record" grandchild $!
exec /bin/sleep 300
STUB
link_fakes "$fakes/quiet"
mkdir -p "$fakes/sleepfail"
cat > "$fakes/sleepfail/sleep" <<'STUB'
#!/bin/bash
n=0
[ ! -s "$FAKE_DIR/failsleeps" ] || n="$(cat "$FAKE_DIR/failsleeps")"
n=$((n + 1))
echo "$n" > "$FAKE_DIR/failsleeps"
if [ "$n" -eq 3 ]; then
  # The command is up before the sleep fails, so that there is something to stop.
  until [ -s "$FAKE_DIR/grandchild.pid" ] || ! kill -0 "$PPID" 2>/dev/null; do /bin/sleep 0.05; done
  exit 1
fi
exec /bin/sleep "$@"
STUB
link_fakes "$fakes/sleepfail/sleep"
# shellcheck disable=SC2329  # invoked through check
reader_ended() { [ "$reader_state" = ended ]; }
forget fake grandchild
rm -f "$dir/failsleeps" "$dir/tmpdir" "$dir/reader.fifo"
mkfifo "$dir/reader.fifo"
tee "$dir/reader.out" <"$dir/reader.fifo" >/dev/null &
reader=$!
code=0
PATH="$fakes/sleepfail:$PATH" BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/quiet" >"$dir/reader.fifo" 2>"$dir/err" </dev/null || code=$?
out="$(cat "$dir/out" 2>/dev/null || true)"
err="$(cat "$dir/err")"
# The reader ends once every writer has closed the fifo. It is waited for only when the command and
# its grandchild are gone, so that a guard that left them running fails the check instead of hanging.
reader_state=left-open
if gone fake && gone grandchild; then
  wait "$reader" && reader_state=ended
else
  kill "$reader" 2>/dev/null || true
  wait "$reader" 2>/dev/null || true
fi
check "a sleep that fails inside the guard makes it exit non-zero" not code_is 0
check "the guard did not fail by its sleep alone" test "$(cat "$dir/failsleeps")" -ge 3
check "a sleep that fails inside the guard stops the command" gone fake
check "a sleep that fails inside the guard stops its grandchild" gone grandchild
check "a sleep that fails inside the guard leaves the output reader to end" reader_ended
check "a sleep that fails inside the guard removes the run directory" run_dir_gone
forget fake grandchild

# A diagnostic that cannot be written does not stop the stop: with stderr closed the hang message
# fails, and the command is still stopped and the status is still 124.
rm -f "$dir/tmpdir"
code=0
BELLHOP_TEST_HANG_SECONDS=1 FAKE_DIR="$dir" "$GUARD" -- "$fakes/quiet" >"$dir/out" 2>&- </dev/null || code=$?
check "a hang whose diagnostics cannot be written exits 124" code_is 124
check "a hang whose diagnostics cannot be written stops the command" gone fake
check "a hang whose diagnostics cannot be written stops its grandchild" gone grandchild
check "a hang whose diagnostics cannot be written removes the run directory" run_dir_gone
forget fake grandchild

# An error output that takes a redirect and fails every write: bash 3.2 keeps what it could not write, and a
# message that reached a list of pids named processes. The limit is 3 and the command prints 4099999, so a word of
# the guard's messages or of its report shows up as a target. The recorder sends only to words a test process can
# have as its pid (macOS restarts its pids at 100) and notes any other.
cat > "$dir/record-kill.bash" <<'STUB'
kill() {
  if [ "${1:-}" = -0 ]; then builtin kill "$@"; return; fi
  local sig=-TERM word
  local -a pids=()
  case "${1:-}" in -*) sig="$1"; shift ;; esac
  printf '%s\n' "$sig $*" >>"$FAKE_DIR/signals"
  for word in "$@"; do
    [ "$word" != -- ] || continue
    case "${word#-}" in ''|*[!0-9]*) : >"$FAKE_DIR/broad"; continue ;; esac
    [ "${word#-}" -ge 100 ] || { : >"$FAKE_DIR/broad"; continue; }
    pids+=("$word")
  done
  [ "${#pids[@]}" -eq 0 ] || builtin kill "$sig" -- "${pids[@]}"
}
STUB
# Ends by itself, so a guard whose signals are no longer sent fails these checks instead of hanging on them.
cat > "$fakes/brief" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
/bin/sleep 60 &
"$FAKE_DIR/fakes/record" grandchild $!
echo "armed 4099999"
exec /bin/sleep 60
STUB
link_fakes "$fakes/brief"
rm -f "$dir/tmpdir" "$dir/signals" "$dir/broad"
code=0
BASH_ENV="$dir/record-kill.bash" BELLHOP_TEST_HANG_SECONDS=3 FAKE_DIR="$dir" /bin/bash "$GUARD" --after armed -- "$fakes/brief" \
  >"$dir/out" 2</dev/null </dev/null || code=$?
check "a hang with an unwritable error output exits 124" code_is 124
check "a hang with an unwritable error output signals something" test -s "$dir/signals"
check "a hang with an unwritable error output signals only pids above 1" test ! -e "$dir/broad"
check "no word of the guard's messages or report is signalled" not grep -qwE '3|4099999' "$dir/signals"
check "a hang with an unwritable error output stops the command" gone fake
check "a hang with an unwritable error output stops its grandchild" gone grandchild
forget fake grandchild

# A builtin whose write fails keeps the words, and bash 3.2 hands them to a later capture of pids. Not every
# message of the sample can be provoked, so its source is read: it writes through say alone.
# shellcheck disable=SC2329  # invoked in a command substitution
sample_builtin_writes() {
  local body
  body="$(sed -n '/^sample_stacks() {/,/^}/p' "$GUARD" | grep -vE '^[[:space:]]*#')"
  case "$body" in *'say "'*) ;; *) echo "sample_stacks not found"; return ;; esac
  grep -E '(^|[^[:alnum:]_/.-])(echo|printf)([^[:alnum:]_]|$)' <<<"$body" || true
}
check "the sample writes no message with a builtin" test -z "$(sample_builtin_writes)"

# The two places a word becomes a target, run alone against a kill and a ps that only print.
# shellcheck disable=SC2329  # invoked in command substitutions
sent_for() { ( eval "$(sed -n '/^send() {/,/^}/p' "$GUARD")"; kill() { printf '%s' "$*"; }; send TERM "$@" ); }
# shellcheck disable=SC2329
found_under() {
  ( eval "$(sed -n '/^descendants() {/,/^}/p' "$GUARD")"; ps() { printf '%s\n' "1 0" "50 1" "60 50"; }; descendants "$1" | tr '\n' ' ' )
}
check "only whole numbers above 1 are signalled" test "$(sent_for 0 1 -1 -0 '' FAIL: 12x 007 42 -43)" = "-TERM -- 42 -43"
check "nothing is signalled when no word is a pid" test -z "$(sent_for 0 1 -1 FAIL: no output)"
check "0, 1 and words are never roots of the processes to stop" test -z "$(found_under '0 1 -1 FAIL: 1x')"
check "a pid's descendants are found" test "$(found_under 50)" = "60 "

# shellcheck disable=SC2329
picked_for() { # RUN_DIR
  ( eval "$(sed -n '/^run_pids() {/,/^}/p' "$GUARD")"
    ancestors() { :; }; descendants() { :; }
    ps() { printf '%s\n' "77 1 /usr/libexec/daemon" "88 1 tail -f /tmp/bellhop-run.abc123/log"; }
    # shellcheck disable=SC2034  # read by the function under test
    run_dir="$1"; run_pids | tr '\n' ' ' )
}
check "an orphan that names the run directory is swept" test "$(picked_for /tmp/bellhop-run.abc123)" = "88 "
check "an unset or wrong run directory sweeps nothing" \
  test -z "$(picked_for '')$(picked_for /)$(picked_for /tmp)$(picked_for /usr)"

# The same rule in the other script that signals a captured list: check-banned's own tests.
# shellcheck disable=SC2329  # the stubs are called by the function under test
stopped_jobs() {
  ( eval "$(sed -n '/^stop_checks() {/,/^}/p' scripts/test-check-banned.sh)"
    alive=1
    jobs() { [ "$1" != -p ] || printf '%s\n' 0 1 -1 passed 4099999; }
    kill() { if [ "$1" = -0 ]; then [ "$alive" = 1 ]; return; fi; printf '%s;' "$*"; alive=0; }
    stop_checks )
}
check "the check-banned tests' cleanup signals only whole numbers above 1" test "$(stopped_jobs)" = "-TERM -- -4099999;"

if [ "$(uname -s)" = Darwin ]; then
  # Signal 0 sends nothing and asks the kernel the same question.
  code=0
  kill -0 "$PPID" 2>/dev/null || code=$?
  check "the kernel refuses a signal that leaves this run" test "$code" -ne 0
fi
# Every test script, but the two that start sandboxes of their own and so cannot be run inside one.
for suite in scripts/test-*.sh; do
  case "$suite" in scripts/test-hook.sh|scripts/test-worktree.sh) continue ;; esac
  # shellcheck disable=SC2016  # the line looked for, unexpanded
  check "$suite runs where its signals cannot leave the run" grep -qx '\. "$(dirname "$0")/signal-box.bash"' "$suite"
done

rm -f "$dir/sleeps" "$dir/go" "$dir/pgid"
FAKE_EXIT=3 FAKE_SLEEP_FAIL=1 PATH="$fakes/sleepbin:$PATH" run 60 -- "$fakes/finish-late"
check "the failing sleep came after the command ended" test "$(cat "$dir/sleeps")" -eq 5
check "a command that ended before the guard failed keeps its status" code_is 3

# A command that ends and leaves processes in its group: the guard stops them (one ends on TERM, one
# needs KILL) and keeps the command's status and output.
cat > "$fakes/straggler" <<'STUB'
#!/bin/bash
echo "before the end"
sleep 300 >/dev/null 2>&1 &
"$FAKE_DIR/fakes/record" straggler $!
sh -c 'trap "" TERM; while :; do /bin/sleep 1; done' >/dev/null 2>&1 </dev/null &
"$FAKE_DIR/fakes/record" stubborn $!
echo "after the start"
exit "${FAKE_EXIT:-0}"
STUB
link_fakes "$fakes/straggler"
forget straggler stubborn
run 5 -- "$fakes/straggler"
check "a command that leaves helpers behind still exits 0" code_is 0
check "its output is relayed in full" out_has "after the start"
check "a helper it left behind is gone when the guard returns" gone straggler
check "a helper that ignores TERM is gone when the guard returns" gone stubborn
forget straggler stubborn
FAKE_EXIT=3 run 5 -- "$fakes/straggler"
check "a failing command that leaves helpers behind keeps its status" code_is 3
check "the helper it left behind is gone after a failing end" gone straggler
check "the helper that ignores TERM is gone after a failing end" gone stubborn
forget straggler stubborn

# On macOS a hang is sampled before the command is stopped. `sample` (BELLHOP_HANG_SAMPLE) and `uname`
# (PATH) are fakes, so no real process is sampled and the cases run anywhere.
mkdir -p "$fakes/darwin" "$fakes/linux"
cat > "$fakes/darwin/uname" <<'STUB'
#!/bin/bash
[ "${1:-}" = -s ] || exit 64
echo Darwin
STUB
cat > "$fakes/linux/uname" <<'STUB'
#!/bin/bash
[ "${1:-}" = -s ] || exit 64
echo Linux
STUB
cat > "$fakes/sample" <<'STUB'
#!/bin/bash
# The real syntax: sample PID DURATION [-file FILE]. Without -file the real tool also saves a copy of
# the report in a directory of its own choosing (/tmp), which this fake models as $FAKE_DIR/strays.
if ! [[ "${1:-}" =~ ^[0-9]+$ && "${2:-}" =~ ^[0-9]+$ ]] || { [ $# -ne 2 ] && { [ $# -ne 4 ] || [ "$3" != -file ] || [ -z "$4" ]; }; }; then
  echo "usage: sample pid duration [-file filename]" >&2; exit 64
fi
if [ $# -eq 4 ]; then report="$4"; else mkdir -p "$FAKE_DIR/strays"; report="$FAKE_DIR/strays/helper_sample.txt"; fi
echo "$*" > "$FAKE_DIR/sample.args"
if kill -0 "$1" 2>/dev/null; then echo alive > "$FAKE_DIR/sample.state"; else echo gone > "$FAKE_DIR/sample.state"; fi
case "${FAKE_SAMPLE:-ok}" in
  ok) echo "Sampling process $1 for $2 seconds"; { echo "Call graph:"; echo "    FAKE-STACK-LINE"; } > "$report" ;;
  fail) echo "sample: cannot examine process $1" >&2; exit 1 ;;
  many) for i in $(seq 2100); do echo "stack-line-$i-end"; done > "$report" ;;
  hang) "$FAKE_DIR/fakes/record" sampler $$; exec /bin/sleep 300 ;;
esac
STUB
# The process that runs the tests, as swiftpm-testing-helper is: a child of the command that has the
# program's name in its command line. The command here plays the swift driver.
cat > "$fakes/swiftpm-testing-helper" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" helper $$
while :; do /bin/sleep 1; done
STUB
cat > "$fakes/test-driver" <<'STUB'
#!/bin/bash
"$FAKE_DIR/fakes/record" fake $$
"$FAKE_DIR/fakes/swiftpm-testing-helper" &
until [ -s "$FAKE_DIR/helper.pid" ]; do /bin/sleep 0.05; done
echo "◇ Test run started."
echo "◇ Test b() started."
wait
STUB
link_fakes "$fakes/darwin/uname" "$fakes/linux/uname" "$fakes/sample" "$fakes/swiftpm-testing-helper" "$fakes/test-driver"
# shellcheck disable=SC2329  # invoked through check
in_order() { # TEXT... : each text appears in the guard's stderr, on a later line than the one before
  local last=0 text n
  for text in "$@"; do
    n="$(grep -nF -- "$text" <<<"$err" | head -n 1 | cut -d: -f1)" || n=""
    { [ -n "$n" ] && [ "$n" -gt "$last" ]; } || return 1
    last="$n"
  done
}
# shellcheck disable=SC2329
sample_args_are() { # SECONDS : the pid, the duration, then -file and the guard's own temporary file
  local pattern
  pattern="^$(cat "$dir/helper.pid") $1 -file .*/bellhop-hang-sample\.[A-Za-z0-9]+$"
  [[ "$(cat "$dir/sample.args" 2>/dev/null)" =~ $pattern ]]
}
# shellcheck disable=SC2329
no_strays() { [ -z "$(ls -A "$dir/strays" 2>/dev/null)" ]; }
# shellcheck disable=SC2329
sample_ran_before_stop() { [ "$(cat "$dir/sample.state" 2>/dev/null)" = alive ]; }
# shellcheck disable=SC2329
sample_not_taken() { [ ! -e "$dir/sample.args" ]; }
# shellcheck disable=SC2329
no_sample_files() { local f; for f in "$dir"/bellhop-hang-sample.*; do [ ! -e "$f" ] || return 1; done; }
reset_sample() { rm -rf "$dir/sample.args" "$dir/sample.state" "$dir/strays"; forget fake helper sampler; }

reset_sample
TMPDIR="$dir" PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a sampled hang still exits 124" code_is 124
check "a sampled hang still says how long it was silent" err_has "FAIL: no output for 2 s"
check "sample is given the test process's pid and 5 seconds" sample_args_are 5
check "the test process is still running when it is sampled" sample_ran_before_stop
check "the sample's output is in the log" err_has "FAKE-STACK-LINE"
check "the sample is between its markers, before the report" in_order \
  "--- sample of swiftpm-testing-helper (pid $(cat "$dir/helper.pid")), 5 s: begin ---" "FAKE-STACK-LINE" \
  "--- sample of swiftpm-testing-helper (pid $(cat "$dir/helper.pid")): end ---" "Started and not finished:"
check "the report still names the unfinished test" err_has "Test b()"
check "the command is gone after a sampled hang" gone fake
check "the test process is gone after a sampled hang" gone helper
check "a sampled hang prints no skip line" err_lacks "sample skipped"
check "the sample's temporary file is removed" no_sample_files
check "the sample leaves no copy of its report outside the run" no_strays

# The sample's own messages carry a pid and seconds, and they are written before the command is stopped.
reset_sample
rm -f "$dir/signals" "$dir/broad"
code=0
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" BASH_ENV="$dir/record-kill.bash" BELLHOP_TEST_HANG_SECONDS=3 \
  FAKE_DIR="$dir" /bin/bash "$GUARD" --after "Test run started" -- "$fakes/test-driver" >"$dir/out" 2</dev/null </dev/null || code=$?
check "a sampled hang with an unwritable error output exits 124" code_is 124
check "a sampled hang with an unwritable error output is sampled" sample_args_are 5
check "no word of the sample's messages is signalled" test ! -e "$dir/broad"

reset_sample
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" BELLHOP_HANG_SAMPLE_SECONDS=3 run 2 --after "Test run started" -- "$fakes/test-driver"
check "the sample duration can be set" sample_args_are 3
reset_sample
BELLHOP_HANG_SAMPLE_SECONDS=abc run 5 -- "$fakes/talk"
check "a non-numeric sample duration is a usage error" code_is 2
check "a sample duration usage error names the variable" err_has "BELLHOP_HANG_SAMPLE_SECONDS"
BELLHOP_HANG_SAMPLE_SECONDS=0 run 5 -- "$fakes/talk"
check "a zero sample duration is a usage error" code_is 2

reset_sample
FAKE_SAMPLE=fail PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a failing sample still exits 124" code_is 124
check "a failing sample is reported in one line" err_has "sample of swiftpm-testing-helper (pid $(cat "$dir/helper.pid")) failed (exit 1)"
check "a failing sample prints no sample markers" err_lacks "begin ---"
check "a failing sample still gives the unfinished-test report" err_has "Started and not finished:"
check "a failing sample still names the unfinished test" err_has "Test b()"
check "a failing sample still stops the command" gone fake
check "a failing sample still stops the test process" gone helper

reset_sample
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$dir/no-such-sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a missing sample still exits 124" code_is 124
check "a missing sample is reported" err_has "sample skipped: '$dir/no-such-sample' not found"
check "a missing sample still gives the unfinished-test report" err_has "Test b()"
check "a missing sample still stops the test process" gone helper

# With no test process under the command (the swift driver alone, or another stage), nothing is
# sampled: one line says so, and the report is unchanged.
reset_sample
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/hang"
check "a hang with no test process exits 124" code_is 124
check "a hang with no test process says so in one line" err_has "sample skipped: no swiftpm-testing-helper or xctest process under the command"
check "a hang with no test process takes no sample" sample_not_taken
check "a hang with no test process still names the unfinished suite" err_has "Suite Stuck"
forget fake grandchild
# A failing ps hides the process tree: the same one-line skip.
reset_sample
PATH="$fakes/psfail:$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a hang with a failing ps exits 124 without sampling" code_is 124
check "a hang with a failing ps takes no sample" sample_not_taken
check "a hang with a failing ps says the sample was skipped" err_has "sample skipped"
forget fake helper

reset_sample
PATH="$fakes/linux:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a hang off macOS exits 124" code_is 124
check "a hang off macOS takes no sample" sample_not_taken
check "a hang off macOS prints nothing about a sample" err_lacks "sample"
check "a hang off macOS still names the unfinished test" err_has "Test b()"
check "a hang off macOS still stops the test process" gone helper

reset_sample
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 5 -- "$fakes/talk"
check "a command that ends by itself is not sampled" sample_not_taken
check "a command that ends by itself exits 0" code_is 0
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 5 -- "$fakes/exit3"
check "a command that fails by itself is not sampled" sample_not_taken
reset_sample
code=0
set -m
PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" BELLHOP_TEST_HANG_SECONDS=60 FAKE_DIR="$dir" "$GUARD" -- "$fakes/test-driver" >"$dir/out" 2>"$dir/err" </dev/null &
guard_pid=$!
set +m
until [ -s "$dir/helper.pid" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
kill -TERM "$guard_pid" 2>/dev/null || true
wait "$guard_pid" || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
check "a signal stop exits 143" code_is 143
check "a signal stop takes no sample" sample_not_taken
check "a signal stop prints nothing about a sample" err_lacks "sample"
check "a signal stop stops the test process" gone helper
forget fake helper

reset_sample
FAKE_SAMPLE=many PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" run 2 --after "Test run started" -- "$fakes/test-driver"
check "a long sample still exits 124" code_is 124
check "the 2000th line of a long sample is printed" err_has "stack-line-2000-end"
check "the 2001st line of a long sample is not printed" err_lacks "stack-line-2001-end"
check "a long sample says how many lines were left out" err_has "and 100 more lines not shown"
check "a long sample still closes its markers" err_has "): end ---"
check "a long sample is followed by the report" in_order "): end ---" "Started and not finished:"

# A sample that does not finish is killed ten seconds after its duration, and the hang is still
# stopped and reported.
reset_sample
FAKE_SAMPLE=hang PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" BELLHOP_HANG_SAMPLE_SECONDS=1 run 2 --after "Test run started" -- "$fakes/test-driver"
check "a sample that does not finish still exits 124" code_is 124
check "a sample that does not finish is reported" err_has "stopped: no result within 11 s"
check "a sample that does not finish is killed" gone sampler
check "a sample that does not finish still gives the report" err_has "Test b()"
check "a sample that does not finish still stops the test process" gone helper
reset_sample

set -m
TMPDIR="$dir" PATH="$fakes/darwin:$PATH" BELLHOP_HANG_SAMPLE="$fakes/sample" FAKE_SAMPLE=hang BELLHOP_TEST_HANG_SECONDS=1 FAKE_DIR="$dir" \
  "$GUARD" --after "Test run started" -- "$fakes/test-driver" >"$dir/out" 2>"$dir/err" </dev/null &
guard_pid=$!
set +m
until [ -e "$dir/sampler.alive" ] || ! kill -0 "$guard_pid" 2>/dev/null; do sleep 0.1; done
code=0
kill -TERM "$guard_pid" 2>/dev/null || true
wait "$guard_pid" || code=$?
out="$(cat "$dir/out")"
err="$(cat "$dir/err")"
check "a signal during the sample exits 143" code_is 143
check "a signal during the sample stops the sample" gone sampler
check "a signal during the sample removes its temporary file" no_sample_files
check "a signal during the sample stops the test process" gone helper
reset_sample

# The guard built into the test bundle (Tests/TestOrphanGuard), in a plain C program, without the hang guard.
# `waiter` records itself and waits for ever; its parent is killed with SIGKILL, which no cleanup can catch.
cat >"$dir/waiter.c" <<'EOF'
#include <stdio.h>
#include <unistd.h>
int main(int argc, char **argv) {
    FILE *alive = argc > 1 ? fopen(argv[1], "w") : NULL;
    if (alive == NULL) return 2;
    fclose(alive);
    for (;;) pause();
}
EOF
guard_source=Tests/TestOrphanGuard
code=0
cc -Wall -Wextra -Werror -DORPHAN_POLL_MICROSECONDS=20000 -I "$guard_source/include" \
  "$guard_source/TestOrphanGuard.c" "$dir/waiter.c" -o "$dir/guarded-waiter" >"$dir/out" 2>"$dir/err" || code=$?
err="$(cat "$dir/err")"
check "the orphan guard compiles without warnings" code_is 0
cc "$dir/waiter.c" -o "$dir/plain-waiter" 2>/dev/null || true
cat >"$dir/orphan-parent" <<'EOF'
#!/usr/bin/env bash
"$1/$2-waiter" "$1/$2.alive" &
echo $! >"$1/$2.pid"
wait
EOF
# orphan NAME: starts NAME-waiter under a parent of its own and leaves the parent's pid in orphan_parent.
orphan() {
  bash "$dir/orphan-parent" "$dir" "$1" 2>>"$dir/err" &
  orphan_parent=$!
  until { [ -s "$dir/$1.pid" ] && [ -e "$dir/$1.alive" ]; } || ! kill -0 "$orphan_parent" 2>/dev/null; do sleep 0.02; done
}
end_orphan_parent() { kill -KILL "$orphan_parent" 2>/dev/null || true; { wait "$orphan_parent"; } 2>/dev/null || true; }
orphan guarded
sleep 0.2  # ten polls
check "a guarded test process runs on while its parent lives" alive guarded
end_orphan_parent
for _ in $(seq 250); do gone guarded && break; sleep 0.02; done
check "a guarded test process ends when its parent is killed" gone guarded
orphan plain
end_orphan_parent
sleep 0.2
check "without the guard the process outlives its parent" alive plain
forget guarded plain

# The same guard with a stand-in for getppid(), which shows its exit status: launchd reaps a real orphan. The
# parent is launchd after ORPHANED_AFTER calls, and the stand-in then says so on stdout; 0 is a parent that was
# gone before the guard loaded. Before that the parent changes once, as it does when a debugger attaches. The
# exit handler never returns, like one that needs a lock a stuck test holds.
cat >"$dir/status.c" <<'EOF'
#include "TestOrphanGuard.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static int calls;
pid_t stand_in_getppid(void) {
    int call = calls++, orphaned_after = atoi(getenv("ORPHANED_AFTER"));
    if (call == orphaned_after && write(STDOUT_FILENO, "orphaned\n", 9) != 9) abort();
    return call >= orphaned_after ? 1 : call < 2 ? 2 : 3;
}
static void never_returns(void) { for (;;) pause(); }
int main(int argc, char **argv) {
    (void)argv;
    if (argc > 1) return printf("watching=%d\n", testOrphanGuardIsWatching()) < 0;
    alarm(60);  // a guard that never fires must fail a check, not hang the suite
    atexit(never_returns);
    for (;;) pause();
}
EOF
code=0
cc -Wall -Wextra -Werror -DORPHAN_POLL_MICROSECONDS=1000 -Dgetppid=stand_in_getppid -I "$guard_source/include" \
  "$guard_source/TestOrphanGuard.c" "$dir/status.c" -o "$dir/other-program" >"$dir/out" 2>"$dir/err" || code=$?
err="$(cat "$dir/err")"
check "the orphan guard compiles with a stand-in for getppid" code_is 0
ln -s other-program "$dir/swiftpm-testing-helper"
# guard_run ORPHANED_AFTER PROGRAM ARGS...
guard_run() {
  local after="$1" program="$2"; shift 2
  code=0
  ORPHANED_AFTER="$after" "$dir/$program" "$@" >"$dir/out" 2>"$dir/err" || code=$?
  out="$(cat "$dir/out")"
  err="$(cat "$dir/err")"
}
stopped_by_guard() { [ "$code" -eq 1 ] && [ "$out" = orphaned ] && [ "$err" = "test process stopped: the process that started it has ended" ]; }
guard_run 5 swiftpm-testing-helper
check "a test process that loses its parent, but not one that changes it, fails and says why" stopped_by_guard
guard_run 0 swiftpm-testing-helper
check "a test process whose parent ended before the guard loaded fails and says why" stopped_by_guard
guard_run 5 other-program
check "a program that is not SwiftPM's helper is guarded too" stopped_by_guard
guard_run 0 other-program report
check "a program that launchd started is not guarded" test "$code $out" = "0 orphaned"$'\n'"watching=0"
mkfifo "$dir/full"
exec 7<>"$dir/full"  # a reader that never reads
python3 -I - "$dir/full" <<'EOF'
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_NONBLOCK)
for size in (4096, 1):
    try:
        while True:
            os.write(fd, b"x" * size)
    except BlockingIOError:
        pass
EOF
code=0
# perl opens the pipe and sets the limit: bash would report a program that cannot start into the full pipe, and
# wait there for ever.
# shellcheck disable=SC2016  # perl's variables
ORPHANED_AFTER=3 perl -e 'alarm 60; open(STDERR, ">", shift) or exit 9; { exec @ARGV } exit 9' \
  "$dir/full" "$dir/swiftpm-testing-helper" >/dev/null || code=$?
check "a full stderr pipe does not keep an orphan alive" code_is 1
exec 7>&-

[ "$fail" -eq 0 ] && echo "hang-guard tests passed"
exit "$fail"
