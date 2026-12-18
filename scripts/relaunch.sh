#!/usr/bin/env bash
# Stop and start Bellhop reliably for `scripts/build.sh install`.
#   scripts/relaunch.sh stop            SIGTERM, wait for exit, SIGKILL if it lingers
#   scripts/relaunch.sh start APP_PATH  open APP_PATH with retries, then verify it is running
#
# `open` fails with -600 (procNotFound) when it races the old process still exiting, so stop
# waits for the process to be gone and start retries. Only the current user's processes count.
# stop matches by exact name (so a stale copy at another path is stopped too) but spares any
# process started with a `--snapshot` argument: that is a render, such as the one scripts/gate.sh
# runs, and an install must not kill it. start counts only non-render processes whose command line
# holds the installed app's executable path, so a `.build/release/Bellhop` run elsewhere does not
# count and neither does a `--snapshot` render of the installed app.
# Overridable for tests:
#   BELLHOP_PROC            process name            (Bellhop)
#   BELLHOP_UID             user id to match        (id -u)
#   BELLHOP_OPEN            launcher command        (open)
#   BELLHOP_KILL            signal command          (kill)
#   BELLHOP_POLL            seconds between polls   (0.1)
#   BELLHOP_STOP_POLLS      polls to wait for exit  (50)
#   BELLHOP_KILL_POLLS      polls after SIGKILL     (20)
#   BELLHOP_START_POLLS     polls to wait for start (50)
#   BELLHOP_OPEN_TRIES      launcher attempts       (3)
#   BELLHOP_OPEN_BACKOFF    seconds, times attempt  (0.5)
set -euo pipefail

PROC="${BELLHOP_PROC:-Bellhop}"
UID_="${BELLHOP_UID:-$(id -u)}"
OPEN="${BELLHOP_OPEN:-open}"
KILL="${BELLHOP_KILL:-kill}"
POLL="${BELLHOP_POLL:-0.1}"
STOP_POLLS="${BELLHOP_STOP_POLLS:-50}"
KILL_POLLS="${BELLHOP_KILL_POLLS:-20}"
START_POLLS="${BELLHOP_START_POLLS:-50}"
OPEN_TRIES="${BELLHOP_OPEN_TRIES:-3}"
OPEN_BACKOFF="${BELLHOP_OPEN_BACKOFF:-0.5}"

# islands [EXE]: pids of the user's live $PROC processes, without the ones started with
# `--snapshot` (Bellhop treats any argv element equal to it as snapshot mode), and with EXE in
# their command line when given. When ps cannot read a pid, `kill -0` tells a process that exited
# before ps ran (skipped) from a live one ps cannot describe (kept, so stop never reports success
# for an island it did not signal).
islands() {
  local exe="${1:-}" pid args
  for pid in $(pgrep -u "$UID_" -x "$PROC" 2>/dev/null || true); do
    if args="$(ps -ww -o args= -p "$pid" 2>/dev/null)"; then
      case " $args " in *" --snapshot "*) continue ;; esac
      case "$args" in *"$exe"*) ;; *) continue ;; esac
    else
      "$KILL" -0 "$pid" 2>/dev/null || continue
    fi
    echo "$pid"
  done
}

# running [APP]: any of the user's islands, or with APP's executable when given.
running() {
  if [ -n "${1:-}" ]; then
    [ -n "$(islands "$1/Contents/MacOS/$PROC")" ]
  else
    [ -n "$(islands)" ]
  fi
}

# signal_islands SIGNAL: send SIGNAL to each island; one that already exited is not an error.
signal_islands() {
  local pid
  for pid in $(islands); do
    "$KILL" "-$1" "$pid" 2>/dev/null || true
  done
}

# wait_until gone|running POLLS [APP]: true if the state is reached within POLLS polls.
wait_until() {
  local want="$1" polls="$2" app="${3:-}" i
  for ((i = 0; i <= polls; i++)); do
    if running "$app"; then
      [ "$want" = running ] && return 0
    else
      [ "$want" = gone ] && return 0
    fi
    [ "$i" -lt "$polls" ] && sleep "$POLL"
  done
  return 1
}

stop_app() {
  signal_islands TERM
  wait_until gone "$STOP_POLLS" && return 0
  echo "$PROC ignored SIGTERM; sending SIGKILL" >&2
  signal_islands KILL
  wait_until gone "$KILL_POLLS" && return 0
  echo "$PROC is still running after SIGKILL" >&2
  return 1
}

start_app() {
  local app="$1" attempt
  for ((attempt = 1; attempt <= OPEN_TRIES; attempt++)); do
    if "$OPEN" "$app"; then
      wait_until running "$START_POLLS" "$app" && return 0
      break
    fi
    [ "$attempt" -lt "$OPEN_TRIES" ] && sleep "$(awk -v b="$OPEN_BACKOFF" -v n="$attempt" 'BEGIN { print b * n }')"
  done
  echo "$PROC did not start; run: open $app" >&2
  return 1
}

case "${1:-}" in
  stop) stop_app ;;
  start)
    [ "$#" -eq 2 ] || { echo "Usage: scripts/relaunch.sh start APP_PATH" >&2; exit 1; }
    start_app "$2"
    ;;
  *) echo "Usage: scripts/relaunch.sh stop | start APP_PATH" >&2; exit 1 ;;
esac
