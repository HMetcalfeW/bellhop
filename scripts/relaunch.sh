#!/usr/bin/env bash
# Stop and start Bellhop reliably for `scripts/build.sh install`.
#   scripts/relaunch.sh stop            SIGTERM, wait for exit, SIGKILL if it lingers
#   scripts/relaunch.sh start APP_PATH  open APP_PATH with retries, then verify it is running
#
# `open` fails with -600 (procNotFound) while the old process is still exiting, hence the wait and the
# retries. Only the current user's processes count. stop matches the exact name, so a stale copy elsewhere
# is stopped too, but spares a `--snapshot` render (gate.sh runs them). start counts only non-render
# processes running from APP_PATH.
# Overridable for tests: BELLHOP_PROC, BELLHOP_UID, BELLHOP_OPEN, BELLHOP_KILL, BELLHOP_POLL,
# BELLHOP_STOP_POLLS, BELLHOP_KILL_POLLS, BELLHOP_START_POLLS, BELLHOP_OPEN_TRIES, BELLHOP_OPEN_BACKOFF.
# BELLHOP_POLL is seconds, *_POLLS count polls, BELLHOP_OPEN_BACKOFF is seconds times the attempt number.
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

# islands [EXE]: pids of the user's $PROC processes, except `--snapshot` ones (Bellhop takes any argv element
# equal to it as snapshot mode), with EXE in their command line if given. A pid ps cannot read is dropped if
# `kill -0` says it exited and kept if it is live, so stop never reports success for an island it skipped.
islands() {
  local exe="${1:-}" pid args
  for pid in $(pgrep -u "$UID_" -x "$PROC" 2>/dev/null || true); do
    # Only a whole number above 1 is a target. Bash 3.2 can flush an unwritten message into this list.
    case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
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
    case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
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
