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
# Silence before the marker is never counted, on purpose: a hang in that phase (a build) is not
# stopped by the guard, which still ends the command on a signal.
#
# --events FILE names a file the command writes Swift Testing's JSON event records to. It counts as
# output (its growth is progress), TEXT is looked for in it too, and so is Swift Testing's run-started
# or test-started record (any JSON spacing), which arms the guard even when the console text is
# missing. On a hang the unfinished tests are read from it. `swift test` holds its console output
# back in large blocks when stdout is a pipe, so the console shows neither the marker nor progress
# until the end; the event file is written as the events happen.
#
# On a hang, on macOS only, the guard first samples the process that runs the tests (the first
# descendant that is `swiftpm-testing-helper` or `xctest`, not the `swift` driver, which only waits)
# and prints its stacks to stderr between "--- sample ... begin ---" and "--- sample ... end ---"
# lines, so a hang log shows where its threads were stuck as well as which tests had not finished. A
# missing `sample`, a failed one, or no such process costs one "sample skipped" or "sample failed"
# line and changes nothing else: the report and the exit status stay the same. The sample takes
# BELLHOP_HANG_SAMPLE_SECONDS (default 5) and is cut off ten seconds after that, so a hang costs at
# most 15 s more than before; at most 2000 lines are printed. BELLHOP_HANG_SAMPLE names the sampling
# program (default `sample`), and `uname` and `ps` are looked up on PATH like every other tool here.
#
# On a hang the guard prints FAIL, samples, stops the process group and every descendant of it (TERM, then
# KILL after five seconds), prints the tests that started and did not finish to stderr, and exits
# 124. The stop comes before the report so that a report that fails cannot leave the command running.
# Descendants are listed again on every pass of the wait, so a helper started while the others shut
# down is stopped too. A `ps` that fails costs the descendant list, never the stop or the exit status.
# SIGINT, SIGTERM and SIGHUP stop the group the same way (exits 130, 143, 129). SIGINT is handled
# because COMMAND is in another process group, so a terminal's Ctrl-C reaches only the guard. The
# descendants matter: swiftpm-testing-helper makes its own process group, so a group kill alone
# leaves it running. Usage errors exit 2.
#
# When COMMAND ends by itself, what is left of its process group (a helper it backgrounded) is stopped
# too, TERM then KILL. Its own stages have ended by then, so the relayed output is already complete.
#
# However the guard ends, a command still running is stopped first, so a failure inside the guard
# (a `sleep` or `ps` that cannot fork, a diagnostic that cannot be written) never leaves it behind.
# Such a failure exits non-zero, or with the command's own status when the command had already ended.
#
# COMMAND reads /dev/null: a background process group that reads the terminal is stopped by the kernel.
#
# COMMAND gets its own TMPDIR, a short directory under /tmp (a Unix socket path holds 104 bytes, and
# the default TMPDIR is longer). Tests start helpers detached on purpose, so they leave COMMAND's
# process tree at once and no walk of the tree finds them; the only thing that ties them to this run
# is that their command line names a path under that directory. However the guard ends (normal end,
# a hang, a signal), it stops every such process that is a descendant of the guard or an orphan
# (parent pid 1), and removes the directory. A process that names the directory but has a live parent
# outside the run, such as a user's `ls`, and one that names a sibling path sharing the prefix, are
# left alone.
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

# The log stays in the caller's TMPDIR, outside the directory COMMAND gets, so the report can still
# read it after the sweep has started.
log="$(mktemp "${TMPDIR:-/tmp}/bellhop-hang-guard.XXXXXXXX")"
leader=""
group=""
run_dir=""
sample_out=""
sample_pid=""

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

# MODE is "unfinished" or "issues". Test ids are unique in the event stream, so a set difference is
# exact. A last line that is still being written does not parse and is skipped, and so is any
# record that is not a JSON object. Issues already recorded are listed because `swift test` holds
# its console output back and the event file is deleted after the run, so a kill would lose them.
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

# Best effort: the caller has already decided to exit 124, so a failing reader falls back to the
# console, and then to the tail, instead of ending the guard.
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

# Every descendant of the pids in $1 (a space-separated list), found while the parents are still
# alive: once a parent dies its children are adopted by launchd and the link is lost. Best effort:
# when `ps` fails the list is empty.
descendants() { # ROOTS
  local listing
  listing="$(ps -axo pid=,ppid= 2>/dev/null)" || return 0
  awk -v roots="$1" '
    BEGIN { n = split(roots, root, " "); for (i = 1; i <= n; i++) mark[root[i]] = 1 }
    { parent[$1] = $2; pids[++count] = $1 }
    END {
      do {
        changed = 0
        for (i = 1; i <= count; i++)
          if (!(pids[i] in mark) && (parent[pids[i]] in mark)) { mark[pids[i]] = 1; changed = 1; print pids[i] }
      } while (changed)
    }' <<<"$listing"
}

# "PID NAME" of the first descendant of the command that runs the tests: the swiftpm-testing-helper
# of Swift Testing or the xctest of XCTest. The program is the first word of its command line, or the
# second when an interpreter runs it as a script. Empty when there is none or `ps` fails.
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

# Stacks of the test process, from macOS's `sample`, printed before the command is stopped. Takes at
# most sample_seconds + 10 s: the sample runs in the background and is killed if it outlasts that.
# Best effort: every way it cannot work prints one line and returns 0.
sample_stacks() {
  [ "$(uname -s 2>/dev/null)" = Darwin ] || return 0
  local tool="${BELLHOP_HANG_SAMPLE-sample}" target pid name total status=0 cut_off=0 cap=2000
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "sample skipped: '$tool' not found"
    return 0
  fi
  target="$(sample_target)" || target=""
  if [ -z "$target" ]; then
    echo "sample skipped: no swiftpm-testing-helper or xctest process under the command"
    return 0
  fi
  read -r pid name <<<"$target"
  if ! sample_out="$(mktemp "${TMPDIR:-/tmp}/bellhop-hang-sample.XXXXXXXX")"; then
    echo "sample skipped: no temporary file"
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
    kill -KILL "$sample_pid" 2>/dev/null || true
  fi
  wait "$sample_pid" 2>/dev/null || status=$?
  sample_pid=""
  if [ "$cut_off" -eq 1 ]; then
    echo "sample of $name (pid $pid) stopped: no result within $((sample_seconds + 10)) s"
  elif [ "$status" -ne 0 ]; then
    echo "sample of $name (pid $pid) failed (exit $status)"
  else
    echo "--- sample of $name (pid $pid), $sample_seconds s: begin ---"
    head -n "$cap" "$sample_out" || true
    total="$(wc -l <"$sample_out" | tr -d ' ')"
    if [ "$total" -gt "$cap" ]; then echo "... and $((total - cap)) more lines not shown"; fi
    echo "--- sample of $name (pid $pid): end ---"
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

# TERM, then KILL, to the group and to every descendant. The descendants are listed again on each
# pass, and from every pid already found, so a helper that a shutting-down process starts is stopped
# on a later pass. The group is signalled on the first pass of each signal; later passes signal only
# the pids that are new.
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
      [ -z "${targets// /}" ] || kill -"$sig" -- $targets 2>/dev/null || true
      # shellcheck disable=SC2086
      all_gone $seen && return 0
      sleep 0.2 || true
    done
  done
}

# The command's process group after the command has ended: the leader is reaped, so only the group
# can still name what it left behind. A group id is not reused while a member lives. The pipeline's own
# stages (the command, tee) have ended before the leader is reaped, so none of them is cut short.
# shellcheck disable=SC2329  # reached through the EXIT trap
stop_leftovers() {
  local sig pass
  for sig in TERM KILL; do
    for pass in $(seq 25); do
      kill -0 -- "-$group" 2>/dev/null || return 0
      kill -"$sig" -- "-$group" 2>/dev/null || true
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

# The marker is the text in the console or in the event file, or a run-started or test-started
# record, which the event file holds whatever the console says. The record is matched whatever the
# JSON spacing.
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

# Pids whose command line names a path under the run directory (with its trailing slash, so a
# sibling that shares the prefix does not match) and that belong to the run: a descendant of the
# guard, or an orphan. Only the run creates and knows the directory, and the guard deletes it at exit,
# so an orphan that still names it is a leftover of the run or is already broken. The listing is cut
# down to the lines naming the directory first, so that nothing else is worked out when there are
# none, which is the usual case. The path reaches grep through a file, never an argument: a grep given
# the path would show up in this very listing. The loop then matches in bash, on the literal path,
# because a regex would misread it.
# shellcheck disable=SC2329  # reached through the EXIT trap
run_pids() {
  local skip tree listing candidates pid ppid args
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
    kill -TERM $pids 2>/dev/null || true
    sleep 0.2
  done
  pids="$(run_pids | tr '\n' ' ')"
  # shellcheck disable=SC2086
  [ -z "$pids" ] || kill -KILL $pids 2>/dev/null || true
}

# The one exit path: every way the guard ends runs this, so no path can leave the stop or the sweep
# out. A command still running is stopped first, then the run directory is swept. Errexit is off so
# that no step can skip the ones after it. When the guard fails on its own (`settled` is 0) and the
# command had already ended, the guard exits with the command's status. Signals are ignored while it
# runs so that a second one cannot cut the removal short.
# shellcheck disable=SC2329  # reached through the EXIT trap
cleanup() {
  local status=$? ended=0
  trap '' HUP INT TERM
  set +e
  rm -f "$log" ${sample_out:+"$sample_out"}
  [ -z "$sample_pid" ] || kill -KILL "$sample_pid" 2>/dev/null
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
# Until the group's leader is recorded, a signal is only noted: the handler that stops the group
# needs the leader, and the job can start a moment before `leader=$!` runs.
pending=""
for sig in HUP:129 INT:130 TERM:143; do
  # shellcheck disable=SC2064  # the signal name and code are meant to be expanded now
  trap "pending=${sig#*:}" "${sig%%:*}"
done

run_dir="$(mktemp -d /tmp/bellhop-run.XXXXXX)"

# Job control gives the background job its own process group, whose id is its pid.
set -m
# The command inherits the caller's whole environment on purpose: it and its stages need the caller's
# PATH, HOME, the temp homes and the test variables. Only TMPDIR is replaced.
{ TMPDIR="$run_dir/" "$@" 2>&1 | tee "$log"; } </dev/null &
leader=$!
group=$leader
set +m

for sig in HUP:129 INT:130 TERM:143; do
  # shellcheck disable=SC2064
  trap "stop_group || true; settled=1; exit ${sig#*:}" "${sig%%:*}"
done
if [ -n "$pending" ]; then stop_group || true; settled=1; exit "$pending"; fi

# Ticks of 0.2 s so a command that ends is noticed at once; the limit is counted in ticks, not read
# from a clock, so a loaded machine stretches the limit and never shortens it.
size=0
silent=0
armed=0
[ -n "$after" ] || armed=1
# A command that ends at once is noticed before the first tick. These short naps are not ticks and
# are not counted, and a path rather than a name keeps them out of the shell's command lookup.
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
    echo "FAIL: no output for $limit s" >&2 || true
    sample_stacks >&2 || true
    stop_group || true
    report >&2 || true
    settled=1
    exit 124
  fi
done

status=0
wait "$leader" || status=$?
leader=""
settled=1
exit "$status"
