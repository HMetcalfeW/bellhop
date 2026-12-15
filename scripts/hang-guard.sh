#!/usr/bin/env bash
# Run a command and stop it when it goes silent.
#   scripts/hang-guard.sh [--after TEXT] [--events FILE] -- COMMAND [ARG...]
#
# COMMAND runs in its own process group. Its stdout and stderr are relayed live, merged, to stdout.
# When COMMAND ends by itself the guard exits with its status and prints nothing of its own.
#
# BELLHOP_TEST_HANG_SECONDS (default 300) is how long the output may stay silent. With --after,
# silence counts only once a line containing TEXT has been printed, because a build before the
# first test has silent steps that are long and healthy. A starved run keeps finishing tests and
# so keeps printing; a hung one prints nothing, which is why this measures silence and not total time.
#
# --events FILE names a file the command writes Swift Testing's JSON event records to. It counts as
# output (its growth is progress, and TEXT is looked for in it too), and on a hang the unfinished
# tests are read from it. `swift test` holds its console output back in large blocks when stdout is
# a pipe, so the console shows neither the marker nor progress until the end; the event file is
# written as the events happen.
#
# On a hang the guard prints FAIL and the tests that started and did not finish to stderr, stops the
# process group and every descendant of it (TERM, then KILL after five seconds), and exits 124.
# SIGTERM and SIGHUP stop them the same way. The descendants matter: swiftpm-testing-helper makes
# its own process group, so a group kill alone leaves it running. Usage errors exit 2.
#
# COMMAND reads /dev/null: a background process group that reads the terminal is stopped by the kernel.
set -euo pipefail

usage() { echo "Usage: scripts/hang-guard.sh [--after TEXT] [--events FILE] -- COMMAND [ARG...]" >&2; exit 2; }

after=""
events=""
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --after) [ $# -ge 2 ] || usage; after="$2"; shift 2 ;;
    --events) [ $# -ge 2 ] || usage; events="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[ "${1:-}" = -- ] || usage
shift
[ $# -gt 0 ] || usage

limit="${BELLHOP_TEST_HANG_SECONDS-300}"
if ! [[ "$limit" =~ ^[1-9][0-9]*$ ]]; then
  echo "BELLHOP_TEST_HANG_SECONDS must be a positive integer, got '$limit'" >&2
  exit 2
fi

log="$(mktemp "${TMPDIR:-/tmp}/bellhop-hang-guard.XXXXXXXX")"
leader=""

# Names whose "started" lines outnumber their "passed after" / "failed after" lines. Names are
# counted, not paired, because two suites may hold a test of the same name. Cases of a parameterized
# test print a "with N test cases" before the verb; `Test run` and `Test case` lines are not tests.
unfinished_from_console() {
  awk '
    {
      if (!match($0, /^([^ ]+ )?(Suite|Test) /)) next
      head = substr($0, 1, RLENGTH)
      rest = substr($0, RLENGTH + 1)
      kind = (head ~ /Suite $/) ? "Suite" : "Test"
      if (kind == "Test" && (rest ~ /^run (started|with|passed|failed)/ || rest ~ /^case /)) next
      if (rest ~ / started\.$/) {
        key = kind " " substr(rest, 1, length(rest) - 9)
        if (!(key in started)) order[++count] = key
        started[key]++
      } else if (match(rest, / (with [0-9]+ test cases? )?(passed|failed) after /)) {
        finished[kind " " substr(rest, 1, RSTART - 1)]++
      }
    }
    END { for (i = 1; i <= count; i++) if (started[order[i]] > finished[order[i]]) print "  " order[i] }
  ' "$log"
}

# Test ids are unique in the event stream, so a set difference is exact. A last line that is still
# being written does not parse and is skipped.
unfinished_from_events() {
  python3 -I - "$events" <<'PY'
import json
import sys

names = {}
started = []
finished = set()
with open(sys.argv[1], errors="replace") as stream:
    for line in stream:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        payload = record.get("payload", {})
        if record.get("kind") == "test":
            names[payload.get("id")] = (payload.get("kind"), payload.get("name"))
        elif payload.get("kind") == "testStarted":
            started.append(payload.get("testID"))
        elif payload.get("kind") in ("testEnded", "testSkipped"):
            finished.add(payload.get("testID"))
for test_id in started:
    if test_id in finished:
        continue
    kind, name = names.get(test_id, ("function", test_id))
    print("  " + ("Suite" if kind == "suite" else "Test") + " " + str(name))
PY
}

report() {
  local names=""
  if [ -n "$events" ] && [ -s "$events" ]; then
    names="$(unfinished_from_events)"
  else
    names="$(unfinished_from_console)"
  fi
  if [ -n "$names" ]; then
    echo "Started and not finished:"
    echo "$names"
  else
    echo "Last 20 lines of output:"
    tail -n 20 "$log"
  fi
}

# Every descendant of $1, found while the parents are still alive: once a parent dies its children
# are adopted by launchd and the link is lost.
descendants() {
  ps -axo pid=,ppid= | awk -v root="$1" '
    { parent[$1] = $2; pids[++n] = $1 }
    END {
      mark[root] = 1
      do {
        changed = 0
        for (i = 1; i <= n; i++)
          if (!(pids[i] in mark) && (parent[pids[i]] in mark)) { mark[pids[i]] = 1; changed = 1; print pids[i] }
      } while (changed)
    }'
}

all_gone() { # PID...
  local pid
  kill -0 -- "-$leader" 2>/dev/null && return 1
  for pid in "$@"; do kill -0 "$pid" 2>/dev/null && return 1; done
  return 0
}

stop_group() {
  [ -n "$leader" ] || return 0
  local tree
  tree="$(descendants "$leader" | tr '\n' ' ')"
  # shellcheck disable=SC2086  # $tree is a list of pids
  kill -TERM -- "-$leader" $tree 2>/dev/null || true
  # shellcheck disable=SC2086
  for _ in $(seq 25); do all_gone $tree && return 0; sleep 0.2; done
  # shellcheck disable=SC2086
  kill -KILL -- "-$leader" $tree 2>/dev/null || true
  # shellcheck disable=SC2086
  for _ in $(seq 25); do all_gone $tree && return 0; sleep 0.2; done
}

output_size() {
  local total
  total="$(wc -c <"$log" | tr -d ' ')"
  if [ -n "$events" ] && [ -e "$events" ]; then total=$((total + $(wc -c <"$events" | tr -d ' '))); fi
  echo "$total"
}

marker_seen() {
  grep -qF -- "$after" "$log" || { [ -n "$events" ] && [ -e "$events" ] && grep -qF -- "$after" "$events"; }
}

trap 'rm -f "$log"' EXIT
for sig in HUP:129 TERM:143; do
  # shellcheck disable=SC2064  # the signal name and code are meant to be expanded now
  trap "stop_group; exit ${sig#*:}" "${sig%%:*}"
done

# Job control gives the background job its own process group, whose id is its pid.
set -m
{ "$@" 2>&1 | tee "$log"; } </dev/null &
leader=$!
set +m

# Ticks of 0.2 s so a command that ends is noticed at once; the limit is counted in ticks.
size=0
silent=0
armed=0
[ -n "$after" ] || armed=1
while kill -0 "$leader" 2>/dev/null; do
  sleep 0.2
  now="$(output_size)"
  if [ "$now" != "$size" ]; then size="$now"; silent=0; else silent=$((silent + 1)); fi
  if [ "$armed" -eq 0 ] && marker_seen; then armed=1; silent=0; fi
  if [ "$armed" -eq 1 ] && [ "$silent" -ge $((limit * 5)) ]; then
    echo "FAIL: no output for $limit s" >&2
    report >&2
    stop_group
    exit 124
  fi
done

status=0
wait "$leader" || status=$?
exit "$status"
