#!/usr/bin/env bash
# Tests scripts/relaunch.sh against fake pgrep, ps, kill and open, then against throwaway
# processes under a made-up name, and what `scripts/demo.sh clear` stops. Never touches the real app.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/relaunch.sh"
# shellcheck source=/dev/null
. scripts/test-linked-fakes.bash

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-relaunch-tests.XXXXXXXX")"
spawned=()
cleanup() {
  local pid
  for pid in ${spawned[@]+"${spawned[@]}"}; do kill -KILL "$pid" 2>/dev/null || true; done
  for pid in ${spawned[@]+"${spawned[@]}"}; do wait "$pid" 2>/dev/null || true; done
  rm -rf "$dir"
}
trap cleanup EXIT
fakes="$dir/fakes"
mkdir -p "$fakes"

# The fake pgrep accepts only `-u UID -x NAME`, and logs its args. It lists 1001 (the island) while FAKE_MODE
# keeps it alive, and 2002 (a render that never exits) with FAKE_RENDER. FAKE_MODE: exits_after_N, sigkill_only,
# never_dies or launched (alive after a successful fake open). Anything else is not running.
cat > "$fakes/pgrep" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/pgrep.log"
case " $* " in *" -u "*) ;; *) exit 2 ;; esac
if [ "${1:-}" = -u ]; then shift 2; fi
[ "${1:-}" = -x ] && [ "${2:-}" = bellhop-fake ] || exit 1
alive=0
case "$FAKE_MODE" in
  exits_after_*)
    n=$(( $(cat "$FAKE_DIR/polls" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$FAKE_DIR/polls"
    [ "$n" -le "${FAKE_MODE#exits_after_}" ] && alive=1 ;;
  sigkill_only) [ ! -e "$FAKE_DIR/killed" ] && alive=1 ;;
  never_dies) alive=1 ;;
  launched) [ -e "$FAKE_DIR/launched" ] && alive=1 ;;
esac
[ "$alive" -eq 1 ] && echo 1001
[ -n "${FAKE_RENDER:-}" ] && echo 2002
[ -z "${FAKE_EXTRA:-}" ] || printf '%s\n' $FAKE_EXTRA
[ "$alive" -eq 1 ] || [ -n "${FAKE_RENDER:-}" ]
STUB
# ps: only `ps -ww -o args= -p PID`; prints the command line recorded for PID, or fails like ps
# does for a pid it cannot read (no recorded command line).
cat > "$fakes/ps" <<'STUB'
#!/bin/bash
[ "$1 $2 $3 $4" = "-ww -o args= -p" ] || { echo "fake ps: unexpected args: $*" >&2; exit 2; }
cat "$FAKE_DIR/args.$5" 2>/dev/null
STUB
cat > "$fakes/pkill" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/pkill.log"
exit 0
STUB
# kill: `kill -SIGNAL PID`, `kill -0 PID` included. FAKE_KILL_FAILS makes it fail like kill does for
# a pid that is gone.
cat > "$fakes/kill" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/kill.log"
[ -z "${FAKE_KILL_FAILS:-}" ] || { echo "kill: $2: No such process" >&2; exit 1; }
[ "$1 $2" = "-KILL 1001" ] && touch "$FAKE_DIR/killed"
exit 0
STUB
cat > "$fakes/open" <<'STUB'
#!/bin/bash
n=$(( $(cat "$FAKE_DIR/opens" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_DIR/opens"
[ "$n" -gt "$FAKE_OPEN_FAILS" ] || { echo "fake open failed ($n)" >&2; exit 1; }
[ -n "${FAKE_NO_LAUNCH:-}" ] || touch "$FAKE_DIR/launched"
STUB
link_fakes "$fakes"/*

fail=0
out=""
code=0

# run MODE OPEN_FAILS SUBCOMMAND... : fresh state, runs relaunch.sh with fakes.
run() {
  local mode="$1" fails="$2"; shift 2
  rm -f "$dir"/{polls,killed,launched,opens,pkill.log,pgrep.log,kill.log}
  echo "${FAKE_PROC_CMD:-/fake/Bellhop.app/Contents/MacOS/bellhop-fake}" > "$dir/args.1001"
  [ -z "${FAKE_NO_ARGS:-}" ] || rm -f "$dir/args.1001"
  echo "/work/.build/release/bellhop-fake --snapshot /work/shots" > "$dir/args.2002"
  code=0
  out="$(PATH="$fakes:$PATH" FAKE_DIR="$dir" FAKE_MODE="$mode" FAKE_OPEN_FAILS="$fails" \
    FAKE_EXTRA="${FAKE_EXTRA:-}" \
    FAKE_RENDER="${FAKE_RENDER:-}" FAKE_KILL_FAILS="${FAKE_KILL_FAILS:-}" BELLHOP_KILL="$fakes/kill" \
    BELLHOP_UID=4242 \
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
logged_kill() { grep -q -- '^-KILL ' "$dir/kill.log" 2>/dev/null; }
kills() { cat "$dir/kill.log" 2>/dev/null; }

run none 0 stop
check "stop with nothing running succeeds" test "$code" -eq 0
check "stop with nothing running sends no signal" test -z "$(kills)"

run exits_after_2 0 stop
check "stop lists islands for the user and exact name" grep -qx -- '-u 4242 -x bellhop-fake' "$dir/pgrep.log"
check "stop signals the island by pid" test "$(kills)" = "-TERM 1001"
check "stop never kills by name" test ! -e "$dir/pkill.log"

FAKE_EXTRA='0 1 -1 007 12x ignored' run exits_after_2 0 stop
check "stop never probes or signals 0, 1, -1 or a word" test "$(kills)" = "-TERM 1001"

# The list signal_islands loops over is captured too, so it is filtered where it is signalled.
# shellcheck disable=SC2329  # the stubs are called by the function under test
signalled_for() {
  ( eval "$(sed -n '/^signal_islands() {/,/^}/p' "$SCRIPT")"
    islands() { printf '%s\n' "$@"; printf '%s\n' 0 1 -1 007 12x ignored 1001; }
    record() { printf '%s;' "$*"; }
    # shellcheck disable=SC2034  # read by the function under test
    KILL=record; signal_islands TERM )
}
check "only whole numbers above 1 are signalled from the island list" test "$(signalled_for)" = "-TERM 1001;"

run exits_after_3 0 stop
check "stop waits for slow exit" test "$code" -eq 0 -a "$(polls)" -ge 4
check "stop does not SIGKILL a process that exits" test "$(kills)" = "-TERM 1001"

run sigkill_only 0 stop
check "lingering process is killed" test "$code" -eq 0
check "lingering process got SIGKILL" logged_kill

run never_dies 0 stop
check "unkillable process fails stop" test "$code" -ne 0
check "unkillable process is reported" has "still running"

FAKE_KILL_FAILS=1 run exits_after_1 0 stop
check "a process gone before the signal does not fail stop" test "$code" -eq 0

# stop: ps cannot read a live island, so kill -0 decides: still alive means it is signalled.
FAKE_NO_ARGS=1 run exits_after_2 0 stop
check "an unreadable live island is still signalled" grep -qx -- '-TERM 1001' "$dir/kill.log"
check "an unreadable live island is probed with signal 0" grep -qx -- '-0 1001' "$dir/kill.log"
check "stop succeeds once the unreadable island exits" test "$code" -eq 0

# stop: pgrep lists a pid that is gone by the time ps and kill -0 look: nothing is signalled.
FAKE_NO_ARGS=1 FAKE_KILL_FAILS=1 run never_dies 0 stop
check "a vanished pid is probed with signal 0" grep -qx -- '-0 1001' "$dir/kill.log"
check "a vanished pid gets no TERM or KILL" bash -c '! grep -Eq -- "^-(TERM|KILL) " "$1"' _ "$dir/kill.log"
check "stop succeeds when the listed pid vanished" test "$code" -eq 0

FAKE_RENDER=1 run exits_after_2 0 stop
check "stop with a render running succeeds" test "$code" -eq 0
check "stop signals only the island" test "$(kills)" = "-TERM 1001"
check "stop does not wait for the render" test "$(polls)" -le 4
check "stop with a render does not report SIGKILL" bash -c '! grep -q SIGKILL <<< "$1"' _ "$out"

FAKE_RENDER=1 run none 0 stop
check "stop with only a render running succeeds" test "$code" -eq 0
check "stop with only a render running sends no signal" test -z "$(kills)"
check "stop with only a render running never kills by name" test ! -e "$dir/pkill.log"

# start: open succeeds first try, verified by the installed app's executable path for the user.
run launched 0 start /fake/Bellhop.app
check "open succeeding first try launches once" test "$code" -eq 0 -a "$(opens)" -eq 1
check "start lists the user's processes by exact name" grep -qx -- '-u 4242 -x bellhop-fake' "$dir/pgrep.log"

FAKE_PROC_CMD=/work/.build/release/bellhop-fake run launched 0 start /fake/Bellhop.app
check "same name at another path does not satisfy start" test "$code" -ne 0
check "same name at another path prints message" has "did not start"

FAKE_PROC_CMD="/fake/Bellhop.app/Contents/MacOS/bellhop-fake --snapshot /work/shots" run launched 0 start /fake/Bellhop.app
check "a render at the installed path does not satisfy start" test "$code" -ne 0
check "a render at the installed path prints message" has "did not start"

run launched 2 start /fake/Bellhop.app
check "open retried until success" test "$code" -eq 0 -a "$(opens)" -eq 3

run launched 99 start /fake/Bellhop.app
check "open always failing exits non-zero" test "$code" -ne 0
check "open failure prints message" has "did not start; run: open /fake/Bellhop.app"
check "open failure stops after 3 tries" test "$(opens)" -eq 3

FAKE_NO_LAUNCH=1 run launched 0 start /fake/Bellhop.app
check "process never appearing exits non-zero" test "$code" -ne 0
check "process never appearing prints message" has "did not start"

run launched 0 start
check "start without path is a usage error" test "$code" -ne 0
run launched 0 bogus
check "unknown subcommand is a usage error" test "$code" -ne 0

# Runs `stop` against the real pgrep, ps and kill. Throwaway bash processes stand in for the island and a render,
# under a made-up name of at most 16 characters (pgrep -x compares the kernel's truncated name), run through a
# symlink (a copied platform binary fails its signature check). `read` on a FIFO waits with no child, so killing a
# stand-in leaves nothing behind.
real_name="bhrt-$$"
real_exe="$dir/$real_name"
ln -s /bin/bash "$real_exe"
mkfifo "$dir/hold"
"$real_exe" -c 'read -r -t 300 _ <> "$0"' "$dir/hold" &
island=$!
spawned+=("$island")
"$real_exe" -c 'read -r -t 300 _ <> "$0"' "$dir/hold" --snapshot "$dir/shots" &
render=$!
spawned+=("$render")

# Both processes show under the made-up name once they have exec'd the symlink.
for ((i = 0; i < 200; i++)); do
  [ "$(pgrep -u "$(id -u)" -x "$real_name" | wc -l)" -eq 2 ] && break
  sleep 0.05
done
check "both stand-ins are visible to pgrep" test "$(pgrep -u "$(id -u)" -x "$real_name" | wc -l)" -eq 2

# The group's stderr is dropped only to hide bash 3.2's "Terminated" job notice for the island.
code=0
island_status=0
{
  out="$(BELLHOP_PROC="$real_name" BELLHOP_POLL=0.05 BELLHOP_STOP_POLLS=100 BELLHOP_KILL_POLLS=40 \
    "$SCRIPT" stop 2>&1)" || code=$?
  wait "$island" || island_status=$?
} 2>/dev/null
check "real stop succeeds" test "$code" -eq 0
check "real stop ends the island" test "$island_status" -eq 143
check "real stop spares the snapshot render" kill -0 "$render"
kill -KILL "$render"
{ wait "$render" || true; } 2>/dev/null

/bin/sleep 60 &
sleeper=$!
tail -f /dev/null &
bystander=$!
spawned+=("$sleeper" "$bystander")
printf '%s\n' 1 ignored 12x "$bystander" "$sleeper" >"$dir/bellhop-demo.pids"
code=0
out="$(TMPDIR="$dir" BELLHOP_HOOK=/bin/cat bash scripts/demo.sh clear 2>&1)" || code=$?
check "demo clear succeeds" test "$code" -eq 0
check "demo clear leaves a process that is not one of its sleepers" kill -0 "$bystander"
ended=0
{ wait "$sleeper" || ended=$?; } 2>/dev/null
check "demo clear stops its sleeper" test "$ended" -eq 143

[ "$fail" -eq 0 ] && echo "relaunch tests passed"
exit "$fail"
