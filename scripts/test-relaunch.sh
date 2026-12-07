#!/usr/bin/env bash
# Tests scripts/relaunch.sh against fake pgrep, pkill and open. Never touches the real app.
set -euo pipefail
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/relaunch.sh"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-relaunch-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
fakes="$dir/fakes"
mkdir -p "$fakes"

# pgrep: requires -u (exit 2 otherwise) and logs its args. FAKE_MODE=exits_after_N dies after N
# polls; sigkill_only stays until pkill -KILL; launched is running only after the fake open
# succeeded, and with -f only if the pattern matches FAKE_PROC_CMD (the fake process's command line).
cat > "$fakes/pgrep" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/pgrep.log"
case " $* " in *" -u "*) ;; *) exit 2 ;; esac
if [ "${1:-}" = -u ]; then shift 2; fi
if [ "${1:-}" = -f ]; then
  [ -e "$FAKE_DIR/launched" ] && grep -Eq -- "$2" <<< "$FAKE_PROC_CMD"
  exit
fi
case "$FAKE_MODE" in
  exits_after_*)
    n=$(( $(cat "$FAKE_DIR/polls" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$FAKE_DIR/polls"
    [ "$n" -le "${FAKE_MODE#exits_after_}" ] ;;
  sigkill_only) [ ! -e "$FAKE_DIR/killed" ] ;;
  never_dies) exit 0 ;;
  *) exit 1 ;;
esac
STUB
cat > "$fakes/pkill" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/pkill.log"
case "$*" in *-KILL*) touch "$FAKE_DIR/killed" ;; esac
exit 0
STUB
cat > "$fakes/open" <<'STUB'
#!/bin/bash
n=$(( $(cat "$FAKE_DIR/opens" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_DIR/opens"
[ "$n" -gt "$FAKE_OPEN_FAILS" ] || { echo "fake open failed ($n)" >&2; exit 1; }
[ -n "${FAKE_NO_LAUNCH:-}" ] || touch "$FAKE_DIR/launched"
STUB
chmod +x "$fakes"/*

fail=0
out=""
code=0

# run NAME MODE OPEN_FAILS SUBCOMMAND... : fresh state, runs relaunch.sh with fakes.
run() {
  local mode="$1" fails="$2"; shift 2
  rm -f "$dir"/{polls,killed,launched,opens,pkill.log,pgrep.log}
  code=0
  out="$(PATH="$fakes:$PATH" FAKE_DIR="$dir" FAKE_MODE="$mode" FAKE_OPEN_FAILS="$fails" \
    FAKE_PROC_CMD="${FAKE_PROC_CMD:-/fake/Bellhop.app/Contents/MacOS/bellhop-fake}" BELLHOP_UID=4242 \
    BELLHOP_PROC=bellhop-fake BELLHOP_OPEN="$fakes/open" BELLHOP_POLL=0.01 \
    BELLHOP_STOP_POLLS=5 BELLHOP_KILL_POLLS=5 BELLHOP_START_POLLS=5 BELLHOP_OPEN_BACKOFF=0.01 \
    "$SCRIPT" "$@" 2>&1)" || code=$?
}

check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
opens() { cat "$dir/opens" 2>/dev/null || echo 0; }
polls() { cat "$dir/polls" 2>/dev/null || echo 0; }
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
logged_kill() { grep -q -- '-KILL' "$dir/pkill.log" 2>/dev/null; }

# stop: nothing running is success, with no SIGKILL.
run none 0 stop
check "stop with nothing running succeeds" test "$code" -eq 0
check "stop with nothing running does not SIGKILL" bash -c '! grep -q -- -KILL "$1" 2>/dev/null' _ "$dir/pkill.log"

# stop: only the current user's processes, matched by exact name.
run exits_after_1 0 stop
check "stop pkill is limited to the user and exact name" grep -qx -- '-u 4242 -x bellhop-fake' "$dir/pkill.log"
check "stop pgrep is limited to the user" grep -q -- '^-u 4242 ' "$dir/pgrep.log"

# stop: process exits on SIGTERM after a few polls, so no SIGKILL.
run exits_after_3 0 stop
check "stop waits for slow exit" test "$code" -eq 0 -a "$(polls)" -ge 4
check "stop does not SIGKILL a process that exits" bash -c '! grep -q -- -KILL "$1" 2>/dev/null' _ "$dir/pkill.log"

# stop: process ignores SIGTERM, gets SIGKILL.
run sigkill_only 0 stop
check "lingering process is killed" test "$code" -eq 0
check "lingering process got SIGKILL" logged_kill

# stop: process survives even SIGKILL.
run never_dies 0 stop
check "unkillable process fails stop" test "$code" -ne 0
check "unkillable process is reported" has "still running"

# start: open succeeds first try, verified by the installed app's executable path for the user.
run launched 0 start /fake/Bellhop.app
check "open succeeding first try launches once" test "$code" -eq 0 -a "$(opens)" -eq 1
check "start verifies the installed app path" grep -q -- '^-u 4242 -f /fake/Bellhop.app/Contents/MacOS/bellhop-fake$' "$dir/pgrep.log"

# start: a process with the right name at a different path does not count.
FAKE_PROC_CMD=/work/.build/release/bellhop-fake run launched 0 start /fake/Bellhop.app
check "same name at another path does not satisfy start" test "$code" -ne 0
check "same name at another path prints message" has "did not start"

# start: open fails twice, then works.
run launched 2 start /fake/Bellhop.app
check "open retried until success" test "$code" -eq 0 -a "$(opens)" -eq 3

# start: open always fails.
run launched 99 start /fake/Bellhop.app
check "open always failing exits non-zero" test "$code" -ne 0
check "open failure prints message" has "did not start; run: open /fake/Bellhop.app"
check "open failure stops after 3 tries" test "$(opens)" -eq 3

# start: open succeeds but the process never appears.
FAKE_NO_LAUNCH=1 run launched 0 start /fake/Bellhop.app
check "process never appearing exits non-zero" test "$code" -ne 0
check "process never appearing prints message" has "did not start"

# usage errors.
run launched 0 start
check "start without path is a usage error" test "$code" -ne 0
run launched 0 bogus
check "unknown subcommand is a usage error" test "$code" -ne 0

[ "$fail" -eq 0 ] && echo "relaunch tests passed"
exit "$fail"
