#!/usr/bin/env bash
# Tests scripts/build-slot.py, and how scripts/test.sh and scripts/gate.sh wait for it, with a temp lock
# directory and fakes: no build, no real suite, never the shared slots.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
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
stopped=""  # the process group of a waiter under SIGSTOP
# shellcheck disable=SC2329  # invoked by the trap
cleanup() {
  local p
  [ -z "$stopped" ] || kill -KILL -- "-$stopped" 2>/dev/null || true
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
forget() { # PID: once it has been waited for, the number may be another process's
  local p kept=()
  for p in ${pids[@]+"${pids[@]}"}; do [ "$p" = "$1" ] || kept+=("$p"); done
  pids=(${kept[@]+"${kept[@]}"})
}
reap() { # PID: waits for a child and sets $code
  code=0
  wait "$1" 2>/dev/null || code=$?
  forget "$1"
}
start() { # NAME: sets $owner
  rm -f "$dir/$1".{holder,done,err,orphan}
  bash "$dir/owner" "$1" 2>"$dir/$1.err" &
  owner=$!
  pids+=("$owner")
}
stop() { kill -KILL "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; forget "$1"; }

# Two takes that overlap say nothing while there is a slot for each. The first is held just after its first
# lock, which makes the overlap certain and leaves nothing to which of two starts is faster.
cat > "$dir/paused-take.py" <<'PY'
import fcntl, os, runpy, sys, time
locked, go, script = sys.argv[1:4]
real = fcntl.flock
def flock(fd, mode):
    real(fd, mode)
    fcntl.flock = real
    open(locked, "w").close()
    parent = os.getppid()
    while not os.path.exists(go) and os.getppid() == parent:
        time.sleep(0.05)
fcntl.flock = flock
sys.argv = [script] + sys.argv[4:]
runpy.run_path(script, run_name="__main__")
PY
cat > "$dir/paused-owner" <<'STUB'
#!/bin/bash
python3 -I "$FAKE_DIR/paused-take.py" "$FAKE_DIR/p.locked" "$FAKE_DIR/p.go" "$SLOT" take --for $$ >"$FAKE_DIR/p.holder"
: >"$FAKE_DIR/p.done"
exec sleep 600
STUB
bash "$dir/paused-owner" 2>"$dir/p.err" &
p=$!; pids+=("$p")
check "a take reaches its first lock" until_true test -e "$dir/p.locked"
start a; a=$owner
check "a take that overlaps it gets the other slot" until_true has_slot a
check "and says nothing" empty "$dir/a.err"
: >"$dir/p.go"
check "the first take goes on" until_true has_slot p
check "and says nothing either" empty "$dir/p.err"
stop "$p"
stop "$a"
check "both slots are free again" until_true held_is 0

# Two run, a third waits, and it goes on when one of them ends.
start a; a=$owner
start b; b=$owner
check "two takers get a slot" until_true has_slot a
check "the second taker too" until_true has_slot b
check "a taker that does not wait says nothing" empty "$dir/a.err"
check "nor does the second" empty "$dir/b.err"
check "take prints the holder's pid" grep -Eqx '[0-9]+' "$dir/a.holder"
check "the holder is alive" alive "$(cat "$dir/a.holder")"
# A process in a worktree keeps scripts/worktree.sh from cleaning it.
check "the holder's working directory is not the caller's" \
  test "$(lsof -nP -a -p "$(cat "$dir/a.holder")" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" = /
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
start d; d=$owner
check "a fourth taker waits" until_true waiting d
# shellcheck disable=SC2329  # invoked through until_true
one_goes_on() { has_slot c || has_slot d; }
# shellcheck disable=SC2329  # invoked through check
not_both() { ! { has_slot c && has_slot d; }; }
stop "$a"
check "a waiting taker goes on when a slot's owner ends" until_true one_goes_on
check "the other still waits" not_both
stop "$b"
check "the other goes on when the second slot's owner ends" until_true has_slot c
check "so that both have had a slot" until_true has_slot d
stop "$c"
stop "$d"
check "SIGKILL of the owners frees both slots" until_true held_is 0

# A waiter that is stopped holds nothing up: the slots it waited for go to the next run.
start a; a=$owner
start b; b=$owner
until_true has_slot a; until_true has_slot b
set -m
start c; c=$owner
set +m
stopped="$c"
check "a taker waits before it is stopped" until_true waiting c
kill -STOP -- "-$c"
stop "$a"
stop "$b"
check "the slots are free while the waiter is stopped" until_true held_is 0
start d; d=$owner
check "a run goes ahead past a stopped waiter" until_true has_slot d
check "and says nothing about waiting" empty "$dir/d.err"
kill -KILL -- "-$c" 2>/dev/null || true
reap "$c"
stopped=""
stop "$d"
check "the slot is freed after it" until_true held_is 0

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
  until_true gone "$orphan"
  forget "$orphan"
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
fd7_reader=$!; pids+=("$fd7_reader")
bash "$dir/piped" &
g=$!; pids+=("$g")
check "out=\$(take) returns while the holder lives" until_true test -s "$dir/piped.out"
check "the holder keeps no other descriptor of the caller open" until_true test -e "$dir/fd7.eof"
check "and it does hold the slot" held_is 1
stop "$g"
reap "$fd7_reader"
check "the slot is freed after the piped take" until_true held_is 0

# A caller with its standard descriptors closed still gets a slot: a lock that landed on one of them would be
# replaced by the holder's /dev/null.
cat > "$dir/closed" <<'STUB'
#!/bin/bash
exec 0<&- 1>&- 2>&-
python3 -I "$SLOT" take --for $$
: >"$FAKE_DIR/closed.done"
exec sleep 600
STUB
bash "$dir/closed" &
h=$!; pids+=("$h")
check "a take with its standard descriptors closed returns" until_true has_slot closed
check "and holds a slot" held_is 1
stop "$h"
check "that slot is freed with its owner" until_true held_is 0

# A long wait repeats its line.
start a; a=$owner
start b; b=$owner
until_true has_slot a; until_true has_slot b
BELLHOP_BUILD_SLOTS_REPORT_SECONDS=1 start c; c=$owner
# shellcheck disable=SC2329
said_twice() { [ "$(grep -c 'waiting for a slot' "$dir/c.err")" -ge 2 ]; }
check "a wait says again who holds the slots" until_true said_twice
stop "$c"

# A waiter whose owner is killed goes too, each of them when there are several.
mkfifo "$dir/w1.pipe" "$dir/w2.pipe"
for w in w1 w2; do
  { cat "$dir/$w.pipe" >"$dir/$w.err"; : >"$dir/$w.eof"; } &
  eval "${w}_reader=\$!"
  pids+=("$!")
  bash "$dir/owner" "$w" 2>"$dir/$w.pipe" &
  eval "$w=\$!"
  pids+=("$!")
  until_true waiting "$w"
done
# shellcheck disable=SC2154  # set by eval
stop "$w2"
check "a second waiter ends when its owner is killed" until_true test -e "$dir/w2.eof"
# shellcheck disable=SC2154
stop "$w1"
check "the first waiter ends when its owner is killed" until_true test -e "$dir/w1.eof"
# shellcheck disable=SC2154
reap "$w1_reader"
# shellcheck disable=SC2154
reap "$w2_reader"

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
ln -s "$dir/trap-target" "$dir/trap/slot-1"
unusable "a symlinked lock file" "$dir/trap" "trap/slot-1"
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
# The third field is a signal ignored when the script starts, which the take inherits.
specs="TERM:143 HUP:129 HUP:129:TERM"
if [ "$(bash -c 'kill -INT $$; echo ignored' 2>/dev/null)" = ignored ]; then
  echo "skip SIGINT cases: SIGINT is ignored in this environment"
else
  specs="INT:130 $specs"
fi
for script in test.sh gate.sh; do
  for spec in $specs; do
    IFS=: read -r sig want ignore <<<"$spec"
    rm -rf "$dir/signal.log" "$dir/gate-out"
    rm -f "$dir"/tmp/*
    case_name="SIG$sig${ignore:+ with SIG$ignore ignored}"
    set -m
    (
      [ -z "$ignore" ] || trap '' "$ignore"
      if [ "$script" = test.sh ]; then
        TMPDIR="$dir/tmp" exec "$TEST_SH" hook
      else
        BELLHOP_GATE_SWIFT=/usr/bin/true BELLHOP_GATE_TEST=/usr/bin/false exec "$GATE_SH" --out "$dir/gate-out"
      fi
    ) >"$dir/signal.log" 2>&1 &
    waiter=$!; pids+=("$waiter")
    set +m
    check "$script waits for a slot ($case_name)" until_true logged_wait
    kill "-$sig" "$waiter"
    if until_true gone "$waiter"; then
      reap "$waiter"
    else
      stop "$waiter"
      code=none
    fi
    check "$case_name while $script waits exits $want" test "$code" = "$want"
    check "$case_name while $script waits leaves no waiting process" until_true no_waiter "$waiter"
    check "$case_name while $script waits ran no build or stage" \
      test "$(grep -c -e '^== release build' -e '^== hook build' "$dir/signal.log" || true)" -eq 0
    [ "$script" != test.sh ] || check "$case_name while test.sh waits leaves no temp file" test -z "$(ls -A "$dir/tmp")"
  done
done

# test.sh reads the blocking suite list before the wait, and again once it has a slot. This fake swift logs
# its arguments and reports a passing run.
cat > "$dir/listing-swift" <<'STUB'
#!/bin/bash
echo "$*" >>"$FAKE_DIR/swift.args"
echo "Test run with 1 tests in 1 suites passed after 0.1 seconds."
STUB
chmod +x "$dir/listing-swift"
listed() { # LOG: starts a unit run with the list $dir/suites, sets $u
  rm -f "$dir/swift.args"
  BELLHOP_TEST_SWIFT="$dir/listing-swift" BELLHOP_TEST_BLOCKING_LIST="$dir/suites" BELLHOP_TEST_MIN_TESTS=1 \
    "$TEST_SH" unit >"$dir/$1" 2>&1 &
  u=$!; pids+=("$u")
}
# shellcheck disable=SC2329  # invoked through until_true
list_waits() { grep -q 'build slots: waiting for a slot' "$dir/$1" 2>/dev/null || gone "$u"; }

echo 'not a suite' >"$dir/suites"
listed refused.log
check "a bad suite list is refused while both slots are taken" until_true gone "$u"
reap "$u"
check "with exit 2" test "$code" -eq 2
check "and without waiting" test "$(grep -c 'build slots:' "$dir/refused.log" || true)" -eq 0

echo Before >"$dir/suites"
listed broken.log
check "a unit run waits with a good list" until_true list_waits broken.log
echo 'not a suite' >"$dir/suites"
stop "$a"
check "a list broken during the wait ends the run" until_true gone "$u"
reap "$u"
check "with exit 2 too" test "$code" -eq 2
check "naming the line" grep -q '"not a suite" is not a Swift suite name' "$dir/broken.log"
check "before any swift run" test ! -e "$dir/swift.args"

start a; a=$owner
until_true has_slot a
echo Before >"$dir/suites"
listed changed.log
check "a unit run waits before the list changes" until_true list_waits changed.log
echo After >"$dir/suites"
stop "$a"
check "the run goes on" until_true gone "$u"
reap "$u"
check "and passes" test "$code" -eq 0
check "with the suites the list names after the wait" grep -q -- '--filter .*(After)' "$dir/swift.args"
check "and none that it named before" test "$(grep -c Before "$dir/swift.args" || true)" -eq 0
stop "$b"

# A take that cannot run never ends a run. This python3 fails for scripts/build-slot.py only.
mkdir "$dir/nopython"
printf '#!/bin/bash\ncase "$*" in *scripts/build-slot.py*) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v python3)" \
  >"$dir/nopython/python3"
chmod +x "$dir/nopython/python3"
code=0
PATH="$dir/nopython:$PATH" "$TEST_SH" hook >"$dir/nopython.log" 2>&1 || code=$?
check "test.sh passes when python3 cannot take a slot" test "$code" -eq 0
check "after saying so" grep -q 'build slots: not queueing, scripts/build-slot.py failed' "$dir/nopython.log"
check "and running its stages" grep -q 'all stages passed' "$dir/nopython.log"
code=0
PATH="$dir/nopython:$PATH" BELLHOP_GATE_SWIFT=/usr/bin/false BELLHOP_GATE_TEST=/usr/bin/false \
  "$GATE_SH" --out "$dir/nopython-out" >"$dir/nopython-gate.log" 2>&1 || code=$?
check "gate.sh says so too" grep -q 'build slots: not queueing, scripts/build-slot.py failed' "$dir/nopython-gate.log"
check "and goes on to its release build" grep -q '^FAIL release build' "$dir/nopython-gate.log"
check "whose failure is its exit status" test "$code" -eq 1

# The holder's pid may be another process's by the time the run ends, so nothing signals it. The stand-in for
# `take` prints the pid of a bystander, which must still be there to be killed here.
mkdir -p "$dir/reused/scripts"
cp "$TEST_SH" scripts/hang-guard.sh "$dir/reused/scripts/"
printf 'import os\nprint(os.environ["BYSTANDER"])\n' >"$dir/reused/scripts/build-slot.py"
sleep 600 &
bystander=$!; pids+=("$bystander")
code=0
BYSTANDER="$bystander" bash "$dir/reused/scripts/test.sh" hook >"$dir/reused.log" 2>&1 || code=$?
check "a run with a remembered holder passes" test "$code" -eq 0
kill -KILL "$bystander" 2>/dev/null || true
reap "$bystander"
check "test.sh signals no holder pid" test "$code" -eq 137

# A TERM that lands before the background job has become `take` is lost, so the scripts send it until the job
# is gone. This stand-in for `take` ignores the first one. /bin/bash is 3.2 on a Mac.
mkdir -p "$dir/stubborn/scripts"
cp "$TEST_SH" "$GATE_SH" "$dir/stubborn/scripts/"
cat > "$dir/stubborn/scripts/build-slot.py" <<'PY'
import os, signal, time
seen = []
def term(*_):
    if seen:
        os._exit(0)
    seen.append(True)
signal.signal(signal.SIGTERM, term)
with open(os.path.join(os.environ["FAKE_DIR"], "stubborn.ready"), "w") as ready:
    ready.write(str(os.getpid()))
parent = os.getppid()
while os.getppid() == parent:
    time.sleep(0.05)
PY
# gate.sh reads HEAD before it waits.
(
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  git -C "$dir/stubborn" init -q
  git -C "$dir/stubborn" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
)
for interp in bash /bin/bash; do
  for script in test.sh gate.sh; do
    rm -rf "$dir/stubborn.ready" "$dir/stubborn-out"
    if [ "$script" = test.sh ]; then
      TMPDIR="$dir/tmp" "$interp" "$dir/stubborn/scripts/test.sh" hook >"$dir/stubborn.log" 2>&1 &
    else
      BELLHOP_GATE_SWIFT=/usr/bin/true BELLHOP_GATE_TEST=/usr/bin/false \
        "$interp" "$dir/stubborn/scripts/gate.sh" --out "$dir/stubborn-out" >"$dir/stubborn.log" 2>&1 &
    fi
    waiter=$!; pids+=("$waiter")
    check "[$interp] $script waits on its take" until_true test -s "$dir/stubborn.ready"
    kill -TERM "$waiter"
    if until_true gone "$waiter"; then
      reap "$waiter"
    else
      stop "$waiter"
      code=none
    fi
    check "[$interp] $script sends TERM again when the first is lost, and exits 143" test "$code" = 143
    check "[$interp] $script leaves no take behind" until_true gone "$(cat "$dir/stubborn.ready")"
  done
done
check "no slot is held at the end" until_true held_is 0
check "nothing waited for is left for the cleanup to kill" test "${#pids[@]}" -eq 0

[ "$fail" -eq 0 ] && echo "build slot tests passed"
exit "$fail"
