#!/usr/bin/env bash
# Tests scripts/gate.sh with a fake swift, test command and gh: no build, no launch, never GitHub (stubs sit
# first on PATH, so a regression cannot reach the real gh or swift).
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
# The throwaway repo's commit must not pick up the owner's signing, hooks or identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
# Runs nested inside test.sh and gate.sh, which export these; gate.sh reads some of them.
unset BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS BELLHOP_TEST_SWIFT \
      BELLHOP_TEST_STAGE_DIR BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM BELLHOP_TEST_BLOCKING_LIST \
      BELLHOP_SWIFTPM_FLAGS BELLHOP_GATE_SWIFT BELLHOP_GATE_TEST BELLHOP_GATE_GH \
      BELLHOP_BUILD_SLOT_HELD BELLHOP_BUILD_SLOTS BELLHOP_BUILD_SLOTS_REPORT_SECONDS BELLHOP_BUILD_SLOTS_NO_KQUEUE \
      GITHUB_ACTIONS
cd "$(dirname "$0")/.."
SCRIPT="$PWD/scripts/gate.sh"
real_git="$(command -v git)"
interp=bash  # runs gate.sh; the regression checks below also run it under /bin/bash (3.2 on a Mac)

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-gate-tests.XXXXXXXX")"
legs=()  # process ids of the check groups that run side by side, each leading a process group
# Each group stops its gate and waits for it, and the gate waits for its fake step, which ends once the folder has
# gone. Both are tried again, because a signal can be lost just after a fork and a step can still be writing here.
# shellcheck disable=SC2329  # invoked through the EXIT trap
cleanup() {
  local pid try left
  trap '' HUP INT TERM
  for ((try = 0; try <= 100; try++)); do
    left=""
    for pid in ${legs[@]+"${legs[@]}"}; do
      kill -0 "$pid" 2>/dev/null || continue
      left="$left $pid"
      [ $((try % 10)) -ne 0 ] || kill -TERM -- "-$pid" 2>/dev/null || true
      [ "$try" -ne 100 ] || kill -KILL -- "-$pid" 2>/dev/null || true
    done
    if rm -rf "$dir" 2>/dev/null && [ -z "$left" ]; then break; fi
    sleep 0.1
  done
}
trap cleanup EXIT
dir="$(cd "$dir" && pwd)"  # same spelling as gate.sh prints (TMPDIR may end in a slash)
fakes="$dir/fakes"
mkdir -p "$fakes/bin" "$fakes/shim" "$fakes/gitshim" "$fakes/ps" "$fakes/listing"
# Every gate.sh run here queues in this directory, never for the slots real runs share.
export BELLHOP_BUILD_SLOTS_DIR="$dir/slots"
# Prints how many slots are held.
cat > "$fakes/held.py" <<'STUB'
import fcntl, os, sys
held = 0
for name in ("slot-1", "slot-2"):
    try:
        fd = os.open(os.path.join(sys.argv[1], name), os.O_RDWR)
    except OSError:
        continue
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        held += 1
    os.close(fd)
print(held)
STUB
# Takes both slots, makes the file it is given, and keeps them until it is killed or its parent is gone.
cat > "$fakes/hold.py" <<'STUB'
import fcntl, os, sys, time
os.makedirs(sys.argv[1], mode=0o700, exist_ok=True)
fds = [os.open(os.path.join(sys.argv[1], name), os.O_RDWR | os.O_CREAT, 0o600) for name in ("slot-1", "slot-2")]
for fd in fds:
    fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
parent = os.getppid()
while os.getppid() == parent:
    time.sleep(0.05)
STUB

# Sourced by the step that FAKE_HANG names. It notes a TERM in told and stays until let-go exists, as a step
# does while it stops or when it ignores TERM. With FAKE_HANG_LEAVES it ends on TERM at once and leaves a
# child in its group that stays instead. FAKE_HANG_TREE=ends ends on TERM at once. =own does so too, and has
# a driver and under it a compiler, each in a process group of its own, as SwiftPM does. =ordered has a child
# in its group and one outside, and on TERM waits for clean before it stops them itself, writing ordered if
# neither had a TERM by then. =after starts last, outside its group, on TERM and then waits for clean. With
# FAKE_HANG_GOES_ON the fake goes on with its work once let go.
cat > "$fakes/hang" <<'STUB'
hang_on() { while [ ! -e "$FAKE_DIR/let-go" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done; }
python3 -I -c 'import signal; print(signal.getsignal(signal.SIGINT) == signal.SIG_IGN)' > "$FAKE_DIR/int-ignored"
if { true >&3; } 2>/dev/null; then : > "$FAKE_DIR/fd3-open"; fi
up() { while [ ! -e "$FAKE_DIR/$1.up" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done; }
own() { python3 -I "$FAKE_DIR/fakes/grouped.py" "$FAKE_DIR/fakes/member" "$@" & }
if [ "${FAKE_HANG_TREE:-}" = ends ]; then
  trap 'echo TERM >> "$FAKE_DIR/told"; exit 143' TERM
elif [ "${FAKE_HANG_TREE:-}" = own ]; then
  own driver compiler
  up driver
  trap 'echo TERM >> "$FAKE_DIR/told"; exit 143' TERM
elif [ "${FAKE_HANG_TREE:-}" = ordered ]; then
  own apart
  "$FAKE_DIR/fakes/member" beside &
  up apart
  up beside
  clean_up() {
    echo TERM >> "$FAKE_DIR/told"
    while [ ! -e "$FAKE_DIR/clean" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done
    : > "$FAKE_DIR/apart-stop"
    : > "$FAKE_DIR/beside-stop"
    wait
    [ -s "$FAKE_DIR/apart-told" ] || [ -s "$FAKE_DIR/beside-told" ] || : > "$FAKE_DIR/ordered"
    exit 143
  }
  trap clean_up TERM
elif [ "${FAKE_HANG_TREE:-}" = after ]; then
  start_last() {
    echo TERM >> "$FAKE_DIR/told"
    own last
    while [ ! -e "$FAKE_DIR/clean" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done
    exit 143
  }
  trap start_last TERM
elif [ -n "${FAKE_HANG_LEAVES:-}" ]; then
  ( trap 'echo TERM >> "$FAKE_DIR/child-told"' TERM; : > "$FAKE_DIR/child-up"; hang_on ) &
  echo $! > "$FAKE_DIR/child.pid"
  while [ ! -e "$FAKE_DIR/child-up" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done
  trap 'echo TERM >> "$FAKE_DIR/told"; exit 143' TERM
else
  trap 'echo TERM >> "$FAKE_DIR/told"' TERM
fi
echo "$PPID" > "$FAKE_DIR/gate.pid"
echo $$ > "$FAKE_DIR/step.pid"
hang_on
[ -z "${FAKE_HANG_GOES_ON:-}" ] || return 0
exit 0
STUB

# member NAME [BELOW]: a process that a step starts, or a bystander. It notes each TERM in NAME-told and stays
# until let-go or NAME-stop exists. BELOW is a member it starts in a group of its own. The driver, told to stop,
# starts one more process, late, as a compiler driver may while it winds down.
cat > "$fakes/member" <<'STUB'
#!/bin/bash
name="$1" late=""
stay() { while [ ! -e "$FAKE_DIR/let-go" ] && [ ! -e "$FAKE_DIR/$name-stop" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done; }
on_term() {
  echo TERM >> "$FAKE_DIR/$name-told"
  [ "$name" = driver ] && [ -z "$late" ] || return 0
  # Ignored across the fork, so that a TERM before late has its own trap cannot end it unnoted.
  trap '' TERM
  ( trap 'echo TERM >> "$FAKE_DIR/late-told"' TERM; stay ) &
  late=$!
  echo "$late" > "$FAKE_DIR/late.pid"
  trap on_term TERM
}
trap on_term TERM
echo $$ > "$FAKE_DIR/$name.pid"
if [ -n "${2:-}" ]; then
  python3 -I "$FAKE_DIR/fakes/grouped.py" "$0" "$2" &
  while [ ! -e "$FAKE_DIR/$2.up" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done
fi
: > "$FAKE_DIR/$name.up"
stay
STUB
# Runs a command in a process group of its own, or in the group JOIN_GROUP names.
cat > "$fakes/grouped.py" <<'STUB'
import os, sys
os.setpgid(0, int(os.environ.pop("JOIN_GROUP", "0")))
os.execv(sys.argv[1], sys.argv[1:])
STUB
# Starts a command with SIGINT ignored.
cat > "$fakes/noint" <<'STUB'
#!/usr/bin/env perl
$SIG{INT} = "IGNORE";
exec @ARGV or die "exec: $!";
STUB
# Starts a command with a stderr that nothing reads.
cat > "$fakes/noread" <<'STUB'
#!/usr/bin/env perl
$SIG{PIPE} = "DEFAULT";
pipe(my $read, my $write) or die "pipe: $!";
close $read;
open(STDERR, ">&", $write) or die "dup: $!";
exec @ARGV or die "exec: $!";
STUB
# Read through BASH_ENV by the gate's bash. A group's number is free once the group is empty, so from the first
# signal that finds it empty, this stands for an unrelated group that now has the number: a later signal to it
# is noted in reused-told and goes nowhere.
cat > "$fakes/reused-group" <<'STUB'
kill() {
  local to="${!#}"
  case "$to" in
    -[0-9]*) if [ -e "$FAKE_DIR/empty$to" ]; then echo "$*" >> "$FAKE_DIR/reused-told"; return 0; fi
             builtin kill "$@" || { : > "$FAKE_DIR/empty$to"; return 1; } ;;
    *) builtin kill "$@" ;;
  esac
}
STUB
# Fake ps, used only under FAKE_PATH_PREFIX, for the listing with start times; every other call is the real ps.
# FAKE_PS=fails or empty: every listing does that. flaky or flaky-empty: the second to fourth do. The rest show
# the bystander in the first listing as a child of the step: with its real start time (same, then-fails,
# then-empty, where later listings fail or print nothing), or with another one (reused), as if the pid had
# passed to a new process since. regrouped: once the step's group was seen empty, they show the bystander in it.
# ghost: the first twelve listings have a child of the step that has already ended: no process can have its pid.
# real: every listing is the real one.
# heir: as ghost, and the later ones show the bystander, for as long as it lives, as a child of that one.
cat > "$fakes/listing/ps" <<'STUB'
#!/bin/bash
case "$*" in *lstart=*) ;; *) exec /bin/ps "$@" ;; esac
echo listing >> "$FAKE_DIR/listings.log"
n="$(wc -l < "$FAKE_DIR/listings.log" | tr -d ' ')"
case "$FAKE_PS" in
  fails) exit 1 ;;
  empty) exit 0 ;;
  real) exec /bin/ps "$@" ;;
  flaky*) if [ "$n" -lt 2 ] || [ "$n" -gt 4 ]; then exec /bin/ps "$@"; fi
          [ "$FAKE_PS" = flaky-empty ] || exit 1
          exit 0 ;;
  regrouped) [ -e "$FAKE_DIR/empty-$(cat "$FAKE_DIR/step.pid")" ] || exec /bin/ps "$@"
             /bin/ps "$@" | awk -v other="$(cat "$FAKE_DIR/bystander.pid")" -v step="$(cat "$FAKE_DIR/step.pid")" '
               $1 == other { $3 = step }
               { print }'
             exit 0 ;;
  heir) other="$(cat "$FAKE_DIR/bystander.pid")"
        /bin/ps "$@" | awk -v other="$other" -v heir="$([ "$n" -le 12 ] || echo 99999)" '
          $1 == other && heir { $2 = heir }
          { print }'
        if [ "$n" -le 12 ] || kill -0 "$other" 2>/dev/null; then
          echo "99999 $(cat "$FAKE_DIR/step.pid") 99999 Thu Jan  1 00:00:00 2026"
        fi
        exit 0 ;;
  ghost) /bin/ps "$@"
         [ "$n" -gt 12 ] || echo "99999 $(cat "$FAKE_DIR/step.pid") 99999 Thu Jan  1 00:00:00 2026"
         exit 0 ;;
esac
if [ "$n" -gt 1 ]; then
  case "$FAKE_PS" in then-fails) exit 1 ;; then-empty) exit 0 ;; *) exec /bin/ps "$@" ;; esac
fi
/bin/ps "$@" | awk -v other="$(cat "$FAKE_DIR/bystander.pid")" -v step="$(cat "$FAKE_DIR/step.pid")" -v how="$FAKE_PS" '
  $1 == other { $2 = step; if (how == "reused") { $4 = "Mon"; $5 = "Jan"; $6 = 1; $7 = "00:00:00"; $8 = 2001 } }
  { print }'
STUB

# Fake Bellhop: renders FAKE_SHOTS (space separated names) into the --snapshot dir, or fails. It exits
# FAKE_RENDER_EXIT when that is set, and exits 0 without making the directory when FAKE_RENDER_NO_DIR is.
cat > "$fakes/bin/Bellhop" <<'STUB'
#!/bin/bash
echo "Bellhop $*" >> "$FAKE_DIR/bellhop.log"
[ "${FAKE_HANG:-}" != render ] || . "$FAKE_DIR/fakes/hang"
[ "${1:-}" = --snapshot ] && [ -n "${2:-}" ] || { echo "launched without --snapshot DIR" >&2; exit 9; }
[ -z "${FAKE_RENDER_FAILS:-}" ] || { echo "render failed" >&2; exit 134; }
[ -z "${FAKE_RENDER_EXIT:-}" ] || exit "$FAKE_RENDER_EXIT"
[ -z "${FAKE_RENDER_NO_DIR:-}" ] || exit 0
mkdir -p "$2"
for n in $FAKE_SHOTS; do : > "$2/$n"; done
STUB
# Fake swift: logs its args. FAKE_BUILD_* and FAKE_BINPATH_* make `build` or --show-bin-path fail or warn.
# FAKE_BUILD_WARNS_ONCE warns only on the first build into a build path, as SwiftPM does.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/swift.log"
[ "${FAKE_HANG:-}" != build ] || . "$FAKE_DIR/fakes/hang"
[ -z "${FAKE_SLOT_PROBE:-}" ] || echo "build $(python3 -I "$FAKE_DIR/fakes/held.py" "$FAKE_DIR/slots")" >> "$FAKE_DIR/slot.log"
case " $* " in
  *" --show-bin-path "*) [ -z "${FAKE_BINPATH_EXIT:-}" ] || exit "$FAKE_BINPATH_EXIT"
                         [ -z "${FAKE_BINPATH_FAILS:-}" ] || { echo "error: no manifest" >&2; exit 1; }
                         echo "$FAKE_DIR/fakes/bin" ;;
  *) if [ -n "${FAKE_BUILD_WARNS_ONCE:-}" ]; then
       bp=""; prev=""; for a in "$@"; do [ "$prev" = --build-path ] && bp="$a"; prev="$a"; done
       if [ -n "$bp" ] && [ ! -e "$bp/compiled" ]; then
         mkdir -p "$bp"; : > "$bp/compiled"; echo "Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used"
       fi
     fi
     echo "${FAKE_BUILD_OUTPUT:-Build complete!}"; [ -z "${FAKE_BUILD_EXIT:-}" ] || exit "$FAKE_BUILD_EXIT"
     [ -z "${FAKE_BUILD_FAILS:-}" ] ;;
esac
STUB
# Fake test command: logs its homes and reports FAKE_TEST_COUNT tests (default 7). The other FAKE_TEST_*
# variables fail it, change its count line, or commit or leave files in a repo as a real run might.
cat > "$fakes/test.sh" <<'STUB'
#!/bin/bash
echo "HOME=$HOME BELLHOP_HOME=$BELLHOP_HOME CODEX_HOME=$CODEX_HOME CFFIXED_USER_HOME=$CFFIXED_USER_HOME PROVIDED=${BELLHOP_TEST_HOMES_PROVIDED:-} MIN=${BELLHOP_TEST_MIN_TESTS:-} SEAMS=${BELLHOP_TEST_SWIFT:-}${BELLHOP_TEST_STAGE_DIR:-}${BELLHOP_TEST_BLOCKING_LIST:-}" >> "$FAKE_DIR/test.log"
[ "${FAKE_HANG:-}" != test ] || . "$FAKE_DIR/fakes/hang"
echo "marker=${BELLHOP_BUILD_SLOT_HELD:-} slotseams=${BELLHOP_BUILD_SLOTS_DIR:-}${BELLHOP_BUILD_SLOTS_REPORT_SECONDS:-}${BELLHOP_BUILD_SLOTS_NO_KQUEUE:-}" >> "$FAKE_DIR/marker.log"
[ -z "${FAKE_SLOT_PROBE:-}" ] || echo "test $(python3 -I "$FAKE_DIR/fakes/held.py" "$FAKE_DIR/slots")" >> "$FAKE_DIR/slot.log"
[ -z "${FAKE_TEST_COMMIT_IN:-}" ] || git -C "$FAKE_TEST_COMMIT_IN" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m moved
if [ -n "${FAKE_TEST_LEAVE_FILE_IN:-}" ]; then
  i=1; while [ "$i" -le "${FAKE_TEST_LEAVE_COUNT:-1}" ]; do : > "$FAKE_TEST_LEAVE_FILE_IN/leftover-$i.txt"; i=$((i + 1)); done
fi
if [ -n "${FAKE_TEST_LINE:-}" ]; then printf '%s\n' "$FAKE_TEST_LINE"
elif [ -n "${FAKE_TEST_FAILED_COUNT:-}" ]; then echo "Test run with 7 tests in 2 suites failed after 0.1 seconds with 1 issue."
elif [ -z "${FAKE_TEST_NO_COUNT:-}" ]; then echo "Test run with ${FAKE_TEST_COUNT:-7} tests in 2 suites passed after 0.1 seconds."; fi
[ -z "${FAKE_TEST_EXIT:-}" ] || exit "$FAKE_TEST_EXIT"
[ "$(wc -l < "$FAKE_DIR/test.log" | tr -d ' ')" != "${FAKE_TEST_FAILS_ON_RUN:-0}" ] && [ -z "${FAKE_TEST_FAILS:-}" ]
STUB
# Fake gh: logs each call (its HOME and whether GH_TOKEN was set, never the token) and accepts only gate.sh's
# two calls in real syntax (repo view, and POST repos/OWNER/REPO/statuses/SHA), else exit 97. A call from
# outside the checkout under test ($FAKE_GH_CWD) exits 96, because the real gh names the repository from its
# working directory. The FAKE_GH_*_FAILS variables make it fail.
cat > "$fakes/gh" <<'STUB'
#!/bin/bash
if { true >&3; } 2>/dev/null; then : > "$FAKE_DIR/fd3-gh"; fi
echo "[HOME=$HOME GH_TOKEN=${GH_TOKEN:+set}] $*" >> "$FAKE_DIR/gh.log"
[ "$PWD" -ef "$FAKE_GH_CWD" ] || { echo "fake gh: called from $PWD, not from the checkout under test" >&2; exit 96; }
if [ "$*" = "repo view --json nameWithOwner --jq .nameWithOwner" ]; then
  [ -z "${FAKE_GH_SILENT_FAILS:-}" ] || exit 1
  [ -z "${FAKE_GH_REPO_FAILS:-}" ] || { echo "gh: HTTP 401: Bad credentials" >&2; exit 1; }
  echo example-owner/example-repo
  exit 0
fi
[ "${1:-}" = api ] || { echo "fake gh: unexpected arguments: $*" >&2; exit 97; }
shift
method="" endpoint="" state="" context="" description=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) [ $# -ge 2 ] || exit 97; method="$2"; shift 2 ;;
    -f) [ $# -ge 2 ] || exit 97
        case "$2" in
          state=*) state="${2#state=}" ;;
          context=*) context="${2#context=}" ;;
          description=*) description="${2#description=}" ;;
          *) echo "fake gh: unknown field $2" >&2; exit 97 ;;
        esac
        shift 2 ;;
    -*) echo "fake gh: unknown flag $1" >&2; exit 97 ;;
    *) [ -z "$endpoint" ] || exit 97; endpoint="$1"; shift ;;
  esac
done
case "$method $endpoint" in
  "POST repos/example-owner/example-repo/statuses/"?*) ;;
  *) echo "fake gh: unexpected api call: $method $endpoint" >&2; exit 97 ;;
esac
[ -n "$state" ] && [ -n "$context" ] && [ -n "$description" ] || { echo "fake gh: a field is missing" >&2; exit 97; }
if [ -n "${FAKE_GH_POST_FAILS:-}" ]; then
  echo '{"message":"Resource not accessible by personal access token"}'
  echo "gh: Resource not accessible by personal access token (HTTP 403)" >&2
  exit 1
fi
echo "$method $endpoint state=$state context=$context description=$description" >> "$FAKE_DIR/gh-posts.log"
echo '{"id":1}'
STUB
# Fake ps, used only under FAKE_PATH_PREFIX: one command line for every process until execd exists, then it
# fails.
cat > "$fakes/ps/ps" <<'STUB'
#!/bin/bash
[ ! -e "$FAKE_DIR/execd" ] || exit 1
echo ps >> "$FAKE_DIR/ps.log"
echo the-same-command-line
STUB
# Stubs named gh and swift, first on PATH: a run that falls through the seams fails here instead of reaching
# GitHub or a build, and is logged to leak.log (whole test) and leak-run.log (per run).
for tool in gh swift; do
  cat > "$fakes/shim/$tool" <<'STUB'
#!/bin/bash
echo "$(basename "$0") $*" | tee -a "$FAKE_DIR/leak.log" >> "$FAKE_DIR/leak-run.log"
exit 99
STUB
done
# Fake git (only under FAKE_PATH_PREFIX): the real one, except that `status` and `rev-parse` exit 128 from
# the FAKE_GIT_STATUS_FAILS_FROM-th (default 1) and FAKE_GIT_REVPARSE_FAILS_FROM-th (default never) call.
# Calls are logged in git-status.log and git-rev-parse.log.
cat > "$fakes/gitshim/git" <<'STUB'
#!/bin/bash
if { true >&3; } 2>/dev/null; then : > "$FAKE_DIR/fd3-git"; fi
case "${1:-}" in
  status) kind=status; from="${FAKE_GIT_STATUS_FAILS_FROM:-1}" ;;
  rev-parse) kind=rev-parse; from="${FAKE_GIT_REVPARSE_FAILS_FROM:-99999}" ;;
  *) kind="" ;;
esac
if [ -n "$kind" ]; then
  echo "$*" >> "$FAKE_DIR/git-$kind.log"
  if [ "$(wc -l < "$FAKE_DIR/git-$kind.log" | tr -d ' ')" -ge "$from" ]; then
    echo "fatal: unable to read the index (fake)" >&2; exit 128
  fi
fi
exec "$FAKE_REAL_GIT" "$@"
STUB
chmod +x "$fakes"/swift "$fakes"/test.sh "$fakes"/gh "$fakes"/bin/Bellhop "$fakes"/shim/* "$fakes"/gitshim/git "$fakes"/ps/ps \
  "$fakes"/member "$fakes"/noint "$fakes"/noread "$fakes"/listing/ps

fail=0
out=""
code=0

# gate ARGS...: gate.sh under $interp with the fakes and --out $dir/out (FAKE_NO_OUT leaves --out off).
# SEAM_SWIFT, SEAM_TEST and SEAM_GH replace a seam, and empty means unset.
gate() {
  local outarg
  outarg=(--out "$dir/out")
  [ -z "${FAKE_NO_OUT:-}" ] || outarg=()
  FAKE_DIR="$dir" FAKE_SHOTS="${FAKE_SHOTS-0-idle-notch.png zz-brand-new.png}" \
    FAKE_GH_CWD="$(dirname "$SCRIPT")/.." FAKE_REAL_GIT="$real_git" \
    BELLHOP_GATE_SWIFT="${SEAM_SWIFT-$fakes/swift}" BELLHOP_GATE_TEST="${SEAM_TEST-$fakes/test.sh}" \
    BELLHOP_GATE_GH="${SEAM_GH-$fakes/gh}" \
    PATH="$fakes/shim:${FAKE_PATH_PREFIX:+$FAKE_PATH_PREFIX:}$PATH" \
    ${GATE_EXEC:-} "$interp" "$SCRIPT" ${outarg[@]+"${outarg[@]}"} "$@"
}
fresh() {
  rm -rf "$dir/out" "$dir"/{swift.log,test.log,bellhop.log,gh.log,gh-posts.log,git-status.log,git-rev-parse.log,leak-run.log,marker.log,slot.log}
}
# run ARGS...: fresh state, then gate, with its output in $out and its status in $code.
run() {
  fresh
  code=0
  out="$(gate "$@" 2>&1)" || code=$?
}

check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $(head -n 12 <<<"$out")"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
ran_tests() { if [ -f "$dir/test.log" ]; then wc -l < "$dir/test.log" | tr -d ' '; else echo 0; fi; }
gh_calls() { if [ -f "$dir/gh.log" ]; then wc -l < "$dir/gh.log" | tr -d ' '; else echo 0; fi; }
gh_posts() { if [ -f "$dir/gh-posts.log" ]; then wc -l < "$dir/gh-posts.log" | tr -d ' '; else echo 0; fi; }
# posted_as STATE DESCRIPTION: exactly one local-gate status for $sha, its description within 140 characters.
# shellcheck disable=SC2329
posted_as() {
  [ "$(gh_posts)" -eq 1 ] &&
    [ "$(cat "$dir/gh-posts.log")" = "POST repos/example-owner/example-repo/statuses/$sha state=$1 context=local-gate description=$2" ] &&
    [ "$(description_length)" -le 140 ]
}
# shellcheck disable=SC2329
description_length() { local d; d="$(sed -n 's/^.* description=//p' "$dir/gh-posts.log")"; echo "${#d}"; }
# shellcheck disable=SC2329
description_fits() { [ "$(description_length)" -gt 0 ] && [ "$(description_length)" -le 140 ]; }
# A run that stopped before building: no swift, test, render or gh call (fake or stub), and no output directory.
# shellcheck disable=SC2329
nothing_ran() { [ ! -e "$dir/swift.log" ] && [ ! -e "$dir/test.log" ] && [ ! -e "$dir/bellhop.log" ] && [ ! -e "$dir/gh.log" ] && [ ! -e "$dir/leak-run.log" ] && [ ! -e "$dir/out" ]; }
# No gh at all in this run: neither the fake nor the stub that stands in for the real one was called.
# shellcheck disable=SC2329
no_gh_reached() { [ ! -e "$dir/gh.log" ] && [ ! -e "$dir/leak-run.log" ]; }
# A refusal: exit 2, and nothing ran.
# shellcheck disable=SC2329
refused() { [ "$code" -eq 2 ] && nothing_ran; }
# shellcheck disable=SC2329
differs() { ! cmp -s "$1" "$2"; }
# A step cut short by a signal: the run exits with that status and never calls gh.
# shellcheck disable=SC2329
cut_short() { [ "$code" -eq "$1" ] && [ "$(gh_calls)" -eq 0 ]; }
# Every `git status` the run made asked for untracked files explicitly.
# shellcheck disable=SC2329
asks_for_untracked_normal() { [ -s "$dir/git-status.log" ] && ! grep -qv -e '^status --porcelain --untracked-files=normal$' "$dir/git-status.log"; }
# shellcheck disable=SC2016  # the inner shell expands it
bash_version() { "$1" -c 'echo "$BASH_VERSION"'; }

# The dirty flag in the header counts untracked files. gate.sh runs in a throwaway repo so the
# real checkout is never touched.
repo="$dir/repo"
mkdir -p "$repo/scripts" "$repo/docs/screens"
cp "$SCRIPT" scripts/build-slot.py "$repo/scripts/"
git -C "$repo" init -q -b main
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q -m init
SCRIPT="$repo/scripts/gate.sh"
run
check "a clean checkout has no dirty suffix" lacks "uncommitted changes"
: > "$repo/untracked.txt"
run
check "an untracked file marks the gate dirty" has "+ uncommitted changes"
rm "$repo/untracked.txt"
echo edit >> "$repo/scripts/gate.sh"
run
check "a tracked edit marks the gate dirty" has "+ uncommitted changes"
SCRIPT="$PWD/scripts/gate.sh"

run
check "all green exits 0" test "$code" -eq 0
check "all green prints PASS" has "PASS "
check "release build uses a fresh build path" grep -q -- "build -c release --build-path $dir/out/release-build" "$dir/swift.log"
check "tests run once" test "$(ran_tests)" -eq 1
check "tests run under a temp home" grep -q "HOME=$dir/out/run-1/home BELLHOP_HOME=$dir/out/run-1/home/bellhop CODEX_HOME=$dir/out/run-1/home/codex" "$dir/test.log"
check "the gate tells test.sh its homes are provided" grep -q "PROVIDED=1" "$dir/test.log"
check "the test count line is shown" has "ok   Test run with 7 tests in 2 suites passed"
check "app is launched only as --snapshot DIR" test "$(cat "$dir/bellhop.log")" = "Bellhop --snapshot $dir/out/snapshots"
check "a shot with no committed PNG is NEW" has "NEW    zz-brand-new.png"
check "a shot with a committed PNG is not NEW" lacks "NEW    0-idle-notch.png"
check "a committed PNG that was not rendered is STALE" has "STALE  1-collapsed.png"

FAKE_BUILD_OUTPUT="Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used" run
check "a release warning exits non-zero" test "$code" -ne 0
check "the warning is shown" has "variable 'x' was never used"
check "the warning fails the gate by name" has "FAIL 1 release warning(s)"
check "no tests run after a warning" test ! -e "$dir/test.log"

FAKE_BUILD_FAILS=1 run
check "a failed build exits non-zero" test "$code" -ne 0
check "a failed build says so" has "FAIL release build"
check "no tests run after a failed build" test ! -e "$dir/test.log"

FAKE_TEST_FAILS=1 run
check "a failing test run exits non-zero" test "$code" -ne 0
check "a failing test run says so" has "run 1 (log: "
check "no render after a failing test run" test ! -e "$dir/bellhop.log"

FAKE_TEST_NO_COUNT=1 run
check "a run with no test count exits non-zero" test "$code" -ne 0
check "a run with no test count says so" has "printed no \"Test run with N tests"
check "no render after a run with no test count" test ! -e "$dir/bellhop.log"
check "a run with no test count prints no ok line for the test step" test "$(grep -c '^ok   ' <<<"$out")" -eq 1
check "a run with no test count prints no ok line with a count" lacks "ok   Test run"

# The fake test command exits 0 here.
FAKE_TEST_FAILED_COUNT=1 run
check "a failed count line exits non-zero" test "$code" -ne 0
check "a failed count line prints no ok line for the test step" test "$(grep -c '^ok   ' <<<"$out")" -eq 1
check "no render after a failed count line" test ! -e "$dir/bellhop.log"

# A floor or seam inherited from the caller cannot weaken the gate's test run.
BELLHOP_TEST_MIN_TESTS=0 BELLHOP_TEST_SWIFT=/bin/true BELLHOP_TEST_STAGE_DIR=/nowhere BELLHOP_TEST_BLOCKING_LIST=/nowhere.txt run
check "an inherited test floor is not passed on" grep -q " MIN= " "$dir/test.log"
check "inherited test seams are not passed on" grep -q "SEAMS=\$" "$dir/test.log"

run --runs 2
check "--runs 2 runs the tests twice" test "$(ran_tests)" -eq 2
check "--runs 2 uses separate homes" grep -q "run-2/home" "$dir/test.log"

FAKE_RENDER_FAILS=1 run
check "a failed render exits non-zero" test "$code" -ne 0
check "a failed render says so" has "FAIL snapshot render"
FAKE_SHOTS="" run
check "a render with no images exits non-zero" test "$code" -ne 0
check "a render with no images says so" has "produced no PNGs"

BELLHOP_SWIFTPM_FLAGS=--disable-sandbox run
check "BELLHOP_SWIFTPM_FLAGS reaches the release build" grep -q -- 'build -c release .*--disable-sandbox' "$dir/swift.log"
check "BELLHOP_SWIFTPM_FLAGS reaches the bin path lookup" grep -q -- '--disable-sandbox --show-bin-path' "$dir/swift.log"

# The gate holds one build slot from before its release build, and the test run is told so.
# The holder goes just after gate.sh does, so wait for it. The cap only bounds a broken run.
# shellcheck disable=SC2329
slot_released() {
  local end=$((SECONDS + 120))
  until [ "$(python3 -I "$fakes/held.py" "$dir/slots")" = 0 ]; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
BELLHOP_BUILD_SLOTS_REPORT_SECONDS=9 BELLHOP_BUILD_SLOTS_NO_KQUEUE=1 FAKE_SLOT_PROBE=1 run --runs 2
check "a gate with the queue on exits 0" test "$code" -eq 0
check "one slot is held at the release build and at each test run" \
  test "$(sed -n '1p;/^test /p' "$dir/slot.log" | tr '\n' ',')" = "build 1,test 1,test 1,"
check "the test run is told a slot is held and gets no queue seam" \
  test "$(sort -u "$dir/marker.log")" = "marker=1 slotseams="
check "the gate releases its slot" slot_released
FAKE_TEST_FAILS=1 FAKE_SLOT_PROBE=1 run
check "a failing gate releases its slot" slot_released
BELLHOP_BUILD_SLOTS=off FAKE_SLOT_PROBE=1 run
check "BELLHOP_BUILD_SLOTS=off takes no slot" test "$(sed -n 1p "$dir/slot.log")" = "build 0"

run
check "a plain run never calls gh" test ! -e "$dir/gh.log"
FAKE_TEST_FAILS=1 run
check "a failing plain run never calls gh" test ! -e "$dir/gh.log"

# --post-status posts the result as the `local-gate` commit status. These runs use the throwaway repo,
# because a status needs a clean tree and the real checkout may not have one.
git -C "$repo" checkout -q -- scripts/gate.sh  # the dirty-flag checks above edited it
SCRIPT="$repo/scripts/gate.sh"
sha="$(git -C "$repo" rev-parse HEAD)"
passed="gate.sh: release 0 warnings, 7 tests, snapshots rendered"
check "the throwaway repo is clean for the --post-status runs" test -z "$(git -C "$repo" status --porcelain)"

run --post-status
check "--post-status on a green gate exits 0" test "$code" -eq 0
check "--post-status posts one success for the tested commit, as local-gate, with the test count" posted_as success "$passed"
check "--post-status says what it posted" has "posted local-gate success for ${sha:0:7}"
check "--post-status prints PASS only after the post" test "$(grep -B1 '^PASS ' <<<"$out" | head -n 1)" = "posted local-gate success for ${sha:0:7}"
check "--post-status description fits GitHub's 140 characters" description_fits
check "--post-status asks gh for the repository, then posts" test "$(gh_calls)" -eq 2
check "--post-status runs the same steps as a plain run" test "$(ran_tests)" -eq 1
FAKE_TEST_COUNT=3,129 run --post-status
check "--post-status reads the test count from the log, thousands comma included" posted_as success "gate.sh: release 0 warnings, 3,129 tests, snapshots rendered"
FAKE_TEST_COUNT=4683 run --post-status
check "--post-status reads a plain four-digit count, which is how Swift Testing prints it" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
GH_TOKEN=token-marker run --post-status
check "gh runs under the caller's HOME, not the test run's temp home" grep -qF "[HOME=$HOME " "$dir/gh.log"
check "gh keeps the caller's GH_TOKEN" grep -q "GH_TOKEN=set" "$dir/gh.log"
check "the token is never printed" lacks "token-marker"
run --runs 2 --post-status
check "--post-status with --runs 2 runs the tests twice" test "$(ran_tests)" -eq 2
check "--post-status with --runs 2 posts once, after both runs" posted_as success "$passed"
FAKE_TEST_FAILS=1 run --runs 100 --post-status
check "--runs 100 (three digits) is accepted: the first of 100 test runs is the one that fails" posted_as failure "gate.sh: tests failed (run 1 of 100)"
FAKE_TEST_FAILS=1 run --runs 999 --post-status
check "--runs 999 is accepted: the first of 999 test runs is the one that fails" posted_as failure "gate.sh: tests failed (run 1 of 999)"

FAKE_BUILD_FAILS=1 run --post-status
check "a failed build exits 1" test "$code" -eq 1
check "a failed build posts failure naming the build" posted_as failure "gate.sh: release build failed"
check "a failed build runs no tests" test ! -e "$dir/test.log"
FAKE_BUILD_OUTPUT="Sources/Bellhop/X.swift:1:1: warning: variable 'x' was never used" run --post-status
check "a release warning exits 1" test "$code" -eq 1
check "a release warning posts failure with the count" posted_as failure "gate.sh: release build has 1 warning(s)"
FAKE_TEST_FAILS=1 run --post-status
check "a failing test run exits 1" test "$code" -eq 1
check "a failing test run posts failure naming the tests" posted_as failure "gate.sh: tests failed (run 1 of 1)"
check "a failing test run is not a PASS" lacks "PASS "
check "a failing test run renders nothing" test ! -e "$dir/bellhop.log"
FAKE_TEST_FAILS_ON_RUN=2 run --runs 2 --post-status
check "a failure in run 2 of 2 exits 1" test "$code" -eq 1
check "a failure in run 2 of 2 posts only the failure, not a success for run 1" posted_as failure "gate.sh: tests failed (run 2 of 2)"
FAKE_TEST_NO_COUNT=1 run --post-status
check "a run with no test count exits 1" test "$code" -eq 1
check "a run with no test count posts failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
FAKE_RENDER_FAILS=1 run --post-status
check "a failed render exits 1" test "$code" -eq 1
check "a failed render posts failure naming the render" posted_as failure "gate.sh: snapshot render failed"
FAKE_SHOTS="" run --post-status
check "a render with no images exits 1" test "$code" -eq 1
check "a render with no images posts failure" posted_as failure "gate.sh: snapshot render produced no PNGs"
FAKE_TEST_EXIT=2 run --post-status
check "a test command that exits 2 is an ordinary failure: exit 1" test "$code" -eq 1
check "a test command that exits 2 posts failure" posted_as failure "gate.sh: tests failed (run 1 of 1)"

FAKE_BINPATH_FAILS=1 run --post-status
check "a failed bin path lookup exits 1" test "$code" -eq 1
check "a failed bin path lookup says so" has "FAIL could not find the release binary"
check "a failed bin path lookup posts failure" posted_as failure "gate.sh: snapshot render failed (no release binary)"
FAKE_RENDER_NO_DIR=1 run --post-status
check "a render that makes no output directory exits 1" test "$code" -eq 1
check "a render that makes no output directory says so" has "FAIL snapshot render produced no PNGs"
check "a render that makes no output directory shows no raw find error" lacks "find:"
check "a render that makes no output directory posts failure" posted_as failure "gate.sh: snapshot render produced no PNGs"
rmdir "$repo/docs/screens"
run --post-status
check "a missing docs/screens exits 1" test "$code" -eq 1
check "a missing docs/screens says so" has "FAIL docs/screens is missing"
check "a missing docs/screens shows no raw find error" lacks "find:"
check "a missing docs/screens posts failure" posted_as failure "gate.sh: docs/screens is missing"
run
check "a missing docs/screens fails a plain run the same way" test "$code" -eq 1
check "a missing docs/screens says so in a plain run" has "FAIL docs/screens is missing"
mkdir "$repo/docs/screens"

# An interrupted step (Ctrl-C or SIGTERM) says nothing about the commit: nothing is posted, and the
# run exits with the signal's status.
FAKE_TEST_EXIT=130 run --post-status
check "a test run cut short by Ctrl-C exits 130 and posts nothing" cut_short 130
check "a test run cut short by Ctrl-C says so" has "interrupted (exit 130): not posting a status"
check "a test run cut short by Ctrl-C is not a PASS" lacks "PASS "
FAKE_TEST_EXIT=143 run --post-status
check "a test run cut short by SIGTERM exits 143 and posts nothing" cut_short 143
FAKE_BUILD_EXIT=130 run --post-status
check "a build cut short exits 130 and posts nothing" cut_short 130
FAKE_RENDER_EXIT=143 run --post-status
check "a render cut short exits 143 and posts nothing" cut_short 143

FAKE_GH_POST_FAILS=1 GH_TOKEN=token-marker run --post-status
check "a post that fails on a green gate exits 1" test "$code" -eq 1
check "a post that fails says why" has "FAIL could not post the local-gate success status: gh: Resource not accessible by personal access token (HTTP 403)"
check "a post that fails is not a PASS" lacks "PASS "
check "a post that fails comes after every step ran" has "images rendered to"
check "a post that fails records no status" test "$(gh_posts)" -eq 0
check "a post that fails prints no token" lacks "token-marker"
FAKE_GH_REPO_FAILS=1 run --post-status
check "a failed repository lookup exits 1" test "$code" -eq 1
check "a failed repository lookup says why" has "FAIL could not post the local-gate success status: gh: HTTP 401: Bad credentials"
check "a failed repository lookup is not a PASS" lacks "PASS "
check "a failed repository lookup posts nothing" test "$(gh_posts)" -eq 0
FAKE_GH_SILENT_FAILS=1 run --post-status
check "a gh that fails silently exits 1" test "$code" -eq 1
check "a gh that fails silently still says it could not post" has "FAIL could not post the local-gate success status: gh gave no reason"
check "a gh that fails silently is not a PASS" lacks "PASS "
FAKE_TEST_FAILS=1 FAKE_GH_POST_FAILS=1 run --post-status
check "a post that fails on a red gate still exits 1" test "$code" -eq 1
check "a post that fails on a red gate keeps the failing step visible" has "run 1 (log: "
check "a post that fails on a red gate is reported too" has "FAIL could not post the local-gate failure status"

# The status names the commit the run started on, so `success` is posted only if the run left that
# commit checked out and clean. Otherwise no success is posted, gh is never called, and the run exits 1.
FAKE_TEST_COMMIT_IN="$repo" run --post-status
check "a run that moved HEAD exits 1" test "$code" -eq 1
check "a run that moved HEAD says so" has "FAIL HEAD moved during the run (started on ${sha:0:7}, now "
check "a run that moved HEAD posts nothing and never calls gh" test "$(gh_calls)" -eq 0
check "a run that moved HEAD is not a PASS" lacks "PASS "
check "a run that moved HEAD ran every step first" has "images rendered to"
git -C "$repo" reset -q --hard "$sha"
FAKE_TEST_LEAVE_FILE_IN="$repo" run --post-status
check "a run that left a new file exits 1" test "$code" -eq 1
check "a run that left a new file says so" has "FAIL the run left uncommitted changes"
check "a run that left a new file lists it" has "?? leftover-1.txt"
check "a run that left a new file posts nothing and never calls gh" test "$(gh_calls)" -eq 0
check "a run that left a new file is not a PASS" lacks "PASS "
check "a run that left a new file ran every step first" has "images rendered to"
rm -f "$repo"/leftover-*.txt
FAKE_TEST_LEAVE_FILE_IN="$repo" FAKE_TEST_LEAVE_COUNT=7 run --post-status
check "a run that left seven files lists the first five" test "$(grep -c '^     ?? leftover-' <<<"$out")" -eq 5
check "a run that left seven files does not list the sixth" lacks "leftover-6.txt"
rm -f "$repo"/leftover-*.txt
run --post-status
check "a run that changes nothing posts again" posted_as success "$passed"

# A status describes one clean commit: any porcelain output is refused (exit 2) before anything is built.
: > "$repo/untracked.txt"
run --post-status
check "an untracked file is refused with exit 2" test "$code" -eq 2
check "the refusal says why" has "--post-status needs a clean tree"
check "a refused run builds, tests, renders and posts nothing, and makes no output dir" nothing_ran
rm "$repo/untracked.txt"
echo "# edit" >> "$repo/scripts/gate.sh"
run --post-status
check "a tracked edit is refused with exit 2" test "$code" -eq 2
check "a tracked edit builds and posts nothing" nothing_ran
git -C "$repo" checkout -q -- scripts/gate.sh
: > "$repo/staged.txt"
git -C "$repo" add staged.txt
run --post-status
check "a staged change is refused with exit 2" test "$code" -eq 2
check "a staged change builds and posts nothing" nothing_ran
git -C "$repo" rm -q -f --cached staged.txt
rm "$repo/staged.txt"
run --post-status
check "the refusal clears once the tree is clean" test "$code" -eq 0

# A wait for a slot can be long, so what the gate vouches for is read once it has one. Another process holds
# both slots of a directory of its own while the checkout changes under a waiting gate.
busy="$dir/busy-slots"
holder=0
gate_pid=0
# Waits for a state. The cap only bounds a broken run.
# shellcheck disable=SC2329
until_true() { # CONDITION...
  local end=$((SECONDS + 120))
  while ! "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
# shellcheck disable=SC2329
gone() { ! kill -0 "$1" 2>/dev/null; }
# shellcheck disable=SC2329
waiting() { grep -q 'build slots: waiting for a slot' "$dir/bg.log" 2>/dev/null; }
# shellcheck disable=SC2329
queued_or_gone() { waiting || gone "$gate_pid"; }
free_slots() { kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; }
# start_gate ARGS...: as run, in the background, with both slots taken.
start_gate() {
  rm -f "$dir/held" "$dir/bg.log"
  fresh
  python3 -I "$fakes/hold.py" "$busy" "$dir/held" &
  holder=$!
  until_true test -e "$dir/held"
  BELLHOP_BUILD_SLOTS_DIR="$busy" gate "$@" >"$dir/bg.log" 2>&1 &
  gate_pid=$!
  until_true queued_or_gone || true
}
# Lets the gate go on, then sets $out and $code.
finish_gate() {
  free_slots
  code=0
  wait "$gate_pid" || code=$?
  out="$(cat "$dir/bg.log")"
}
move_head() { git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "during the wait"; }

start_gate --post-status
check "a gate with no free slot waits" waiting
check "and has made nothing while it waits" nothing_ran
move_head
new="$(git -C "$repo" rev-parse HEAD)"
finish_gate
check "a commit made during the wait is the one gated" has "Gate for $new"
check "that gate passes" test "$code" -eq 0
check "and posts for the commit it built" grep -q "statuses/$new state=success" "$dir/gh-posts.log"
git -C "$repo" reset -q --hard "$sha"

start_gate
move_head
new="$(git -C "$repo" rev-parse HEAD)"
: > "$repo/untracked.txt"
finish_gate
check "a plain run names the commit it built after a wait" has "PASS $new + uncommitted changes"
rm "$repo/untracked.txt"
git -C "$repo" reset -q --hard "$sha"

start_gate --post-status
: > "$repo/untracked.txt"
finish_gate
check "--post-status refuses a file made during the wait, before anything is built" refused
check "that refusal is the clean-tree one" has "--post-status needs a clean tree"
rm "$repo/untracked.txt"

start_gate
mkdir -p "$dir/out"
: > "$dir/out/old.log"
finish_gate
check "an --out filled during the wait is refused" test "$code" -eq 2
check "and nothing is built in it" test ! -e "$dir/swift.log"

# What can be refused at once is refused without waiting for a slot.
: > "$repo/untracked.txt"
start_gate --post-status
check "an unclean tree is refused while both slots are taken" until_true gone "$gate_pid"
finish_gate
check "without waiting for one" lacks "waiting for a slot"
check "with exit 2" refused
rm "$repo/untracked.txt"
start_gate --runs 0
check "a bad --runs is refused while both slots are taken" until_true gone "$gate_pid"
finish_gate
check "without waiting for one either" lacks "waiting for a slot"
: > "$dir/afile"
FAKE_NO_OUT=1 start_gate --out "$dir/afile"
check "a bad --out is refused while both slots are taken" until_true gone "$gate_pid"
finish_gate
check "without waiting for a slot" lacks "waiting for a slot"
rm "$dir/afile"

# Is this volume case-insensitive, as APFS is by default? Then the second mkdir fails.
mkdir "$dir/CaseProbe"
if mkdir "$dir/caseprobe" 2>/dev/null; then case_insensitive=0; rmdir "$dir/caseprobe"; else case_insensitive=1; fi
rmdir "$dir/CaseProbe"
if [ "$case_insensitive" -eq 1 ]; then
  echo "info the test volume is case-insensitive: the case-differing --out checks run"
else
  echo "info the test volume is case-sensitive: the case-differing --out checks are skipped"
fi

# A signal to the gate stops the step that is running, and the gate and its slot stay until that step has gone.
# Each step here says that it was told to stop and then stays until let go.
# shellcheck disable=SC2329
told_or_gone() { [ -s "$dir/$1" ] || gone "$gate_pid"; }
# shellcheck disable=SC2329
step_or_gone() { [ -s "$dir/step.pid" ] || gone "$gate_pid"; }
# shellcheck disable=SC2329
slot_is_held() { [ "$(python3 -I "$fakes/held.py" "$dir/slots")" = 1 ]; }
# What a step of this test sees: SIGINT ignored or not, as in the caller of the gate.
int_ignored="$(python3 -I -c 'import signal; print(signal.getsignal(signal.SIGINT) == signal.SIG_IGN)')"
# start_step STEP: the gate in a process group of its own, up to where its STEP is running.
start_step() {
  rm -f "$dir"/{told,child-told,child-up,child.pid,gate.pid,step.pid,let-go,int-ignored,bg.log,ps.log,execd}
  rm -f "$dir"/{driver,compiler,late,last,apart,beside,bystander}{.pid,.up,-told,-stop} "$dir"/{clean,ordered,listings.log}
  rm -f "$dir"/{reused-told,fd3-open} "$dir"/empty-*
  fresh
  set -m
  FAKE_HANG="$1" GATE_EXEC="${GATE_EXEC:-exec}" gate --post-status >"$dir/bg.log" 2>&1 &
  gate_pid=$!
  set +m
  until_true step_or_gone || true
}
# Lets the step end, then sets $out and $code. A gate that does not end is killed and reported as code 124.
finish_step() {
  : > "$dir/let-go"
  code=0
  if until_true gone "$gate_pid"; then
    wait "$gate_pid" || code=$?
  else
    kill -KILL "$gate_pid"; wait "$gate_pid" 2>/dev/null || true; code=124
  fi
  out="$(cat "$dir/bg.log")"
}
signal_checks() {
  local t="[$interp]" step spec sig want what
  local specs="TERM:143 HUP:129"
  [ "$int_ignored" = True ] || specs="INT:130 $specs"
  for step in build test render; do
    for spec in $specs; do
      sig="${spec%%:*}" want="${spec#*:}" what="$t SIG$sig during the $step"
      start_step "$step"
      # Ctrl-C signals the whole process group, the others only the gate.
      if [ "$sig" = INT ]; then kill -INT -- "-$gate_pid"; else kill "-$sig" "$gate_pid"; fi
      until_true told_or_gone told || true
      check "$what tells the step to stop" test -s "$dir/told"
      check "$what: the gate waits for the step" alive "$gate_pid"
      check "$what: the slot stays held while the step goes on" slot_is_held
      finish_step
      check "$what exits $want" test "$code" -eq "$want"
      check "$what: the step has gone with the gate" gone "$(cat "$dir/step.pid")"
      check "$what: the slot is released" slot_released
      check "$what posts nothing" test "$(gh_calls)" -eq 0
      check "$what: the step has SIGINT as the gate's caller does" test "$(cat "$dir/int-ignored")" = "$int_ignored"
      check "$what: the step gets no copy of the gate's stderr" test ! -e "$dir/fd3-open"
    done
  done

  FAKE_HANG_LEAVES=1 start_step build
  kill -TERM "$gate_pid"
  until_true told_or_gone child-told || true
  check "$t what a step leaves in its group is told to stop" test -s "$dir/child-told"
  check "$t the gate waits for it" alive "$gate_pid"
  check "$t with the slot held" slot_is_held
  finish_step
  check "$t and exits 143" test "$code" -eq 143
  check "$t once it has gone" until_true gone "$(cat "$dir/child.pid")"

  # A TERM sent to a job that has not yet become its command is lost, so the gate holds the signal until then.
  # This ps reports the same command line for every process until the file execd exists.
  FAKE_PATH_PREFIX="$fakes/ps" start_step build
  kill -TERM "$gate_pid"
  : > "$dir/ps.log"
  until_true asked_or_told || true
  check "$t the gate asks again whether the job is its command" asked
  check "$t and sends it nothing before" test ! -e "$dir/told"
  : > "$dir/execd"
  until_true told_or_gone told || true
  check "$t the held signal is sent once it is" test -s "$dir/told"
  finish_step
  check "$t and ends the gate with 143" test "$code" -eq 143
  : > "$dir/execd"
  FAKE_PATH_PREFIX="$fakes/ps" run
  check "$t a gate whose ps fails goes on" test "$code" -eq 0
  rm -f "$dir/execd"
}
# Are all of these members gone? One that never started is; the checks of what each was told cover that.
# shellcheck disable=SC2329
members_gone() {
  local m
  for m in "$@"; do [ ! -s "$dir/$m.pid" ] || gone "$(cat "$dir/$m.pid")" || return 1; done
}
member_alive() { [ -s "$dir/$1.pid" ] && alive "$(cat "$dir/$1.pid")"; }
lines_in() { if [ -f "$dir/$1" ]; then wc -l < "$dir/$1" | tr -d ' '; else echo 0; fi; }
# The gate sends the driver a TERM on each pass, so twenty of them mean that late has had its chance.
# shellcheck disable=SC2329
late_told_or_passed() { told_or_gone late-told || [ "$(lines_in driver-told)" -ge 20 ]; }
# A gate that has listed this often is not going to give up.
# shellcheck disable=SC2329
bystander_told_or_gate_settled() { told_or_gone bystander-told || [ "$(lines_in listings.log)" -ge 100 ]; }
# start_bystander NAME [GROUP]: a member that no step started.
start_bystander() {
  FAKE_DIR="$dir" JOIN_GROUP="${2:-0}" python3 -I "$fakes/grouped.py" "$fakes/member" "$1" >/dev/null 2>&1 &
  until_true test -e "$dir/$1.up"
}
# shellcheck disable=SC2329
last_up_or_gone() { [ -e "$dir/last.up" ] || gone "$gate_pid"; }
# One listing may have begun before last was there, two cannot. A gate that says it waits after a single listing
# does not list again while the step stops.
# shellcheck disable=SC2329
listed_twice_since() { # COUNT
  [ "$(lines_in listings.log)" -ge $(($1 + 2)) ] || gone "$gate_pid" \
    || { [ "$(lines_in listings.log)" -le 1 ] && said_or_gone; }
}
# What a step starts outside its process group ends with the gate too.
tree_checks() {
  local t="[$interp]" seen spec sig want what m mode
  local specs="TERM:143 HUP:129"
  [ "$int_ignored" = True ] || specs="INT:130 $specs"
  for spec in $specs; do
    sig="${spec%%:*}" want="${spec#*:}" what="$t SIG$sig during a build with compilers in their own groups"
    FAKE_HANG_TREE=own start_step build
    start_bystander bystander
    if [ "$sig" = INT ]; then kill -INT -- "-$gate_pid"; else kill "-$sig" "$gate_pid"; fi
    for m in driver compiler; do
      until_true told_or_gone "$m-told" || true
      check "$what: the $m is told to stop" test -s "$dir/$m-told"
    done
    until_true late_told_or_passed || true
    check "$what: what the driver starts once told is told too" test -s "$dir/late-told"
    check "$what: the gate waits for them" alive "$gate_pid"
    check "$what: with the slot held" slot_is_held
    finish_step
    check "$what exits $want" test "$code" -eq "$want"
    check "$what: they have gone" until_true members_gone driver compiler late
    check "$what: an unrelated process is not told" test ! -e "$dir/bystander-told"
    until_true members_gone bystander || true
  done

  what="$t a step that cleans up in order on TERM"
  FAKE_HANG_TREE=ordered start_step build
  kill -TERM "$gate_pid"
  until_true told_or_gone told || true
  check "$what: the gate waits while it does" alive "$gate_pid"
  : > "$dir/clean"
  until_true gone "$gate_pid" || true
  check "$what: nothing it started is signalled before it has ended" test -e "$dir/ordered"
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  until_true members_gone apart beside || true

  what="$t a process started while the step stops"
  FAKE_PS=real FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=after start_step build
  kill -TERM "$gate_pid"
  until_true last_up_or_gone || true
  seen="$(lines_in listings.log)"
  until_true listed_twice_since "$seen" || true
  check "$what is not signalled before the step has ended" test ! -e "$dir/last-told"
  : > "$dir/clean"
  until_true told_or_gone last-told || true
  check "$what is told to stop" test -s "$dir/last-told"
  check "$what: the gate waits for it" alive "$gate_pid"
  check "$what: with the slot held" slot_is_held
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  check "$what: it has gone" until_true members_gone last

  # The bystander stands for a process that has a pid the gate listed.
  what="$t a listed pid with the same start time"
  FAKE_PS=same FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=ends start_step build
  start_bystander bystander
  kill -TERM "$gate_pid"
  until_true told_or_gone bystander-told || true
  check "$what is told to stop" test -s "$dir/bystander-told"
  finish_step
  until_true members_gone bystander || true

  for mode in reused then-fails then-empty; do
    case "$mode" in
      reused) what="$t a listed pid that now has another start time" ;;
      then-fails) what="$t a listed pid when ps then fails" ;;
      then-empty) what="$t a listed pid when ps then prints nothing" ;;
    esac
    FAKE_PS="$mode" FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=ends start_step build
    start_bystander bystander
    kill -TERM "$gate_pid"
    until_true bystander_told_or_gate_settled || true
    check "$what is not signalled" test ! -e "$dir/bystander-told"
    check "$what does not hold the gate" gone "$gate_pid"
    check "$what is left running" member_alive bystander
    finish_step
    check "$what: the gate exits 143" test "$code" -eq 143
    until_true members_gone bystander || true
  done

  # The gate leads its process group here, so the bystander can join it.
  what="$t a listed process in the gate's own group"
  FAKE_PS=same FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=ends start_step build
  start_bystander bystander "$gate_pid"
  kill -TERM "$gate_pid"
  until_true told_or_gone bystander-told || true
  check "$what is not signalled" test ! -e "$dir/bystander-told"
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  until_true members_gone bystander || true

  for mode in flaky flaky-empty; do
    what="$t a ps that fails a few times"
    [ "$mode" = flaky ] || what="$t a ps that prints nothing a few times"
    FAKE_PS="$mode" FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=own start_step build
    kill -TERM "$gate_pid"
    until_true told_or_gone compiler-told || true
    check "$what: what was listed is still told to stop" test -s "$dir/compiler-told"
    check "$what: and the gate waits for it" alive "$gate_pid"
    finish_step
    check "$what: the gate exits 143" test "$code" -eq 143
    check "$what: it has gone" until_true members_gone driver compiler
  done

  for mode in fails empty; do
    what="$t a ps that $mode every time"
    [ "$mode" = fails ] || what="$t a ps that prints nothing every time"
    FAKE_PS="$mode" FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_LEAVES=1 start_step build
    kill -TERM "$gate_pid"
    until_true told_or_gone child-told || true
    check "$what: the step's group is still told to stop" test -s "$dir/child-told"
    check "$what: and the gate still waits for it" alive "$gate_pid"
    check "$what: with the slot held" slot_is_held
    finish_step
    check "$what: the gate exits 143" test "$code" -eq 143
    check "$what: the group has gone" until_true gone "$(cat "$dir/child.pid")"
  done
}
# shellcheck disable=SC2329
said_or_gone() { grep -q 'gate.sh: still waiting for' "$dir/bg.log" || gone "$gate_pid"; }
# The driver gets one TERM a pass, so this is well past the pass that has something to say.
# shellcheck disable=SC2329
many_passes() { [ "$(lines_in driver-told)" -ge 30 ] || gone "$gate_pid"; }
said_lines() { grep -c 'gate.sh: still waiting for' "$dir/bg.log" || true; }
# names MEMBER: the line on stderr names this member's pid, with its command.
# shellcheck disable=SC2329
names() { grep -Eq "still waiting for (.*, )?$(cat "$dir/$1.pid") \\([^ )]+\\).* to end; any build slot stays held until then\$" "$dir/bg.log"; }
# What a stop that has to wait says, and what cannot cut it short.
wait_checks() {
  local t="[$interp]" step what

  for step in build test render; do
    what="$t a second signal while the gate stops the $step"
    start_step "$step"
    kill -TERM "$gate_pid"
    until_true told_or_gone told || true
    kill -HUP "$gate_pid"
    [ "$int_ignored" = True ] || kill -INT "$gate_pid"
    until_true said_or_gone || true
    check "$what does not end the gate" alive "$gate_pid"
    check "$what: the slot stays held" slot_is_held
    check "$what: the step is not told again" test "$(lines_in told)" -eq 1
    check "$what: a step that stays is named" names step
    finish_step
    check "$what does not change the exit status" test "$code" -eq 143
  done

  what="$t a stop that leaves nothing behind"
  FAKE_HANG_TREE=ends start_step build
  kill -TERM "$gate_pid"
  until_true gone "$gate_pid" || true
  finish_step
  check "$what exits 143" test "$code" -eq 143
  check "$what says nothing about waiting" test "$(said_lines)" -eq 0

  what="$t a stop where the last process listed has just ended"
  FAKE_PS=ghost FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=ends start_step build
  kill -TERM "$gate_pid"
  until_true gone "$gate_pid" || true
  finish_step
  check "$what exits 143" test "$code" -eq 143
  check "$what had time for the line" test "$(lines_in listings.log)" -gt 12
  check "$what does not name it" test "$(said_lines)" -eq 0

  what="$t a process first listed after the line was due"
  FAKE_PS=heir FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=ends start_step build
  start_bystander bystander
  kill -TERM "$gate_pid"
  until_true said_or_gone || true
  check "$what is still named" names bystander
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  until_true members_gone bystander || true

  what="$t a step's group that has emptied"
  FAKE_PS=regrouped BASH_ENV="$fakes/reused-group" FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_TREE=own start_step build
  start_bystander bystander
  kill -TERM "$gate_pid"
  until_true many_passes || true
  check "$what: the gate still waits for what is outside it" alive "$gate_pid"
  check "$what was seen to be empty" test -e "$dir/empty-$(cat "$dir/step.pid")"
  check "$what: its number is not signalled again" test ! -e "$dir/reused-told"
  check "$what: nothing listed under that number later is signalled" test ! -e "$dir/bystander-told"
  check "$what: what stays is named, the driver" names driver
  check "$what: what stays is named, the compiler" names compiler
  check "$what: in one line, once" test "$(said_lines)" -eq 1
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  until_true members_gone driver compiler late bystander || true

  what="$t a stop when nothing reads stderr"
  GATE_EXEC="exec $fakes/noread" FAKE_HANG_TREE=own start_step build
  kill -TERM "$gate_pid"
  until_true many_passes || true
  check "$what does not end the gate" alive "$gate_pid"
  check "$what: the slot stays held" slot_is_held
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
  until_true members_gone driver compiler late || true

  what="$t a group that a ps which always fails cannot list"
  FAKE_PS=fails FAKE_PATH_PREFIX="$fakes/listing" FAKE_HANG_LEAVES=1 start_step build
  kill -TERM "$gate_pid"
  until_true said_or_gone || true
  check "$what is named by its number" grep -q "still waiting for process group $(cat "$dir/step.pid") to end;" "$dir/bg.log"
  finish_step
  check "$what: the gate exits 143" test "$code" -eq 143
}
# The copy of stderr that a step's stop writes to must reach nothing else, and need no open stderr.
stderr_checks() {
  local t="[$interp]"
  rm -f "$dir"/fd3-*
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99 run --post-status
  check "$t a run through the fake git and gh passes" test "$code" -eq 0 -a -s "$dir/gh.log" -a -s "$dir/git-status.log"
  check "$t git gets no copy of the gate's stderr" test ! -e "$dir/fd3-git"
  check "$t gh gets no copy of the gate's stderr" test ! -e "$dir/fd3-gh"
  fresh
  code=0
  out="$(gate --post-status 2>&-)" || code=$?
  check "$t the gate passes with its stderr closed" test "$code" -eq 0
  fresh
  code=0
  out="$(gate --runs 0 2>&-)" || code=$?
  check "$t with its stderr closed, the gate refuses as it does with it open" refused
  # Opening /dev/fd/2 fails for a file without write permission, as it does in a sandbox, and writing to it works.
  fresh
  code=0
  rm -f "$dir/no-open"
  { chmod 400 "$dir/no-open"; gate --runs 0; } >"$dir/no-open" 2>&1 || code=$?
  out="$(cat "$dir/no-open")"
  check "$t a stderr that cannot be opened again still gets the message" has "--runs needs a number from 1 to 999"
}
# A caller may start the gate with SIGINT ignored, as a shell does for a background job.
ignored_int_checks() {
  local step what
  for step in build test render; do
    what="[$interp] started with SIGINT ignored, a Ctrl-C during the $step"
    GATE_EXEC="exec $fakes/noint" FAKE_HANG_GOES_ON=1 start_step "$step"
    kill -INT -- "-$gate_pid"
    finish_step
    check "$what does not end the gate, which finishes" test "$code" -eq 0
    check "$what: it posts success" posted_as success "$passed"
    check "$what: the step is not told to stop" test ! -e "$dir/told"
    check "$what: the step ignores SIGINT too" test "$(cat "$dir/int-ignored")" = True
  done
}
# The gate handles a signal between two of its calls to ps, so three more calls mean that it has this one.
# shellcheck disable=SC2329
asked() { [ "$(wc -l < "$dir/ps.log" | tr -d ' ')" -ge 3 ]; }
# shellcheck disable=SC2329
asked_or_told() { asked || [ -e "$dir/told" ] || gone "$gate_pid"; }
# shellcheck disable=SC2329
alive() { kill -0 "$1" 2>/dev/null; }

# The guards must hold under macOS's bash 3.2 too, so the test names the interpreter that runs gate.sh.
regression_checks() {
  local t="[$interp]" v
  run --post-status
  check "$t --post-status posts one success for the tested commit" posted_as success "$passed"
  FAKE_TEST_FAILS=1 run --post-status
  check "$t a failing step exits 1 and posts failure" posted_as failure "gate.sh: tests failed (run 1 of 1)"
  check "$t a failing step exits 1" test "$code" -eq 1

  # --runs is 1 to 999 with no leading zero ("00" is no run, "08" breaks bash arithmetic). The test command
  # fails at once, so a missing check ends in the first run and not in a long loop.
  for v in 0 00 08 09 0000 010 1000 99999999999999999999; do
    FAKE_TEST_FAILS=1 run --runs "$v"
    check "$t --runs $v is a usage error that builds nothing" refused
    check "$t --runs $v says what it accepts" has "--runs needs a number from 1 to 999"
    FAKE_TEST_FAILS=1 run --runs "$v" --post-status
    check "$t --runs $v with --post-status is refused and posts nothing" refused
  done

  # A git that cannot say whether the tree is clean is not a clean tree.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=1 run --post-status
  check "$t a git status that fails before the run is refused with exit 2" refused
  check "$t a git status that fails before the run says so" has "--post-status could not inspect the working tree (git status failed)"
  # The checkout is read before the wait for a slot and again with it, so the read after the run is the third.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=2 run --post-status
  check "$t a git status that fails once the slot is held is refused with exit 2" refused
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=3 run --post-status
  check "$t a git status that fails after the run exits 1" test "$code" -eq 1
  check "$t a git status that fails after the run says so" has "FAIL could not inspect the working tree after the run"
  check "$t a git status that fails after the run posts nothing and never calls gh" test "$(gh_calls)" -eq 0
  check "$t a git status that fails after the run is not a PASS" lacks "PASS "
  check "$t a git status that fails after the run still ran every step" has "images rendered to"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=1 run
  check "$t a plain run goes on when git status fails" test "$code" -eq 0
  check "$t a plain run does not call the tree clean when git status fails" has "working tree unknown"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99 run --post-status
  check "$t every git status asks for untracked files explicitly" asks_for_untracked_normal
  git -C "$repo" config status.showUntrackedFiles no
  : > "$repo/untracked.txt"
  run --post-status
  check "$t status.showUntrackedFiles=no does not hide an untracked file" refused
  check "$t status.showUntrackedFiles=no still gets the clean-tree refusal" has "--post-status needs a clean tree"
  rm "$repo/untracked.txt"
  git -C "$repo" config --unset status.showUntrackedFiles

  SEAM_GH='' run --post-status
  check "$t both seams without the fake gh are refused before anything runs" refused
  check "$t the refusal names the test seams" has "test seams cannot be combined with a real status post"
  SEAM_GH='' SEAM_TEST='' run --post-status
  check "$t the swift seam alone is refused too" refused
  SEAM_GH='' SEAM_SWIFT='' run --post-status
  check "$t the test seam alone is refused too" refused
  SEAM_GH='' run
  check "$t without --post-status the seams are fine" test "$code" -eq 0
  check "$t without --post-status the seams reach no gh, fake or stub" no_gh_reached

  run --out ""
  check "$t --out with an empty value is a usage error" refused
  check "$t --out with an empty value says so" has "--out needs a directory"
  run --out --post-status
  check "$t --out does not swallow the next option as its directory" refused
  check "$t --out followed by an option says so" has "--out needs a directory"
  run --post-status --out "$repo/a/b/c"
  check "$t --post-status refuses an --out inside the checkout" refused
  check "$t --post-status says why" has "needs --out outside the checkout"
  check "$t a refusal inside the checkout creates nothing, not even a/b" test ! -e "$repo/a"
  ln -s "$repo" "$dir/linkrepo"
  run --post-status --out "$dir/linkrepo/gate-out"
  check "$t --post-status refuses an --out that reaches the checkout through a symlink" refused
  check "$t the symlinked --out creates nothing in the checkout" test ! -e "$repo/gate-out"
  mkdir "$repo/emptydir"
  run --post-status --out "$repo/emptydir"
  check "$t --post-status refuses an existing empty directory inside the checkout" refused
  check "$t that refusal names the checkout" has "needs --out outside the checkout"
  run --post-status --out "$dir/linkrepo/emptydir"
  check "$t --post-status refuses an existing empty directory inside the checkout through a symlink" refused
  rm -rf "$repo/emptydir"
  rm "$dir/linkrepo"
  if [ "$case_insensitive" -eq 1 ]; then
    run --post-status --out "$dir/REPO/gate-out"
    check "$t --post-status refuses an --out that spells the checkout's name in another case" refused
    check "$t the case-differing --out creates nothing in the checkout" test ! -e "$repo/gate-out"
  fi
  run --post-status --out "$repo-logs"
  check "$t an --out beside the checkout whose name starts like it is accepted" test "$code" -eq 0
  check "$t an --out beside the checkout is posted from" posted_as success "$passed"
  rm -rf "$repo-logs"
  run --out "$repo/gate-out"
  check "$t without --post-status an --out inside the checkout is allowed" test "$code" -eq 0
  rm -rf "$repo/gate-out"

  # --out must not exist yet, or be empty, with or without --post-status. SwiftPM warns only when it
  # compiles a file, so a rerun into the old release build would say "0 warnings".
  mkdir "$dir/used"; : > "$dir/used/old.log"
  run --out "$dir/used"
  check "$t an --out that holds files is refused" refused
  check "$t that refusal says to use a new, empty directory" has "use a new, empty directory"
  check "$t that refusal leaves the old files alone" test "$(ls -A "$dir/used")" = "old.log"
  run --post-status --out "$dir/used"
  check "$t an --out that holds files is refused with --post-status too" refused
  rm -rf "$dir/used"
  : > "$dir/afile"
  run --out "$dir/afile"
  check "$t an --out that is a file is refused" refused
  mkdir "$dir/empty"
  run --out "$dir/empty"
  check "$t an existing empty --out is accepted" test "$code" -eq 0
  rm -rf "$dir/empty"
  FAKE_BUILD_WARNS_ONCE=1 run --out "$dir/rerun"
  check "$t the first run into a new --out sees the compiler warning" test "$code" -eq 1
  check "$t the first run says so" has "FAIL 1 release warning(s)"
  FAKE_BUILD_WARNS_ONCE=1 run --out "$dir/rerun"
  check "$t a rerun into the same --out is refused, not passed with 0 warnings" refused
  rm -rf "$dir/rerun"

  # A path through a file, or one that uses .. below what exists, has no clear meaning: exit 2 and
  # nothing made. With no --out the default is made under TMPDIR, which gets the same care.
  run --out "$dir/afile/sub"
  check "$t an --out through a file is refused with exit 2" refused
  run --post-status --out "$dir/afile/sub"
  check "$t an --out through a file is refused with --post-status too" refused
  TMPDIR="$dir/afile" FAKE_NO_OUT=1 run
  check "$t a TMPDIR that is no directory is refused when no --out is given" refused
  rm -f "$dir/afile"
  run --out "$dir/missing/../elsewhere"
  check "$t an --out that uses .. below what exists is refused" refused
  check "$t that refusal makes nothing" test ! -e "$dir/missing"
  mkdir "$repo/tmpin"
  TMPDIR="$repo/tmpin" FAKE_NO_OUT=1 run --post-status
  check "$t --post-status refuses a TMPDIR inside the checkout when no --out is given" refused
  check "$t that refusal names TMPDIR" has "needs TMPDIR outside the checkout"
  check "$t that refusal does not talk about --out, which was not given" lacks "--out"
  check "$t that refusal creates nothing in it" test -z "$(ls -A "$repo/tmpin")"
  rm -rf "$repo/tmpin"
  mkdir "$dir/tmp"
  TMPDIR="$dir/tmp" FAKE_NO_OUT=1 run --post-status
  check "$t a default --out under a TMPDIR outside the checkout works" posted_as success "$passed"
  check "$t the default --out is made under TMPDIR" test "$(find "$dir/tmp" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq 1
  rm -rf "$dir/tmp"

  # A count is a positive number up to 999,999,999, plain ("4683") or comma-grouped ("4,683"). Anything else
  # fails the step: "0 tests" ran nothing, and a leading zero or a stray comma is no count.
  for v in 0 00 04683 0,000 ',' 1,2 1234,567 1234567890 12345678901234567890 1,234,567,890; do
    FAKE_TEST_COUNT="$v" run --post-status
    check "$t a test count of \"$v\" exits 1" test "$code" -eq 1
    check "$t a test count of \"$v\" posts failure, never success" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
  done
  FAKE_TEST_COUNT=0 run
  check "$t a plain run with 0 tests exits 1" test "$code" -eq 1
  check "$t a plain run with 0 tests is not a PASS" lacks "PASS "
  for v in 1 7 999 4683 2870 12345 999999999 4,683 1,000 999,999,999; do
    FAKE_TEST_COUNT="$v" run --post-status
    check "$t a test count of \"$v\" is accepted and posted as printed" posted_as success "gate.sh: release 0 warnings, $v tests, snapshots rendered"
  done
  # The line a real run prints, verbatim, with and without the check mark in front of it.
  FAKE_TEST_LINE='Test run with 4683 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t a real Swift Testing count line is a success whose description holds the count" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
  check "$t a real Swift Testing count line is shown as the ok line" has "ok   Test run with 4683 tests in 451 suites passed"
  FAKE_TEST_LINE=$'\xe2\x9c\x94 Test run with 4683 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t a real count line behind the check mark is a success too" posted_as success "gate.sh: release 0 warnings, 4683 tests, snapshots rendered"
  FAKE_TEST_LINE='Test run with 4683 tests in 451 suites failed after 12.345 seconds with 1 issue.' run --post-status
  check "$t a real failed count line posts failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"
  # test.sh runs swift test in two processes, so a run prints two count lines. The status carries their sum.
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites passed after 12.345 seconds.\nTest run with 615 tests in 46 suites passed after 16.362 seconds.' run --post-status
  check "$t two count lines post their sum" posted_as success "gate.sh: release 0 warnings, 5298 tests, snapshots rendered"
  check "$t two count lines show both ok lines" test "$(grep -c '^ok   Test run with ' <<<"$out")" -eq 2
  check "$t two count lines show the pass A line" has "ok   Test run with 4683 tests in 451 suites passed"
  check "$t two count lines show the pass B line" has "ok   Test run with 615 tests in 46 suites passed"
  FAKE_TEST_LINE=$'\xe2\x9c\x94 Test run with 3,129 tests in 451 suites passed after 12.345 seconds.\n\xe2\x9c\x94 Test run with 1,200 tests in 46 suites passed after 16.362 seconds.' run --post-status
  check "$t two comma-grouped count lines post their plain-digit sum" posted_as success "gate.sh: release 0 warnings, 4329 tests, snapshots rendered"
  FAKE_TEST_LINE='Test run with 3,129 tests in 451 suites passed after 12.345 seconds.' run --post-status
  check "$t one count line is still posted as printed" posted_as success "gate.sh: release 0 warnings, 3,129 tests, snapshots rendered"
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites passed after 12.345 seconds.\nTest run with 1 test in 1 suite passed after 0.1 seconds.' run --post-status
  check "$t a count line of one test is added too" posted_as success "gate.sh: release 0 warnings, 4684 tests, snapshots rendered"
  FAKE_TEST_LINE=$'Test run with 4683 tests in 451 suites failed after 12.345 seconds with 1 issue.\nTest run with 615 tests in 46 suites failed after 16.362 seconds with 1 issue.' run --post-status
  check "$t two failed count lines post failure" posted_as failure "gate.sh: tests printed no pass count (run 1 of 1)"

  FAKE_BINPATH_EXIT=130 run --post-status
  check "$t a bin path lookup cut short by Ctrl-C exits 130 and posts nothing" cut_short 130
  FAKE_BINPATH_EXIT=143 run --post-status
  check "$t a bin path lookup cut short by SIGTERM exits 143 and posts nothing" cut_short 143
  FAKE_BINPATH_FAILS=1 run --post-status
  check "$t a bin path lookup that fails posts failure" posted_as failure "gate.sh: snapshot render failed (no release binary)"

  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=2 run --post-status
  check "$t a git rev-parse that fails once the slot is held is refused with exit 2" refused
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=3 run --post-status
  check "$t a git rev-parse that fails after the run exits 1" test "$code" -eq 1
  check "$t a git rev-parse that fails after the run says so" has "FAIL could not read HEAD after the run"
  check "$t a git rev-parse that fails after the run posts nothing and never calls gh" test "$(gh_calls)" -eq 0
  check "$t a git rev-parse that fails after the run is not a PASS" lacks "PASS "
  check "$t a git rev-parse that fails after the run still ran every step" has "images rendered to"

  # HEAD is read before anything is made, so a HEAD that cannot be read is refused with exit 2 and
  # nothing left behind, with or without --post-status.
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --post-status
  check "$t a HEAD that cannot be read is refused with exit 2 before anything runs" refused
  check "$t that refusal says so" has "could not read HEAD"
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run
  check "$t a plain run refuses a HEAD that cannot be read too" refused
  FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --out "$dir/newout"
  check "$t that refusal makes no --out directory" test ! -e "$dir/newout"
  mkdir "$dir/tmp"
  TMPDIR="$dir/tmp" FAKE_NO_OUT=1 FAKE_PATH_PREFIX="$fakes/gitshim" FAKE_GIT_STATUS_FAILS_FROM=99999 FAKE_GIT_REVPARSE_FAILS_FROM=1 run --post-status
  check "$t that refusal makes no default output directory under TMPDIR" test -z "$(find "$dir/tmp" -mindepth 1 -print -quit)"
  rm -rf "$dir/tmp"

  # A symlink followed by .. leads somewhere else than the same text does read lexically. Containment is
  # judged where the kernel goes: below, lnk/../newd is $repo/newd, inside the checkout.
  mkdir "$repo/sub"
  ln -s "$repo/sub" "$dir/lnk"
  run --post-status --out "$dir/lnk/../newd"
  check "$t --post-status refuses an --out whose .. leads back into the checkout through a symlink" refused
  check "$t that refusal creates nothing in the checkout" test ! -e "$repo/newd"
  check "$t that refusal creates nothing beside the symlink either" test ! -e "$dir/newd"
  rm -rf "$dir/lnk" "$repo/newd" "$repo/sub"
  # The same for a TMPDIR spelled through a symlink and .., with the lexical twin ($dir/tmpx) present.
  mkdir -p "$repo/sub" "$repo/tmpx" "$dir/tmpx"
  ln -s "$repo/sub" "$dir/lnk"
  TMPDIR="$dir/lnk/../tmpx" FAKE_NO_OUT=1 run --post-status
  check "$t --post-status refuses a TMPDIR that leads into the checkout through a symlink and .." refused
  check "$t that refusal creates nothing in it" test -z "$(find "$repo/tmpx" -mindepth 1 -print -quit)"
  rm -rf "$dir/lnk" "$repo/sub" "$repo/tmpx" "$dir/tmpx"
  mkdir -p "$dir/outside/sub" "$dir/newd"  # newd beside the symlink is the lexical twin of outside/newd
  ln -s "$dir/outside/sub" "$dir/lnk"
  run --post-status --out "$dir/lnk/../newd"
  check "$t an --out whose .. leads out of the checkout through a symlink is accepted" posted_as success "$passed"
  check "$t its logs are where the kernel put them" test -d "$dir/outside/newd/run-1/home"
  check "$t its logs are not written into the lexical twin" test -z "$(find "$dir/newd" -mindepth 1 -print -quit)"
  rm -rf "$dir/lnk" "$dir/outside" "$dir/newd"

  # A directory holding only a file named with a newline is not empty, though $(ls -A) would say so.
  mkdir "$dir/nl"; : > "$dir/nl/"$'\n'
  run --out "$dir/nl"
  check "$t an --out holding only a file named with a newline is refused" refused
  check "$t that refusal says it is not empty" has "is not empty"
  rm -rf "$dir/nl"
  mkdir "$dir/full"; : > "$dir/full/old.log"; ln -s "$dir/full" "$dir/fulllink"
  run --out "$dir/fulllink"
  check "$t an --out that is a symlink to a directory holding files is refused" refused
  rm -rf "$dir/full" "$dir/fulllink"

}
interps=(bash)
if [ -x /bin/bash ]; then interps+=(/bin/bash); fi
echo "info regression checks run under: $(for b in "${interps[@]}"; do printf '%s (%s)  ' "$b" "$(bash_version "$b")"; done)"
for interp in "${interps[@]}"; do regression_checks; done

# The checks that signal a gate mostly wait, so each group runs at the same time as the others, in a folder of its
# own. Their results come out mixed, as they are ready, so that a slow group does not look like a silent hang. Job
# control leaves SIGINT as this test got it, where a plain background job would ignore it.
set -m
for interp in "${interps[@]}"; do
  for group in signal_checks tree_checks wait_checks stderr_checks ignored_int_checks; do
    leg="$dir/leg-${#legs[@]}"
    mkdir "$leg"
    ln -s "$fakes" "$leg/fakes"
    (
      trap - EXIT
      # shellcheck disable=SC2046  # a list of pids
      trap 'trap "" TERM; kill -TERM $(jobs -pr) 2>/dev/null; wait; exit 143' TERM
      dir="$leg" fail=0
      export BELLHOP_BUILD_SLOTS_DIR="$leg/slots"
      "$group"
      [ ! -e "$leg/leak.log" ] || check "[$interp] $group reached no real gh or swift" false
      : > "$leg/finished"
      exit "$fail"
    ) 2>&1 &
    legs+=("$!")
  done
done
set +m
started="${#legs[@]}"
for ((i = 0; i < started; i++)); do
  code=0
  wait "${legs[i]}" || code=$?
  unset "legs[i]"
  check "signal group $i ran to its end and passed" test "$code$([ -e "$dir/leg-$i/finished" ] || echo ,cut)" = 0
done
interp=bash

# Defence in depth: with the --runs check cut out of a copy of gate.sh, "--runs 00" skips the test
# stage, and the run still cannot pass or post success.
loose="$dir/loose"
mkdir -p "$loose/scripts" "$loose/docs/screens"
# shellcheck disable=SC2016  # a literal pattern: the line that starts `case "$runs" in`
grep -v '^case "\$runs" in' "$repo/scripts/gate.sh" > "$loose/scripts/gate.sh"
chmod +x "$loose/scripts/gate.sh"
check "the loosened copy of gate.sh really lacks the --runs check" differs "$repo/scripts/gate.sh" "$loose/scripts/gate.sh"
git -C "$loose" init -q -b main
git -C "$loose" add -A
git -C "$loose" -c user.name=t -c user.email=t@example.com commit -q -m init
SCRIPT="$loose/scripts/gate.sh"
repo_sha="$sha"
sha="$(git -C "$loose" rev-parse HEAD)"
for interp in "${interps[@]}"; do
  run --runs 00 --post-status
  check "[$interp] with the --runs check gone, zero test runs exits 1" test "$code" -eq 1
  check "[$interp] with the --runs check gone, zero test runs says so" has "FAIL no test run reported a count"
  check "[$interp] with the --runs check gone, zero test runs posts failure and never success" posted_as failure "gate.sh: no test run reported a count"
  check "[$interp] with the --runs check gone, no test runs" test ! -e "$dir/test.log"
  run --runs 00
  check "[$interp] with the --runs check gone, a plain run with zero test runs exits 1" test "$code" -eq 1
  check "[$interp] with the --runs check gone, a plain run with zero test runs is not a PASS" lacks "PASS "
done
interp=bash
SCRIPT="$repo/scripts/gate.sh"
sha="$repo_sha"

run --post-status --bogus
check "--post-status with an unknown option is a usage error" test "$code" -eq 2
check "the usage text lists --post-status" has "[--post-status]"
check "a usage error builds and posts nothing" nothing_ran
run --post-status --runs
check "--post-status with --runs but no value is a usage error" test "$code" -eq 2
check "--post-status with --runs but no value prints the usage" has "Usage: scripts/gate.sh"
run --post-status --out
check "--post-status with --out but no value is a usage error" test "$code" -eq 2
check "--post-status with --out but no value prints the usage" has "Usage: scripts/gate.sh"
SCRIPT="$PWD/scripts/gate.sh"
run --bogus
check "an unknown option is a usage error" test "$code" -eq 2
run --runs 0
check "--runs 0 is a usage error" test "$code" -eq 2
run --runs
check "--runs without a value is a usage error" test "$code" -eq 2

# The list a stop reads is captured text, so it is filtered where it is signalled. Everything here is a stub.
# shellcheck disable=SC2329  # the stubs are called by the function under test
stopped_with() { # LINE...
  ( eval "$(sed -n '/^stop_step() {/,/^}/p' scripts/gate.sh)"
    calls=0 rows="$(printf '%s\n' "$@")"
    list_step() { calls=$((calls + 1)); listed=""; [ "$calls" -ne 2 ] || listed="$rows"; }
    kill() { [ "$1" != -0 ] || return 1; printf '%s;' "$*"; }
    note_wait() { :; }
    # shellcheck disable=SC2034  # read by the function under test
    step_pid=4099998 step_group="" listed=""
    stop_step 0 )
}
check "a stop signals only whole numbers above 1" \
  test "$(stopped_with '0 x' '1 x' '-1 x' 'gate.sh: x' '4099999 x')" = "-TERM 4099998;-TERM 4099999;"

check "no run reached a real gh or swift" test ! -e "$dir/leak.log"

[ "$fail" -eq 0 ] && echo "gate tests passed"
exit "$fail"
