#!/usr/bin/env bash
# Tests scripts/build-slot.py, and how scripts/test.sh and scripts/gate.sh wait for it, with a temp lock
# directory and fakes: no build, no real suite, never the shared slots.
set -euo pipefail
cd "$(dirname "$0")/.."
# Runs nested inside test.sh and gate.sh, which hold a slot and export their own homes and seams; on a
# hosted runner GITHUB_ACTIONS would turn the queue off.
unset GITHUB_ACTIONS BELLHOP_BUILD_SLOTS BELLHOP_BUILD_SLOT_HELD BELLHOP_BUILD_SLOTS_REPORT_SECONDS \
      BELLHOP_BUILD_SLOTS_NO_KQUEUE BELLHOP_TEST_REAL_HOME BELLHOP_TEST_HOMES_PROVIDED BELLHOP_TEST_MIN_TESTS \
      BELLHOP_TEST_SWIFT BELLHOP_TEST_STAGE_DIR BELLHOP_TEST_MOUNT BELLHOP_TEST_DETACH BELLHOP_TEST_RM \
      BELLHOP_TEST_BLOCKING_LIST BELLHOP_SWIFTPM_FLAGS BELLHOP_GATE_SWIFT BELLHOP_GATE_TEST BELLHOP_GATE_GH

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-build-slot-tests.XXXXXXXX")"
dir="$(cd "$dir" && pwd -P)"
pids=()
# shellcheck disable=SC2329  # invoked by the trap
cleanup() {
  local p
  for p in ${pids[@]+"${pids[@]}"}; do kill -KILL "$p" 2>/dev/null || true; done
  rm -rf "$dir"
}
trap cleanup EXIT
export FAKE_DIR="$dir" BELLHOP_BUILD_SLOTS_DIR="$dir/slots" SLOT="$PWD/scripts/build-slot.py"
TEST_SH="$PWD/scripts/test.sh"
GATE_SH="$PWD/scripts/gate.sh"
mkdir -p "$dir/stages" "$dir/tmp"

fail=0
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; fail=1; fi
}
# Waits for a state. The cap only bounds a broken run, so it is far above what a loaded machine needs.
until_true() { # CONDITION...
  local end=$((SECONDS + 120))
  while ! "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.05
  done
}
# shellcheck disable=SC2329  # invoked through check
held() { # [DIR]: how many slots are locked
  python3 -I - "${1:-$BELLHOP_BUILD_SLOTS_DIR}" <<'PY'
import fcntl, os, sys
count = 0
for name in ("slot-1", "slot-2"):
    try:
        fd = os.open(os.path.join(sys.argv[1], name), os.O_RDWR)
    except OSError:
        continue
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        count += 1
    os.close(fd)
print(count)
PY
}
# shellcheck disable=SC2329  # the predicates are invoked through check and until_true
held_is() { [ "$(held)" -eq "$1" ]; }
# shellcheck disable=SC2329
gone() { ! kill -0 "$1" 2>/dev/null; }
# shellcheck disable=SC2329
alive() { kill -0 "$1" 2>/dev/null; }
# shellcheck disable=SC2329
has_slot() { [ -f "$dir/$1.done" ]; }
# shellcheck disable=SC2329
waiting() { grep -q 'build slots: waiting for a slot' "$dir/$1.err" 2>/dev/null; }
# shellcheck disable=SC2329
empty() { [ ! -s "$1" ]; }

# owner NAME: a process that takes a slot as test.sh does, notes that it has it, and stays. OWNER_ORPHAN
# leaves a child of its own behind; OWNER_IGNORES names a signal it ignores. Stubs are run with bash: macOS
# can take seconds to let a newly written file be executed.
cat > "$dir/owner" <<'STUB'
#!/bin/bash
[ -z "${OWNER_IGNORES:-}" ] || trap '' "$OWNER_IGNORES"
python3 -I "$SLOT" take --for $$ --command "owner $1" >"$FAKE_DIR/$1.holder"
[ -z "${OWNER_ORPHAN:-}" ] || { sleep 600 >/dev/null 2>&1 & echo $! >"$FAKE_DIR/$1.orphan"; }
: >"$FAKE_DIR/$1.done"
exec sleep 600
STUB
owner=0
start() { # NAME: sets $owner
  rm -f "$dir/$1".{holder,done,err,orphan}
  bash "$dir/owner" "$1" 2>"$dir/$1.err" &
  owner=$!
  pids+=("$owner")
}
stop() { kill -KILL "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# Two run, a third waits, and it goes on when one of them ends.
start a; a=$owner
start b; b=$owner
check "two takers get a slot" until_true has_slot a
check "the second taker too" until_true has_slot b
check "a taker that does not wait says nothing" empty "$dir/a.err"
check "take prints the holder's pid" grep -Eqx '[0-9]+' "$dir/a.holder"
check "the holder is alive" alive "$(cat "$dir/a.holder")"
check "two slots are held" held_is 2
check "the lock directory is private" test "$(python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$dir/slots")" = 0o700
start c; c=$owner
check "a third taker says at once that it waits" until_true waiting c
for name in a b; do
  pid="$a"; [ "$name" = a ] || pid="$b"
  check "the waiting line names holder $name: pid, command, directory and time" \
    grep -Eq "pid $pid \\(owner $name\\) in $PWD since [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}" "$dir/c.err"
done
check "the third taker has no slot" test ! -e "$dir/c.done"
# A fourth waits behind the third, in the order they came.
start d; d=$owner
check "a fourth taker waits" until_true waiting d
stop "$a"
check "the third taker goes on when a slot's owner ends" until_true has_slot c
check "the fourth taker still waits" test ! -e "$dir/d.done"
stop "$b"
check "the fourth taker goes on next" until_true has_slot d
stop "$c"
stop "$d"
check "SIGKILL of the owners frees both slots" until_true held_is 0

# The slot follows the owner, not what the owner started.
for kqueue in kqueue no-kqueue; do
  seam=""; [ "$kqueue" = kqueue ] || seam=1
  BELLHOP_BUILD_SLOTS_NO_KQUEUE="$seam" OWNER_ORPHAN=1 start e; e=$owner
  check "$kqueue: a taker gets a slot" until_true has_slot e
  orphan="$(cat "$dir/e.orphan")"; pids+=("$orphan")
  check "$kqueue: the slot is held while the owner lives" held_is 1
  stop "$e"
  check "$kqueue: an orphaned child of a killed owner does not keep the slot" until_true held_is 0
  check "$kqueue: the orphan was still there" alive "$orphan"
  check "$kqueue: the holder is gone" until_true gone "$(cat "$dir/e.holder")"
  kill -KILL "$orphan" 2>/dev/null || true
done

# A signal to the owner's process group ends the holder only with the owner.
set -m
OWNER_IGNORES=TERM start f; f=$owner
set +m
check "a taker in its own group gets a slot" until_true has_slot f
check "the holder is outside the owner's process group" \
  python3 -I -c 'import os,sys; sys.exit(os.getpgid(int(sys.argv[1])) == int(sys.argv[2]))' "$(cat "$dir/f.holder")" "$f"
kill -TERM -- "-$f"
check "the owner ignored the group's signal" alive "$f"
check "the holder survived it" alive "$(cat "$dir/f.holder")"
check "the slot is still held" held_is 1
stop "$f"
check "the slot is freed with the owner" until_true held_is 0

# The holder keeps nothing of the caller's open: $(...) returns and a pipe on another descriptor ends.
cat > "$dir/piped" <<'STUB'
#!/bin/bash
exec 7>"$FAKE_DIR/fd7"
out=$(exec python3 -I "$SLOT" take --for $$ 2>&1)
exec 7>&-
echo "$out" >"$FAKE_DIR/piped.out"
exec sleep 600
STUB
mkfifo "$dir/fd7"
{ cat "$dir/fd7" >/dev/null; : >"$dir/fd7.eof"; } &
pids+=("$!")
bash "$dir/piped" &
g=$!; pids+=("$g")
check "out=\$(take) returns while the holder lives" until_true test -s "$dir/piped.out"
check "the holder keeps no other descriptor of the caller open" until_true test -e "$dir/fd7.eof"
check "and it does hold the slot" held_is 1
stop "$g"
check "the slot is freed after the piped take" until_true held_is 0

# A long wait repeats its line.
start a; a=$owner
start b; b=$owner
until_true has_slot a; until_true has_slot b
BELLHOP_BUILD_SLOTS_REPORT_SECONDS=1 start c; c=$owner
# shellcheck disable=SC2329
said_twice() { [ "$(grep -c 'waiting for a slot' "$dir/c.err")" -ge 2 ]; }
check "a wait says again who holds the slots" until_true said_twice
stop "$c"

# A waiter whose owner is killed goes too, whether it waits for a slot or behind another waiter.
mkfifo "$dir/w1.pipe" "$dir/w2.pipe"
for w in w1 w2; do
  { cat "$dir/$w.pipe" >"$dir/$w.err"; : >"$dir/$w.eof"; } &
  pids+=("$!")
  bash "$dir/owner" "$w" 2>"$dir/$w.pipe" &
  eval "$w=\$!"
  pids+=("$!")
  until_true waiting "$w"
done
check "the waiter behind another waits" waiting w2
# shellcheck disable=SC2154  # set by eval
stop "$w2"
check "a queued waiter ends when its owner is killed" until_true test -e "$dir/w2.eof"
# shellcheck disable=SC2154
stop "$w1"
check "a polling waiter ends when its owner is killed" until_true test -e "$dir/w1.eof"

# Nothing queues, and the directory is not even made, when no slot is wanted. Both real slots are taken.
take() { # [ENV...]: a take by this script, its status in $code
  code=0
  env "$@" python3 -I "$SLOT" take --for $$ >"$dir/take.out" 2>"$dir/take.err" || code=$?
}
for off in GITHUB_ACTIONS=true BELLHOP_BUILD_SLOTS=off BELLHOP_BUILD_SLOT_HELD=1; do
  take "$off" BELLHOP_BUILD_SLOTS_DIR="$dir/never"
  check "$off: take returns at once" test "$code" -eq 0
  check "$off: no holder and no output" test ! -s "$dir/take.out" -a ! -s "$dir/take.err"
  check "$off: no lock directory is made" test ! -e "$dir/never"
done
stop "$a"
stop "$b"
until_true held_is 0

# A directory that cannot be used costs one line and never a run.
unusable() { # NAME DIR WHY
  take BELLHOP_BUILD_SLOTS_DIR="$2"
  check "$1: take carries on" test "$code" -eq 0
  check "$1: no holder" test ! -s "$dir/take.out"
  check "$1: one line says why" test "$(wc -l <"$dir/take.err" | tr -d ' ')" -eq 1
  check "$1: the line names the reason" grep -q "^build slots: not queueing, .*$3" "$dir/take.err"
}
: >"$dir/afile"
unusable "a directory that cannot be made" "$dir/afile/slots" "Not a directory"
unusable "a file in its place" "$dir/afile" "is not a directory"
mkdir "$dir/real"
ln -s "$dir/real" "$dir/link"
unusable "a symlinked directory" "$dir/link" "is a symlink"
check "nothing is made through the symlink" test -z "$(ls -A "$dir/real")"
if [ "$(id -u)" -ne 0 ]; then
  unusable "another user's directory" /usr "belongs to another user"
fi
mkdir "$dir/trap"
ln -s "$dir/trap-target" "$dir/trap/queue"
unusable "a symlinked lock file" "$dir/trap" "trap/queue"
check "the symlinked lock file's target is not made" test ! -e "$dir/trap-target"
mkdir -m 755 "$dir/open"
take BELLHOP_BUILD_SLOTS_DIR="$dir/open"
check "an open directory of one's own is closed to others" \
  test "$(python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$dir/open")" = 0o700

code=0
python3 -I "$SLOT" take --for 1 >"$dir/take.out" 2>"$dir/take.err" || code=$?
check "take for a process that did not start it is refused" test "$code" -eq 2
check "and takes nothing" test ! -s "$dir/take.out"
code=0
python3 -I "$SLOT" take --for nobody >/dev/null 2>&1 || code=$?
check "a pid that is not a number is a usage error" test "$code" -eq 2

# From here on, the scripts that wait. test.sh runs fake stages, with `true` for swift.
# A stage that runs test.sh again, as a suite under test.sh may.
cat > "$dir/stages/test-hook.sh" <<'STUB'
#!/bin/bash
[ -z "${FAKE_NESTED:-}" ] || FAKE_NESTED='' "$FAKE_NESTED" hook >"$FAKE_DIR/nested.log" 2>&1
STUB
: >"$dir/stages/test-task-hook.py"
for name in check-banned ci-workflows ci-changes; do : >"$dir/stages/test-$name.sh"; done
export BELLHOP_TEST_SWIFT=/usr/bin/true BELLHOP_TEST_STAGE_DIR="$dir/stages"

# Nested calls: one slot is taken by another run, so the inner test.sh could only get one by not queueing.
start a; a=$owner
until_true has_slot a
FAKE_NESTED="$TEST_SH" "$TEST_SH" hook >"$dir/outer.log" 2>&1 &
outer=$!; pids+=("$outer")
check "a run whose stage runs test.sh again finishes" until_true gone "$outer"
stop "$outer"
check "the nested run ran its stages" grep -q 'all stages passed' "$dir/nested.log"
check "the nested run did not wait" test "$(grep -c 'build slots:' "$dir/nested.log" || true)" -eq 0
check "the outer run frees its slot when it ends" until_true held_is 1

start b; b=$owner
until_true has_slot b
# Both slots are taken, so each of these finishes only by not waiting. They run at the same time.
GITHUB_ACTIONS=true "$TEST_SH" hook >"$dir/ci.log" 2>&1 &
ci=$!; pids+=("$ci")
"$TEST_SH" portable >"$dir/portable.log" 2>&1 &
p=$!; pids+=("$p")
BELLHOP_BUILD_SLOTS_DIR="$dir/link" "$TEST_SH" hook >"$dir/unusable.log" 2>&1 &
u=$!; pids+=("$u")
check "test.sh on a hosted runner does not queue" until_true gone "$ci"
stop "$ci"
check "and says nothing about slots" test "$(grep -c 'build slots:' "$dir/ci.log" || true)" -eq 0
check "test.sh portable does not queue" until_true gone "$p"
stop "$p"
check "and ran its stages" grep -q 'all stages passed' "$dir/portable.log"
check "test.sh goes on without a usable directory" until_true gone "$u"
stop "$u"
check "it says so in one line" test "$(grep -c 'build slots: not queueing' "$dir/unusable.log" || true)" -eq 1
check "and passes" grep -q 'all stages passed' "$dir/unusable.log"

# A signal to a script that waits: the script's own exit code, and no process or temp file left.
# shellcheck disable=SC2329
logged_wait() { grep -q 'build slots: waiting for a slot' "$dir/signal.log" 2>/dev/null; }
# shellcheck disable=SC2329  # invoked through check
no_waiter() { # PID
  local listing
  listing="$(ps -axo args=)" || return 1
  ! grep -q -- "build-slot.py take --for $1 " <<<"$listing"
}
specs="TERM:143 HUP:129"
if [ "$(bash -c 'kill -INT $$; echo ignored' 2>/dev/null)" = ignored ]; then
  echo "skip SIGINT cases: SIGINT is ignored in this environment"
else
  specs="INT:130 $specs"
fi
for script in test.sh gate.sh; do
  for spec in $specs; do
    sig="${spec%%:*}"
    want="${spec#*:}"
    rm -rf "$dir/signal.log" "$dir/gate-out"
    rm -f "$dir"/tmp/*
    set -m
    if [ "$script" = test.sh ]; then
      TMPDIR="$dir/tmp" "$TEST_SH" hook >"$dir/signal.log" 2>&1 &
    else
      BELLHOP_GATE_SWIFT=/usr/bin/true "$GATE_SH" --out "$dir/gate-out" >"$dir/signal.log" 2>&1 &
    fi
    waiter=$!; pids+=("$waiter")
    set +m
    check "$script waits for a slot (SIG$sig)" until_true logged_wait
    kill "-$sig" "$waiter"
    if until_true gone "$waiter"; then
      code=0
      wait "$waiter" || code=$?
    else
      stop "$waiter"
      code=none
    fi
    check "SIG$sig while $script waits exits $want" test "$code" = "$want"
    check "SIG$sig while $script waits leaves no waiting process" no_waiter "$waiter"
    check "SIG$sig while $script waits ran no build or stage" \
      test "$(grep -c -e '^== release build' -e '^== hook build' "$dir/signal.log" || true)" -eq 0
    [ "$script" != test.sh ] || check "SIG$sig while test.sh waits leaves no temp file" test -z "$(ls -A "$dir/tmp")"
  done
done
stop "$a"
stop "$b"
check "no slot is held at the end" until_true held_is 0

[ "$fail" -eq 0 ] && echo "build slot tests passed"
exit "$fail"
