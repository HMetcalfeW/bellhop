#!/usr/bin/env bash
# Stop and start Bellhop reliably for `scripts/build.sh install`.
#   scripts/relaunch.sh stop            SIGTERM, wait for exit, SIGKILL if it lingers
#   scripts/relaunch.sh start APP_PATH  open APP_PATH with retries, then verify it is running
#
# `open` fails with -600 (procNotFound) when it races the old process still exiting, so stop
# waits for the process to be gone and start retries. Overridable for tests:
#   BELLHOP_PROC            process name            (Bellhop)
#   BELLHOP_OPEN            launcher command        (open)
#   BELLHOP_POLL            seconds between polls   (0.1)
#   BELLHOP_STOP_POLLS      polls to wait for exit  (50)
#   BELLHOP_KILL_POLLS      polls after SIGKILL     (20)
#   BELLHOP_START_POLLS     polls to wait for start (50)
#   BELLHOP_OPEN_TRIES      launcher attempts       (3)
#   BELLHOP_OPEN_BACKOFF    seconds, times attempt  (0.5)
set -euo pipefail

PROC="${BELLHOP_PROC:-Bellhop}"
OPEN="${BELLHOP_OPEN:-open}"
POLL="${BELLHOP_POLL:-0.1}"
STOP_POLLS="${BELLHOP_STOP_POLLS:-50}"
KILL_POLLS="${BELLHOP_KILL_POLLS:-20}"
START_POLLS="${BELLHOP_START_POLLS:-50}"
OPEN_TRIES="${BELLHOP_OPEN_TRIES:-3}"
OPEN_BACKOFF="${BELLHOP_OPEN_BACKOFF:-0.5}"

running() { pgrep -x "$PROC" >/dev/null 2>&1; }

# wait_until gone|running POLLS: true if the state is reached within POLLS polls.
wait_until() {
  local want="$1" polls="$2" i
  for ((i = 0; i <= polls; i++)); do
    if running; then
      [ "$want" = running ] && return 0
    else
      [ "$want" = gone ] && return 0
    fi
    [ "$i" -lt "$polls" ] && sleep "$POLL"
  done
  return 1
}

stop_app() {
  pkill -x "$PROC" 2>/dev/null || true
  wait_until gone "$STOP_POLLS" && return 0
  echo "$PROC ignored SIGTERM; sending SIGKILL" >&2
  pkill -KILL -x "$PROC" 2>/dev/null || true
  wait_until gone "$KILL_POLLS" && return 0
  echo "$PROC is still running after SIGKILL" >&2
  return 1
}

start_app() {
  local app="$1" attempt
  for ((attempt = 1; attempt <= OPEN_TRIES; attempt++)); do
    if "$OPEN" "$app"; then
      wait_until running "$START_POLLS" && return 0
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
