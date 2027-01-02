#!/usr/bin/env bash
# Local verification of the checkout it runs in: a release build from a fresh build path with no compiler
# warnings, scripts/test.sh RUNS times under throwaway homes, and a `--snapshot` render that lists new and
# stale names against docs/screens. It does not detect changed images, so open every image the change could
# affect.
#
#   scripts/gate.sh [--out NEW_DIR] [--runs N] [--post-status]     N is 1 to 999, default 1
#
# Before it builds, it waits for one of two build slots shared by every session on the machine
# (scripts/build-slot.py), and holds it until it exits; the test runs do not wait again.
# BELLHOP_BUILD_SLOTS=off skips the wait, as does GITHUB_ACTIONS=true. The checkout and --out are checked
# before the wait, and read again after it, so the run reports the commit and tree it builds.
#
# NEW_DIR (default a new temp dir) keeps the logs, renders and build. It must be new or empty: SwiftPM warns
# only when it compiles a file, so a cached build would hide warnings. In a sandbox, set
# BELLHOP_SWIFTPM_FLAGS=--disable-sandbox.
#
# Exit status: 0 when every step passed, 1 when a step failed, 2 for a usage error or a refused run.
#
# SIGHUP, SIGINT or SIGTERM during the release build, a test run or the render sends that step TERM, waits for it,
# sends TERM to what it started and left behind, in any process group, and exits 129, 130 or 143 once that has
# gone. The slot is held until then, so what ignores TERM runs to its end first, and after about a second one line
# on stderr names what is waited for. A SIGINT that was ignored when the gate started stays ignored. Not covered:
# SIGKILL of the gate, which leaves the step running without a slot; a process outside the step's group whose
# parent ends before the gate has listed it; and, while ps fails, any process outside the step's group.
#
# --post-status sets `local-gate` on HEAD (success, or failure naming the step), for while live protection
# requires it. Run it in a clean checkout of the exact commit to merge, with gh logged in.
#   - Refused (exit 2, before anything is built) if `git status` prints anything or fails, if the output
#     directory (--out, or TMPDIR without it) is inside the checkout, or if a test seam is set without the
#     fake gh.
#   - No `success` (exit 1) if HEAD moved or the tree got unclean during the run.
#   - Ctrl-C or SIGTERM (status 130, 143) posts nothing and exits with that status.
#   - A failed post exits 1 even when every step passed.
#
# Test seams (scripts/test-gate.sh only): BELLHOP_GATE_SWIFT, BELLHOP_GATE_TEST and BELLHOP_GATE_GH.
set -euo pipefail
# With stderr closed, every message would fail and end the gate with the wrong status. Whether it is open is not
# enough to ask, because bash 5.3 then reads this script through fd 2. Opening /dev/fd/2 to find out is refused in a
# sandbox that has a good stderr, so this asks for the mode it was opened with.
stderr_rc=0
python3 -I -c 'import fcntl, os, sys
try:
    mode = fcntl.fcntl(2, fcntl.F_GETFL) & os.O_ACCMODE
except OSError:
    mode = os.O_RDONLY
sys.exit(3 if mode == os.O_RDONLY else 0)' || stderr_rc=$?
[ "$stderr_rc" -ne 3 ] || exec 2>/dev/null

slot_command="scripts/gate.sh${*:+ $*}"
usage() { echo "Usage: scripts/gate.sh [--out NEW_DIR] [--runs N] [--post-status]   (NEW_DIR must not exist yet, or be empty)" >&2; exit 2; }
abs() { case "$1" in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
out="" runs=1 post_status=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] || usage
           # An empty value, or another option, would take the place of the directory.
           case "$2" in ''|--*) echo "--out needs a directory, not \"$2\"" >&2; exit 2 ;; esac
           out="$(abs "$2")"; shift 2 ;;
    --runs) [ $# -ge 2 ] || usage
            runs="$2"; shift 2 ;;
    --post-status) post_status=1; shift ;;
    *) usage ;;
  esac
done
# No leading zero: arithmetic reads "00" as zero runs and "08" as an error.
case "$runs" in [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) echo "--runs needs a number from 1 to 999" >&2; exit 2 ;; esac
# BELLHOP_GATE_SWIFT and BELLHOP_GATE_TEST replace the real build and tests, so a status posted over
# them would vouch for a commit that was never built or tested. Only a fake gh makes that harmless.
if [ "$post_status" -eq 1 ] && [ -z "${BELLHOP_GATE_GH:-}" ] \
   && { [ -n "${BELLHOP_GATE_SWIFT:-}" ] || [ -n "${BELLHOP_GATE_TEST:-}" ]; }; then
  echo "--post-status: BELLHOP_GATE_SWIFT and BELLHOP_GATE_TEST are test seams, and test seams cannot be combined with a real status post" >&2
  exit 2
fi
cd "$(dirname "$0")/.."
# `--untracked-files=normal` keeps a caller's status.showUntrackedFiles=no from hiding new files.
tree_status() { git status --porcelain --untracked-files=normal; }
swift_cmd="${BELLHOP_GATE_SWIFT:-swift}"
test_cmd="${BELLHOP_GATE_TEST:-scripts/test.sh}"
gh_cmd="${BELLHOP_GATE_GH:-gh}"

# The output directory is decided before anything is created, so a refusal leaves nothing behind. It must be
# new or empty, or old logs, renders and builds would pass for new ones. With --post-status it must also be
# outside the checkout, because logs inside it would count as changes.
# nearest_dir DIR prints the nearest existing ancestor of DIR as a physical path. It fails if that is not a
# directory or a `.` or `..` comes below it, since mkdir's target is then unclear.
nearest_dir() {
  local p="$1" rest=""
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  while [ ! -e "$p" ] && [ ! -L "$p" ]; do rest="/${p##*/}$rest"; p="${p%/*}"; [ -n "$p" ] || p=/; done
  [ -d "$p" ] || return 1
  case "$rest/" in */./*|*/../*) return 1 ;; esac
  (cd -P "$p" && pwd -P)
}
# Is the existing directory $1 the checkout, or somewhere below it? Compared by identity at every level,
# so a symlink, or a differently cased spelling on a case-insensitive volume, cannot hide it.
inside_checkout() {
  local d="$1"
  while :; do
    [ "$d" -ef . ] && return 0
    [ "$d" = / ] && return 1
    d="${d%/*}"; [ -n "$d" ] || d=/
  done
}
# Sets tree_known, tree and head, and refuses a checkout or output directory that cannot be used. It creates
# nothing.
preflight() {
  if tree="$(tree_status)"; then tree_known=1; else tree_known=0; fi
  head="$(git rev-parse HEAD)" || {
    echo "could not read HEAD (git rev-parse HEAD failed): run the gate in a git checkout that has a commit" >&2
    exit 2; }
  if [ "$post_status" -eq 1 ]; then
    # If git cannot report the tree's state, the tree is not taken as clean.
    [ "$tree_known" -eq 1 ] || { echo "--post-status could not inspect the working tree (git status failed)" >&2; exit 2; }
    [ -z "$tree" ] || {
      echo "--post-status needs a clean tree (git status --porcelain must print nothing): a status describes one commit. Commit or remove the changes, then run again." >&2
      exit 2; }
  fi
  if [ -n "$out" ]; then
    if [ -e "$out" ] || [ -L "$out" ]; then
      [ -d "$out" ] || { echo "--out $out exists and is not a directory: use a new, empty directory" >&2; exit 2; }
      # -H follows a symlink given as --out; find prints the path, so a file named with a newline shows up.
      listing="$(find -H "$out" -mindepth 1 -maxdepth 1 -print -quit)" || {
        echo "--out $out cannot be read: use a new, empty directory" >&2; exit 2; }
      [ -z "$listing" ] || {
        echo "--out $out is not empty: use a new, empty directory (old logs and an old release build in it can hide warnings)" >&2
        exit 2; }
    fi
    anc="$(nearest_dir "$out")" || {
      echo "--out $out runs through something that is not a directory, or uses . or .. below what exists: use a new, empty directory" >&2
      exit 2; }
  else
    base="${TMPDIR:-/tmp}"
    [ -d "$base" ] || { echo "TMPDIR ($base) is not a directory, and no --out was given" >&2; exit 2; }
    anc="$(cd -P "$base" && pwd -P)"
  fi
  if [ "$post_status" -eq 1 ] && inside_checkout "$anc"; then
    if [ -n "$out" ]; then
      echo "--post-status needs --out outside the checkout (its logs would count as changes): $out" >&2
    else
      echo "--post-status needs TMPDIR outside the checkout (the output directory is made under it, and its logs would count as changes): $base" >&2
    fi
    exit 2
  fi
}

# bash cannot trap a signal that was ignored when it started, but 5.3 lets `trap - INT` give it the default
# action, so INT is then never reset. 3.2 lists no ignored signal, hence a trap that is set and looked for.
trap ':' INT
case "$(trap -p INT)" in *"':'"*) int_ignored=0; trap - INT ;; *) int_ignored=1 ;; esac
reset_traps() {
  trap - HUP TERM
  [ "$int_ignored" -eq 1 ] || trap - INT
}

# The wait is in the background because bash holds a trap back while a foreground command runs. It is ended
# with TERM, since a background job of a script ignores SIGINT. A TERM that comes before the job has become
# the new program is lost, so it is sent until the job is gone.
slot_take="" slot_signal=0
stop_slot_wait() { # STATUS
  while kill -TERM "$slot_take" 2>/dev/null; do sleep 0.1 || true; done
  wait "$slot_take" 2>/dev/null || true
  exit "$1"
}
take_slot() {
  trap 'slot_signal=129' HUP
  trap 'slot_signal=130' INT
  trap 'slot_signal=143' TERM
  # take inherits the whole environment on purpose: it needs PATH for python3 and reads the slot variables.
  python3 -I scripts/build-slot.py take --for $$ --command "$slot_command" >/dev/null &
  slot_take=$!
  trap 'stop_slot_wait 129' HUP
  trap 'stop_slot_wait 130' INT
  trap 'stop_slot_wait 143' TERM
  [ "$slot_signal" -eq 0 ] || stop_slot_wait "$slot_signal"
  wait "$slot_take" || echo "build slots: not queueing, scripts/build-slot.py failed" >&2
  reset_traps
  export BELLHOP_BUILD_SLOT_HELD=1
}

# A long step is a background job, because bash holds a trap back while a foreground command runs. `set -m`
# leaves SIGINT in the step as the gate got it, where a plain background job would ignore it, and gives the step
# a process group of its own, which no Ctrl-C reaches: the gate passes every signal on as TERM.
step_pid="" step_group="" step_signal=0 listed=""
# Sets `listed`, a "PID START" line for each process to stop: the step's group, the children of ROOT, those
# listed before that still have the same start time (a pid can be reused), and every child of any of these.
# Never pid 0 or 1 or one in the gate's group. Fails, leaving `listed` as it was, when ps gives nothing.
list_step() { # [ROOT]
  local table found
  table="$(LC_ALL=C ps -axo pid=,ppid=,pgid=,lstart= 2>/dev/null)" && [ -n "$table" ] || return 1
  found="$(awk -v root="${1:-}" -v group="$step_group" -v gate="$$" '
    $1 == "-" { rows = 1; next }
    !rows { if (NF) was[$1] = $2 " " $3 " " $4 " " $5 " " $6; next }
    { pid[++n] = $1; parent[$1] = $2; pgrp[$1] = $3; start[$1] = $4 " " $5 " " $6 " " $7 " " $8 }
    END {
      do {
        more = 0
        for (i = 1; i <= n; i++) {
          p = pid[i]
          if (p in mark || p + 0 <= 1 || pgrp[p] == pgrp[gate]) continue
          if (pgrp[p] == group || parent[p] == root || parent[p] in mark || (p in was && was[p] == start[p])) {
            mark[p] = 1; more = 1; print p, start[p]
          }
        }
      } while (more)
    }' <<<"$listed"$'\n-\n'"$table")" || return 1
  listed="$found"
}
# One line, after about a second of tries, so that a stop that has to wait does not look dead.
note_wait() { # PID... (none: only the step's group is left)
  local pid alive="" names what="process group $step_group"
  tries=$((tries + 1))
  [ "$tries" -ge 10 ] && [ "$noted" -eq 0 ] || return 0
  if [ $# -eq 0 ]; then
    kill -0 -- "-$step_group" 2>/dev/null || return 0
  else
    # What has just ended is not waited for.
    for pid in "$@"; do ! kill -0 "$pid" 2>/dev/null || alive="$alive${alive:+,}$pid"; done
    [ -n "$alive" ] || return 0
    names="$(ps -o pid=,ucomm= -p "$alive" 2>/dev/null \
      | awk '{ pid = $1; sub(/^ *[0-9]+ +/, ""); sub(/ +$/, ""); printf "%s%s (%s)", sep, pid, $0; sep = ", " }')" || names=""
    what="${names:-$alive}"
  fi
  noted=1
  # In a subshell: Ctrl-C can end the reader of stderr first, and the SIGPIPE must not end the gate, nor a
  # failed write leave anything buffered in this shell.
  (echo "gate.sh: still waiting for $what to end; any build slot stays held until then" >&3) 2>/dev/null || true
}
# SwiftPM starts compilers in process groups of their own, so the step's group is not all of it. They are
# listed while their parents live, and signalled only once the step has ended: a step that cleans up on TERM
# needs its children until then.
stop_step() { # STATUS
  local pid pids more unread=0 tries=0 noted=0
  trap '' HUP INT TERM
  listed=""
  list_step "$step_pid" || true
  kill -TERM "$step_pid" 2>/dev/null || true
  # Polled before the wait, so that a step that stays can be named, and listed on each pass, because a step can
  # start more while it stops. The sleep lets bash reap it.
  while kill -0 "$step_pid" 2>/dev/null; do
    list_step "$step_pid" || true
    note_wait "$step_pid"
    sleep 0.1 || true
  done
  wait "$step_pid" 2>/dev/null || true
  while :; do
    more=0 pids=""
    # An empty group's number can pass to an unrelated group, so once seen empty it is not used again.
    [ -z "$step_group" ] || kill -0 -- "-$step_group" 2>/dev/null || step_group=""
    if list_step; then
      unread=0
      while read -r pid _; do case "$pid" in ''|*[!0-9]*|0*|1) ;; *) pids="$pids $pid" ;; esac; done <<<"$listed"
      # shellcheck disable=SC2086  # a list of pids
      [ -z "$pids" ] || { more=1; kill -TERM $pids 2>/dev/null || true; }
    elif [ "$unread" -lt 50 ]; then
      # Without start times a listed pid cannot be told from a reused one, so none is signalled. The tries are
      # counted so that a ps that keeps failing cannot hold the gate.
      while read -r pid _; do
        case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
        ! kill -0 "$pid" 2>/dev/null || pids="$pids $pid"
      done <<<"$listed"
      [ -z "$pids" ] || { more=1; unread=$((unread + 1)); }
    fi
    if [ -n "$step_group" ]; then
      if kill -TERM -- "-$step_group" 2>/dev/null; then more=1; else step_group=""; fi
    fi
    [ "$more" -eq 1 ] || break
    # shellcheck disable=SC2086  # a list of pids
    note_wait $pids
    sleep 0.1 || true
  done
  exit "$1"
}
# Called with fd 3 as the gate's own stderr, for note_wait, because fd 2 is the step's log. Nothing that outlives
# the step may have it: a daemon that git starts, say, would keep the caller's stderr open.
run_step() { # COMMAND...: returns the command's exit status
  local self job status=0
  step_signal=0
  trap 'step_signal=129' HUP
  trap 'step_signal=130' INT
  trap 'step_signal=143' TERM
  set -m
  "$@" </dev/null 3>&- &
  step_pid=$! step_group=$!
  set +m
  # A TERM sent before the job has become the command is lost. Until then it has the gate's own command line.
  self="$(ps -o args= -p $$ 2>/dev/null)" || self=""
  while job="$(ps -o args= -p "$step_pid" 2>/dev/null)" && [ "$job" = "$self" ]; do sleep 0.01; done
  trap 'stop_step 129' HUP
  trap 'stop_step 130' INT
  trap 'stop_step 143' TERM
  [ "$step_signal" -eq 0 ] || stop_step "$step_signal"
  wait "$step_pid" || status=$?
  reset_traps
  return "$status"
}

# Once before the wait, so that a refusal is immediate, and again with the slot: the wait can be long.
preflight
take_slot
preflight
[ -n "$out" ] || out="$(mktemp -d "$base/bellhop-gate.XXXXXX")"
mkdir -p "$out"
# A `..` after a symlink means one directory to the shell and another to the kernel, so such a path is
# written out physically; any other keeps the spelling it was given.
case "$out/" in */../*) out="$(cd -P "$out" && pwd -P)" ;; *) out="$(cd "$out" && pwd)" ;; esac
read -r -a swiftpm <<<"${BELLHOP_SWIFTPM_FLAGS:-}"

dirty=""
if [ "$tree_known" -ne 1 ]; then dirty=" + working tree unknown (git status failed)"
elif [ -n "$tree" ]; then dirty=" + uncommitted changes"; fi
echo "Gate for $head$dirty; logs in $out"

# Records the result as the `local-gate` commit status on $head. Prints why and returns 1 when it cannot.
post_result() { # STATE DESCRIPTION
  local state="$1" description="$2" repo why
  # gh keeps the whole environment, unlike the test command: it needs GH_TOKEN or its config under the real
  # HOME. Nothing here prints the environment, only gh's error text. GitHub rejects descriptions over 140
  # characters, and test-gate.sh checks each one posted.
  if repo="$("$gh_cmd" repo view --json nameWithOwner --jq .nameWithOwner 2>"$out/gh-error.log")" \
     && "$gh_cmd" api -X POST "repos/$repo/statuses/$head" -f state="$state" -f context=local-gate \
          -f description="$description" >/dev/null 2>"$out/gh-error.log"; then
    echo "posted local-gate $state for ${head:0:7}"
    return 0
  fi
  why="$(sed -n '1,3p' "$out/gh-error.log" | tr '\n' ' ')"
  echo "FAIL could not post the local-gate $state status: ${why:-gh gave no reason}"
  return 1
}

# Ends the run for a failed step, first posting a failure with --post-status. A failed post is reported but
# never replaces the step's failure. STATUS is the command's exit status, if any.
fail_gate() { # STEP [STATUS]
  if [ "$post_status" -eq 1 ]; then
    # Ctrl-C or a kill says nothing about the commit, so it posts nothing and passes its status on.
    case "${2:-}" in 130|143) echo "interrupted (exit $2): not posting a status"; exit "$2" ;; esac
    post_result failure "gate.sh: $1" || true
  fi
  exit 1
}

echo "== release build (fresh build path)"
rc=0
run_step "$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} 3>&2 >"$out/release.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  tail -n 30 "$out/release.log"; echo "FAIL release build"; fail_gate "release build failed" "$rc"
fi
if grep -E 'warning: ' "$out/release.log" >"$out/warnings.txt"; then
  warnings="$(wc -l <"$out/warnings.txt" | tr -d ' ')"
  cat "$out/warnings.txt"; echo "FAIL $warnings release warning(s)"; fail_gate "release build has $warnings warning(s)"
fi
echo "ok   0 warnings"

count_line="" tests="" ran=0
for ((run = 1; run <= runs; run++)); do
  home="$out/run-$run/home"
  mkdir -p "$home/bellhop" "$home/codex"
  echo "== $test_cmd ($run of $runs), temp home $home"
  # BELLHOP_TEST_HOMES_PROVIDED tells test.sh to use these homes, kept under $out, instead of making its own.
  # -u: a floor or seam inherited from the caller must not weaken the gate's test run.
  rc=0
  run_step env -u BELLHOP_TEST_MIN_TESTS -u BELLHOP_TEST_SWIFT -u BELLHOP_TEST_STAGE_DIR \
      -u BELLHOP_TEST_MOUNT -u BELLHOP_TEST_DETACH -u BELLHOP_TEST_RM -u BELLHOP_TEST_BLOCKING_LIST \
      -u BELLHOP_BUILD_SLOTS_DIR -u BELLHOP_BUILD_SLOTS_REPORT_SECONDS -u BELLHOP_BUILD_SLOTS_NO_KQUEUE \
      BELLHOP_TEST_HOMES_PROVIDED=1 HOME="$home" CFFIXED_USER_HOME="$home" BELLHOP_HOME="$home/bellhop" CODEX_HOME="$home/codex" \
      "$test_cmd" 3>&2 >"$out/test-$run.log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    tail -n 40 "$out/test-$run.log"; echo "FAIL $test_cmd run $run (log: $out/test-$run.log)"; fail_gate "tests failed (run $run of $runs)" "$rc"
  fi
  # The count in a passing line is up to 999,999,999, plain ("4683") or comma-grouped ("4,683"), with no
  # leading zero, so "0 tests" never counts. test.sh runs two processes, so the total is the sum of every such
  # line.
  count_lines="$(grep -Eo 'Test run with ([1-9][0-9]{0,8}|[1-9][0-9]{0,2}(,[0-9]{3}){1,2}) tests?[^.]*passed' "$out/test-$run.log" || true)"
  [ -n "$count_lines" ] || {
    tail -n 40 "$out/test-$run.log"
    echo "FAIL $test_cmd run $run printed no \"Test run with N tests ... passed\" line (log: $out/test-$run.log)"
    fail_gate "tests printed no pass count (run $run of $runs)"; }
  tests="" total=0 lines=0
  while IFS= read -r line; do
    echo "ok   $line"
    n="${line#Test run with }"; n="${n%% *}"
    count_line="$line"; tests="$n"; total=$((total + 10#${n//,/})); lines=$((lines + 1))
  done <<<"$count_lines"
  # One line is shown as printed; several are added up.
  [ "$lines" -eq 1 ] || tests="$total"
  ran=$((ran + 1))
done

echo "== snapshots"
rc=0
bin="$("$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} --show-bin-path)" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "FAIL could not find the release binary (swift build --show-bin-path)"; fail_gate "snapshot render failed (no release binary)" "$rc"
fi
shots="$out/snapshots"
# Only ever `--snapshot DIR`: any other launch starts a second live island.
rc=0
run_step "$bin/Bellhop" --snapshot "$shots" 3>&2 >"$out/snapshots.log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  tail -n 20 "$out/snapshots.log"; echo "FAIL snapshot render (log: $out/snapshots.log)"; fail_gate "snapshot render failed" "$rc"
fi
pngs() { find "$1" -maxdepth 1 -name '*.png' -exec basename {} \; | sort; }
[ -d "$shots" ] || { echo "FAIL snapshot render produced no PNGs (it made no $shots)"; fail_gate "snapshot render produced no PNGs"; }
pngs "$shots" >"$out/rendered.txt"
[ -s "$out/rendered.txt" ] || { echo "FAIL snapshot render produced no PNGs"; fail_gate "snapshot render produced no PNGs"; }
[ -d docs/screens ] || { echo "FAIL docs/screens is missing, so the renders cannot be compared"; fail_gate "docs/screens is missing"; }
pngs docs/screens >"$out/committed.txt"
echo "$(wc -l <"$out/rendered.txt" | tr -d ' ') images rendered to $shots"
comm -23 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/NEW    /'
comm -13 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/STALE  /'
echo "Open the NEW images and every image the change could affect (see the bellhop-snapshots skill)."
# A pass vouches for the tests it counted, so at least one counted run has to exist.
{ [ "$ran" -ge 1 ] && [ -n "$count_line" ]; } || { echo "FAIL no test run reported a count"; fail_gate "no test run reported a count"; }
if [ "$post_status" -eq 1 ]; then
  # The status names $head, so `success` is posted only if the run left that commit checked out and clean.
  now="$(git rev-parse HEAD)" || {
    echo "FAIL could not read HEAD after the run (git rev-parse failed): not posting a status"; exit 1; }
  [ "$now" = "$head" ] || {
    echo "FAIL HEAD moved during the run (started on ${head:0:7}, now ${now:0:7}): not posting a status"; exit 1; }
  tree="$(tree_status)" || {
    echo "FAIL could not inspect the working tree after the run (git status failed): not posting a status"; exit 1; }
  [ -z "$tree" ] || {
    echo "FAIL the run left uncommitted changes: not posting a status"
    printf '%s\n' "$tree" | sed -n '1,5p' | sed 's/^/     /'
    exit 1; }
  # tests is the last run's count: N as printed (plain digits, or comma-grouped) for one count line,
  # plain digits for the sum of several.
  post_result success "gate.sh: release 0 warnings, $tests tests, snapshots rendered" || exit 1
fi
echo "PASS $head$dirty"
