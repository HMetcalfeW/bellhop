#!/usr/bin/env bash
# Run a command and stop it when it goes silent.
#   scripts/hang-guard.sh [--after TEXT] [--events FILE] -- COMMAND [ARG...]
#
# COMMAND runs in its own process group with stdin from /dev/null (a background group that reads the
# terminal is stopped). Its stdout and stderr are relayed, merged, to stdout.
#
# BELLHOP_TEST_HANG_SECONDS (default 300) limits silence, not total time, because a starved run keeps
# printing and a hung one does not. With --after, silence counts only once TEXT has been printed, so the
# quiet build before it is never stopped for silence.
#
# --events FILE is Swift Testing's JSON event file. `swift test` buffers console output into a pipe, so the
# file's growth counts as output, it can arm the guard, and a hang's unfinished tests are read from it.
#
# On a hang the guard stops COMMAND's group and every descendant (TERM, then KILL after 5 s), prints the
# unfinished tests and exits 124. On macOS it first samples the test process for BELLHOP_HANG_SAMPLE_SECONDS
# (default 5) with BELLHOP_HANG_SAMPLE (default `sample`).
#
# Exit status: COMMAND's own when it ends by itself (what it left in its group is stopped), 124 for a hang,
# 130, 143 or 129 for SIGINT, SIGTERM or SIGHUP, 2 for a usage error. If the guard itself fails, it still
# stops COMMAND and exits non-zero, or with COMMAND's status if that had ended.
#
# COMMAND gets a short TMPDIR under /tmp (a Unix socket path holds 104 bytes). At exit the guard stops the
# run's processes whose command lines name that directory, then removes it: tests detach helpers on
# purpose, and no walk of the process tree finds those. A process naming it whose live parent is outside
# the run is left alone.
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

sample_seconds="${BELLHOP_HANG_SAMPLE_SECONDS-5}"
if ! [[ "$sample_seconds" =~ ^[1-9][0-9]*$ ]]; then
  echo "BELLHOP_HANG_SAMPLE_SECONDS must be a positive integer, got '$sample_seconds'" >&2
  exit 2
fi

# In the caller's TMPDIR, outside the directory COMMAND gets.
log="$(mktemp "${TMPDIR:-/tmp}/bellhop-hang-guard.XXXXXXXX")"
leader=""
group=""
run_dir=""
sample_out=""
sample_pid=""

# Bash 3.2 keeps what a builtin failed to write and flushes it into a later $(...), where the guard reads its
# lists of pids. So a diagnostic is written by another program, whose buffer ends with it.
say() { /usr/bin/printf '%s\n' "$*" || true; }

# Only a whole number above 1 is ever signalled, as a pid or as a group: 0 is the guard's own group, 1 is
# launchd, whose descendants are every process, -1 is everything, and any other word means a captured list
# holds something else.
send() { # SIG PID|-PGID...
  local sig="$1" target list=""
  shift
  for target in "$@"; do
    case "${target#-}" in ''|*[!0-9]*|0*|1) continue ;; esac
    list="$list $target"
  done
  # shellcheck disable=SC2086  # a list of pids
  [ -z "$list" ] || kill -"$sig" -- $list 2>/dev/null || true
}

# Names with more "started" lines than "passed after" or "failed after" lines. Counted, not paired, since
# two suites may share a test name. `Test run` and `Test case` lines are not tests.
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

# MODE is "unfinished" or "issues". Ids are unique, so a set difference is exact. Lines that do not parse to
# an object are skipped. Issues are listed because a kill would lose them from swift's buffered console.
read_events() { # MODE
  python3 -I - "$events" "$1" <<'PY'
import json
import sys

ISSUE_CAP = 20

names = {}
started = []
finished = set()
issues = []
with open(sys.argv[1], errors="replace") as stream:
    for line in stream:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict):
            continue
        payload = record.get("payload", {})
        if not isinstance(payload, dict):
            continue
        if record.get("kind") == "test":
            names[payload.get("id")] = (payload.get("kind"), payload.get("name"))
        elif payload.get("kind") == "testStarted":
            started.append(payload.get("testID"))
        elif payload.get("kind") in ("testEnded", "testSkipped"):
            finished.add(payload.get("testID"))
        elif payload.get("kind") == "issueRecorded":
            issues.append(payload)

if sys.argv[2] == "unfinished":
    for test_id in started:
        if test_id in finished:
            continue
        kind, name = names.get(test_id, ("function", test_id))
        print("  " + ("Suite" if kind == "suite" else "Test") + " " + str(name))
else:
    def field(value, key):
        return value.get(key) if isinstance(value, dict) else None

    shown = 0
    for payload in issues:
        issue = payload.get("issue")
        if field(issue, "isKnown") is True:
            continue
        shown += 1
        if shown > ISSUE_CAP:
            continue
        test_id = payload.get("testID")
        name = names.get(test_id, (None, test_id))[1] or "unknown test"
        messages = payload.get("messages")
        texts = [str(field(m, "text")) for m in messages if field(m, "text")] if isinstance(messages, list) else []
        where = field(issue, "sourceLocation")
        place = ""
        if isinstance(where, dict) and (where.get("_filePath") or where.get("fileID")):
            place = " (" + str(where.get("_filePath") or where.get("fileID")) + ":" + str(where.get("line")) + ")"
        detail = " ".join(" ".join(texts).split())[:300]
        print("  " + str(name) + ": " + (detail or "issue recorded") + place)
    if shown > ISSUE_CAP:
        print("  ... and " + str(shown - ISSUE_CAP) + " more")
PY
}

# Called after the stop, so a failing report cannot leave the command running. The caller has already decided
# on 124, so a failing reader falls back instead of ending the guard.
report() {
  local names="" issues=""
  if [ -n "$events" ] && [ -s "$events" ]; then
    names="$(read_events unfinished)" || names="$(unfinished_from_console)" || names=""
    issues="$(read_events issues)" || issues=""
  else
    names="$(unfinished_from_console)" || names=""
  fi
  if [ -n "$names" ]; then
    echo "Started and not finished:"
    echo "$names"
  else
    echo "Last 20 lines of output:"
    tail -n 20 "$log" || true
  fi
  if [ -n "$issues" ]; then
    echo "Issues recorded before the hang:"
    echo "$issues"
  fi
}

# Descendants of the pids in $1, found while the parents are alive (orphans move to launchd). A failing
# `ps` gives an empty list and costs nothing else.
descendants() { # ROOTS
  local listing
  listing="$(ps -axo pid=,ppid= 2>/dev/null)" || return 0
  awk -v roots="$1" '
    BEGIN { n = split(roots, root, " "); for (i = 1; i <= n; i++) if (root[i] ~ /^[0-9]+$/ && root[i] > 1) mark[root[i]] = 1 }
    { parent[$1] = $2; pids[++count] = $1 }
    END {
      do {
        changed = 0
        for (i = 1; i <= count; i++)
          if (!(pids[i] in mark) && (parent[pids[i]] in mark)) { mark[pids[i]] = 1; changed = 1; print pids[i] }
      } while (changed)
    }' <<<"$listing"
}

# "PID NAME" of the command's first descendant that runs the tests (swiftpm-testing-helper or xctest, not
# the `swift` driver), as the first or second word of its command line (the second when an interpreter runs
# it as a script). Empty if none or `ps` fails.
sample_target() {
  local tree listing
  tree="$(descendants "$leader" | tr '\n' ' ')" || return 0
  listing="$(ps -axo pid=,args= 2>/dev/null)" || return 0
  awk -v tree=" $tree" '
    function base(word) { sub(/.*\//, "", word); return word }
    index(tree, " " $1 " ") {
      for (i = 2; i <= 3 && i <= NF; i++) {
        name = base($i)
        if (name == "swiftpm-testing-helper" || name == "xctest") { print $1, name; exit }
      }
    }' <<<"$listing"
}

# Prints `sample` stacks of the test process before it is stopped. Best effort: at most sample_seconds +
# 10 s, and any failure prints one line and returns 0.
sample_stacks() {
  [ "$(uname -s 2>/dev/null)" = Darwin ] || return 0
  local tool="${BELLHOP_HANG_SAMPLE-sample}" target pid name total status=0 cut_off=0 cap=2000
  if ! command -v "$tool" >/dev/null 2>&1; then
    say "sample skipped: '$tool' not found"
    return 0
  fi
  target="$(sample_target)" || target=""
  if [ -z "$target" ]; then
    say "sample skipped: no swiftpm-testing-helper or xctest process under the command"
    return 0
  fi
  read -r pid name <<<"$target"
  if ! sample_out="$(mktemp "${TMPDIR:-/tmp}/bellhop-hang-sample.XXXXXXXX")"; then
    say "sample skipped: no temporary file"
    sample_out=""
    return 0
  fi
  # Without -file, `sample` also saves a copy of its report in /tmp that nothing would remove.
  "$tool" "$pid" "$sample_seconds" -file "$sample_out" >/dev/null 2>&1 </dev/null &
  sample_pid=$!
  for _ in $(seq $(((sample_seconds + 10) * 5))); do
    kill -0 "$sample_pid" 2>/dev/null || break
    sleep 0.2 || break
  done
  if kill -0 "$sample_pid" 2>/dev/null; then
    cut_off=1
    send KILL "$sample_pid"
  fi
  wait "$sample_pid" 2>/dev/null || status=$?
  sample_pid=""
  if [ "$cut_off" -eq 1 ]; then
    say "sample of $name (pid $pid) stopped: no result within $((sample_seconds + 10)) s"
  elif [ "$status" -ne 0 ]; then
    say "sample of $name (pid $pid) failed (exit $status)"
  else
    say "--- sample of $name (pid $pid), $sample_seconds s: begin ---"
    head -n "$cap" "$sample_out" || true
    total="$(wc -l <"$sample_out" | tr -d ' ')"
    if [ "$total" -gt "$cap" ]; then say "... and $((total - cap)) more lines not shown"; fi
    say "--- sample of $name (pid $pid): end ---"
  fi
  rm -f "$sample_out"
  sample_out=""
}

all_gone() { # PID...
  local pid
  kill -0 -- "-$leader" 2>/dev/null && return 1
  for pid in "$@"; do kill -0 "$pid" 2>/dev/null && return 1; done
  return 0
}

# TERM, then KILL, to the group and every descendant, because swiftpm-testing-helper makes its own group.
# They are listed again on each pass to catch what a shutting-down process starts. The first pass of each
# signal reaches them all, later passes only new pids.
stop_group() {
  [ -n "$leader" ] || return 0
  local seen="" fresh="" targets sig pass
  for sig in TERM KILL; do
    for pass in $(seq 25); do
      fresh="$(descendants "$leader $seen" | tr '\n' ' ')" || fresh=""
      targets="$fresh"
      [ "$pass" -ne 1 ] || targets="-$leader $seen $fresh"
      seen="$seen $fresh"
      # shellcheck disable=SC2086  # $targets is a list of pids
      send "$sig" $targets
      # shellcheck disable=SC2086
      all_gone $seen && return 0
      sleep 0.2 || true
    done
  done
}

# Stops what the command left in its group. A group id is not reused while a member lives, and the
# pipeline's own stages have ended before the leader is reaped.
# shellcheck disable=SC2329  # reached through the EXIT trap
stop_leftovers() {
  local sig pass
  for sig in TERM KILL; do
    for pass in $(seq 25); do
      kill -0 -- "-$group" 2>/dev/null || return 0
      send "$sig" "-$group"
      sleep 0.1 || true
    done
  done
}

output_size() {
  local total
  total="$(wc -c <"$log" | tr -d ' ')"
  if [ -n "$events" ] && [ -e "$events" ]; then total=$((total + $(wc -c <"$events" | tr -d ' '))); fi
  echo "$total"
}

# TEXT in the console or event file, or a run-started or test-started event record (any JSON spacing).
marker_seen() {
  grep -qF -- "$after" "$log" && return 0
  [ -n "$events" ] && [ -e "$events" ] || return 1
  grep -qF -- "$after" "$events" || grep -qE -- '"kind"[[:space:]]*:[[:space:]]*"(runStarted|testStarted)"' "$events"
}

# The guard and its ancestors: a shell that launched the guard may itself name the directory.
# shellcheck disable=SC2329  # reached through the EXIT trap
ancestors() {
  local pid=$$
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    echo "$pid"
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" || pid=""
  done
}

# Pids naming a path under the run directory (trailing slash, so a sibling sharing the prefix does not
# match) that descend from the guard or are orphans. An orphan naming it is a leftover of this run or
# already broken, since the guard removes the directory. Anything else naming it, such as a user's `ls`, is
# left alone. The path reaches grep through a file, which keeps it out of grep's own arguments. The match is
# literal, because a regex would misread the path.
# shellcheck disable=SC2329  # reached through the EXIT trap
run_pids() {
  local skip tree listing candidates pid ppid args
  # An empty or wrong directory name would match every orphan on the machine.
  case "$run_dir" in /tmp/bellhop-run.??????) ;; *) return 0 ;; esac
  listing="$(ps -axo pid=,ppid=,args= 2>/dev/null)" || return 0
  candidates="$(grep -F -f <(printf '%s\n' "$run_dir/") <<<"$listing")" || true
  [ -n "$candidates" ] || return 0
  skip=" $(ancestors | tr '\n' ' ')"
  tree=" $(descendants "$$" | tr '\n' ' ')"
  while read -r pid ppid args; do
    case "$skip" in *" $pid "*) continue ;; esac
    case "$args" in *"$run_dir/"*) ;; *) continue ;; esac
    case "$tree" in *" $pid "*) echo "$pid"; continue ;; esac
    [ "$ppid" != 1 ] || echo "$pid"
  done <<<"$candidates"
}

# shellcheck disable=SC2329  # reached through the EXIT trap
sweep_run_dir() {
  local pids
  for _ in $(seq 10); do
    pids="$(run_pids | tr '\n' ' ')"
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086  # $pids is a list of pids
    send TERM $pids
    sleep 0.2
  done
  pids="$(run_pids | tr '\n' ' ')"
  # shellcheck disable=SC2086
  send KILL $pids
}

# Every way out runs this: a running command is stopped, then the run directory is swept. Errexit is off so no
# step can skip the rest, and signals are ignored so a second one cannot cut the removal short. If the guard
# itself failed (`settled` is 0) after the command ended, it exits with the command's status.
# shellcheck disable=SC2329  # reached through the EXIT trap
cleanup() {
  local status=$? ended=0
  trap '' HUP INT TERM
  set +e
  rm -f "$log" ${sample_out:+"$sample_out"}
  send KILL "$sample_pid"
  if [ -n "$leader" ]; then
    if kill -0 -- "-$leader" 2>/dev/null; then
      stop_group
    elif [ "$settled" -eq 0 ]; then
      wait "$leader" 2>/dev/null
      ended=$?
      # 127: not a child of this shell, so there is no status to take.
      [ "$ended" -eq 127 ] || status=$ended
    fi
  fi
  [ -z "$group" ] || stop_leftovers
  if [ -n "$run_dir" ]; then
    sweep_run_dir
    rm -rf "$run_dir"
  fi
  exit "$status"
}

settled=0
trap cleanup EXIT
# Until the group's leader is recorded a signal is only noted: the job can start before `leader=$!` runs.
pending=""
for sig in HUP:129 INT:130 TERM:143; do
  # shellcheck disable=SC2064  # the signal name and code are meant to be expanded now
  trap "pending=${sig#*:}" "${sig%%:*}"
done

run_dir="$(mktemp -d /tmp/bellhop-run.XXXXXX)"

# Job control gives the background job its own process group (id = its pid), so Ctrl-C reaches only the guard.
set -m
# The command inherits the whole environment on purpose: the stages need PATH, HOME and the test variables.
{ TMPDIR="$run_dir/" "$@" 2>&1 | tee "$log"; } </dev/null &
leader=$!
group=$leader
set +m

for sig in HUP:129 INT:130 TERM:143; do
  # shellcheck disable=SC2064
  trap "stop_group || true; settled=1; exit ${sig#*:}" "${sig%%:*}"
done
if [ -n "$pending" ]; then stop_group || true; settled=1; exit "$pending"; fi

# Ticks of 0.2 s. The limit counts ticks, not clock time, so a loaded machine can only stretch it.
size=0
silent=0
armed=0
[ -n "$after" ] || armed=1
# Catches a command that ends at once. These short sleeps are not ticks, and /bin/sleep skips any `sleep`
# on PATH.
for _ in 1 2 3 4 5; do
  kill -0 "$leader" 2>/dev/null || break
  /bin/sleep 0.02 2>/dev/null || break
done
while kill -0 "$leader" 2>/dev/null; do
  sleep 0.2
  now="$(output_size)"
  if [ "$now" != "$size" ]; then size="$now"; silent=0; else silent=$((silent + 1)); fi
  if [ "$armed" -eq 0 ] && marker_seen; then armed=1; silent=0; fi
  if [ "$armed" -eq 1 ] && [ "$silent" -ge $((limit * 5)) ]; then
    # A command that ended during the last tick has not hung.
    kill -0 "$leader" 2>/dev/null || break
    say "FAIL: no output for $limit s" >&2 || true
    sample_stacks >&2 || true
    stop_group || true
    # In a pipeline, so that what cannot be written is buffered in a subshell that ends here.
    report | cat >&2 || true
    settled=1
    exit 124
  fi
done

status=0
wait "$leader" || status=$?
leader=""
settled=1
exit "$status"
