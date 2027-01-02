#!/usr/bin/env bash
# Tests scripts/check-banned.sh against throwaway git repos, plus one run over this repo's own tree: no
# network and no user git config. Without git or perl it prints a counted SKIP, never a quiet pass.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
for tool in git perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP - $tool is not installed: check-banned tests did not run"
    echo "check-banned tests: 0 passed, 0 failed, 1 skipped"
    exit 0
  fi
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/check-banned.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-check-banned-tests.XXXXXXXX")"
# Checks still running after an early exit write here, so they end before it goes. Each leads a process group, so
# the command it is waiting for ends with it. TERM is sent again because one sent just after a check starts can
# be lost, and KILL after 5 s ends a check that ignores it.
# shellcheck disable=SC2329  # invoked through the EXIT trap
stop_checks() {
  local checks still targets pid try
  checks="$(jobs -p)"
  for ((try = 0; try <= 50; try++)); do
    still="" targets=""
    for pid in $checks; do
      # Only a whole number above 1: -1 is every process, and a message bash 3.2 could not write lands here.
      case "$pid" in ''|*[!0-9]*|0*|1) continue ;; esac
      if kill -0 -- "-$pid" 2>/dev/null; then
        still="$still $pid" targets="$targets -$pid"
      elif grep -qx "$pid" <<<"$(jobs -pr)"; then  # started, and not leading its group yet
        still="$still $pid" targets="$targets $pid"
      fi
    done
    [ -n "$still" ] || return 0
    checks="$still"
    # shellcheck disable=SC2086  # a list of pids
    if [ "$try" -eq 50 ]; then kill -KILL -- $targets 2>/dev/null || true
    elif [ $((try % 10)) -eq 0 ]; then kill -TERM -- $targets 2>/dev/null || true; fi
    sleep 0.1
  done
}
# shellcheck disable=SC2329
cleanup() {
  trap '' HUP INT TERM  # a second Ctrl-C must not cut this short
  stop_checks
  wait
  rm -rf "$TMP"
}
trap cleanup EXIT

PASS=0
FAIL=0
SKIPPED=0
n=0

# The check runs under /bin/bash (3.2), the bash on PATH and Homebrew's, in C and en_US.UTF-8, since bracket
# ranges and classes can collate by locale. One leg per distinct bash, and a missing leg is a counted SKIP.
SHELLS=()
seen_versions=" "
for candidate in /bin/bash "$(command -v bash)" /opt/homebrew/bin/bash /usr/local/bin/bash; do
  [ -x "$candidate" ] || continue
  version="$("$candidate" -c 'echo "$BASH_VERSION"' 2>/dev/null)" || continue
  case "$seen_versions" in *" $version "*) continue ;; esac
  seen_versions="$seen_versions$version "
  SHELLS+=("$candidate")
done
utf8_locale="$(locale -a 2>/dev/null | grep -iE '^en_US\.utf-?8$' | head -n 1 || true)"
LOCALES=(C)
[ -z "$utf8_locale" ] || LOCALES+=("$utf8_locale")
versions_seen="${seen_versions# }"
versions_seen="${versions_seen% }"
if [ "${#SHELLS[@]}" -lt 2 ]; then
  SKIPPED=$((SKIPPED + 1)); echo "SKIP - only one distinct bash version ($versions_seen): the bash 3.2 versus 5 leg of the matrix did not run"
fi
if [ -z "$utf8_locale" ]; then
  SKIPPED=$((SKIPPED + 1)); echo "SKIP - no en_US UTF-8 locale in \`locale -a\`: the UTF-8 leg of the matrix did not run"
fi
# run_check <dir or empty> <output file>: returns the first combination's exit code and reports any
# combination that differs. An empty dir runs the check with no argument (its default: this repo).
run_check() {
  local dir="$1" out="$2" sh loc rc first="" i
  local pids=() names=()
  # The combinations only read the repo, so they run at the same time, each with its own output file and, for
  # cleanup, its own process group. perl makes the group, because `set -m` now and then fails to on macOS.
  for sh in "${SHELLS[@]}"; do
    for loc in "${LOCALES[@]}"; do
      LC_ALL="$loc" perl -e 'setpgrp(0, 0); exec { $ARGV[0] } @ARGV or die "exec: $!"' \
        "$sh" "${CHECK_SCRIPT:-$CHECK}" ${dir:+"$dir"} >"$out.${#pids[@]}" 2>&1 &
      pids+=("$!")
      names+=("$sh with LC_ALL=$loc")
    done
  done
  for ((i = 0; i < ${#pids[@]}; i++)); do
    rc=0
    wait "${pids[i]}" || rc=$?
    if [ -z "$first" ]; then
      first="$rc"; cp "$out.$i" "$out"
    elif [ "$rc" != "$first" ]; then
      FAIL=$((FAIL + 1)); echo "FAIL - ${dir:-the real tree}: exit $rc under ${names[i]}, but $first under the first combination"
    fi
  done
  return "$first"
}

# Each combination in turn disagrees with the first: it must be named, and the output kept is the first one's.
# shellcheck disable=SC2016  # the fake expands these, not this script
echo 'me="$BASH_VERSION $LC_ALL"; echo "$me"; [ "$me" != "$DISAGREES" ]' >"$TMP/disagree.sh"
first_one=""
for sh in "${SHELLS[@]}"; do
  for loc in "${LOCALES[@]}"; do
    # shellcheck disable=SC2016
    this_one="$("$sh" -c 'echo "$BASH_VERSION"') $loc"
    if [ -z "$first_one" ]; then first_one="$this_one"; continue; fi
    report="$(export DISAGREES="$this_one"; CHECK_SCRIPT="$TMP/disagree.sh"; run_check "" "$TMP/out.disagree")" || true
    if [ "$report" = "FAIL - the real tree: exit 1 under $sh with LC_ALL=$loc, but 0 under the first combination" ] \
      && [ "$(cat "$TMP/out.disagree")" = "$first_one" ]; then
      PASS=$((PASS + 1)); echo "ok   - a disagreement under bash $this_one is reported"
    else
      FAIL=$((FAIL + 1)); echo "FAIL - a disagreement under bash $this_one: report '$report', output '$(cat "$TMP/out.disagree")'"
    fi
  done
done

# Ctrl-C stops checks that are still running. This script runs itself with a check that does not end, in a process
# group of its own, as a terminal would. perl restores an INT that the caller ignored.
if [ -z "${CHECK_SCRIPT:-}" ]; then
  combinations=$((${#SHELLS[@]} * ${#LOCALES[@]}))
  # start_stuck NAME: the check is NAME.sh. Returns once every combination has left a started.PID file.
  start_stuck() {
    mkdir "$TMP/$1" "$TMP/$1-tmp"
    set -m
    STUCK="$TMP/$1" CHECK_SCRIPT="$TMP/$1.sh" TMPDIR="$TMP/$1-tmp" \
      perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die' "$BASH" "$HERE/test-check-banned.sh" >/dev/null 2>&1 &
    stuck=$!
    set +m
    await_files "$TMP/$1/started.*"
  }
  await_files() { # GLOB: until every combination has made its file, or the script has ended
    until [ "$(compgen -G "$1" | wc -l)" -eq "$combinations" ] || ! kill -0 "$stuck" 2>/dev/null; do sleep 0.1; done
  }
  interrupt() { kill -INT -- "-$stuck" 2>/dev/null || true; }

  # The check waits for a command that ignores TERM and, if nothing stops it, leaves a file.
  cat >"$TMP/stuck.sh" <<'EOF'
perl -e '$SIG{TERM} = "IGNORE"; open(F, ">", "$ENV{STUCK}/started.$$"); sleep 60; open(F, ">", "$ENV{STUCK}/ran-on")'
exit 0
EOF
  start_stuck stuck
  interrupt
  rc=0
  wait "$stuck" || rc=$?
  left="$(ls "$TMP/stuck-tmp")"
  for file in "$TMP/stuck"/started.*; do
    while kill -0 "${file##*.}" 2>/dev/null; do sleep 0.1; done
  done
  # 130, or 129 from bash 3.2 when the signal ends its `wait`.
  if [ "$rc" -gt 128 ] && [ ! -e "$TMP/stuck/ran-on" ] && [ -z "$left" ]; then
    PASS=$((PASS + 1)); echo "ok   - Ctrl-C stops the checks that are running"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - Ctrl-C did not stop the running checks (exit $rc, left '$left')"
  fi

  # The check takes its time to stop, and a second Ctrl-C comes meanwhile. If nothing stops it, it ends once the
  # folder is gone or after 600 pauses, a few minutes at most.
  cat >"$TMP/slow.sh" <<'EOF'
tries=0
pause() { [ -d "$STUCK" ] && [ $((tries += 1)) -le 600 ] || exit 1; sleep 0.1; }
trap ': >"$STUCK/stopping.$$"; until [ -e "$STUCK/go" ]; do pause; done; exit 1' TERM
: >"$STUCK/started.$$"
while :; do pause; done
EOF
  start_stuck slow
  interrupt
  await_files "$TMP/slow/stopping.*"
  interrupt
  : >"$TMP/slow/go"
  wait "$stuck" || true
  stopping="$({ compgen -G "$TMP/slow/stopping.*" || true; } | wc -l)"
  left="$(ls "$TMP/slow-tmp")"
  if [ "$stopping" -eq "$combinations" ] && [ -z "$left" ]; then
    PASS=$((PASS + 1)); echo "ok   - a second Ctrl-C does not cut the cleanup short"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - a second Ctrl-C cut the cleanup short ($stopping checks told to stop, left '$left')"
  fi
else
  # Only one check: if the run that started this one is killed, nothing interrupts this one, and it must end soon.
  run_check "" "$TMP/out.fake" || true
  exit 1
fi

# The signal check (d) needs the one file that may signal, and every pinned file with its pinned lines:
# a missing file or line is a stale pin. Each baseline repo holds them, as the real tree does.
K=ki"ll"
MAYTERM='static func mayTerm(_ pid: Int32, own: Int32 = getpid()) -> Bool { pid > 1 && pid != own }'
GATE_BLOCK='static func gate(_ target: StopTarget, _ lookup: KernelLookup, uid: uid_t = getuid(),
ttyOf: (dev_t) -> String = SessionStop.deviceName,
pathOf: (Int32) -> String? = SessionStop.processPath) -> Gate {
switch lookup {
case .gone: return .gone
case .failed: return .unsure
case .found(let info):
if info.kp_proc.p_stat == SZOMB { return .gone }
if abs(startTime(info).timeIntervalSince(target.started)) > sameStartTolerance { return .gone }
guard info.kp_eproc.e_ucred.cr_uid == uid, !target.comm.isEmpty, !target.path.isEmpty,
ttyName(target.tty) != nil, ProcessTree.name(of: info) == target.comm,
ttyOf(info.kp_eproc.e_tdev) == target.tty, pathOf(target.pid) == target.path
else { return .unsure }
return .same
}
}'
DECIDE_BLOCK='static func decide(_ target: StopTarget, read: (Int32) -> KernelLookup = SessionStop.readKernel,
ttyOf: (dev_t) -> String = SessionStop.deviceName,
pathOf: (Int32) -> String? = SessionStop.processPath,
openFiles: (Int32) -> [String]? = { ProcessTree.checkedOpenFilePaths(of: $0) },
own: Int32 = getpid()) -> SignalDecision {
guard mayTerm(target.pid, own: own) else { return .refuse }
switch gate(target, read(target.pid), ttyOf: ttyOf, pathOf: pathOf) {
case .gone: return .gone
case .unsure: return .refuse
case .same: break
}
switch target.proof {
case .claude: break
case .codex(let thread):
guard let files = openFiles(target.pid), CodexTerminals.holdsOnlyRollout(of: thread, in: files) else { return .refuse }
}
return .send
}'
RESULT_FOR_BLOCK='static func result(for decision: SignalDecision) -> SignalResult? {
switch decision {
case .gone: return .gone
case .refuse: return .refused
case .send: return nil
}
}'
RESULT_KILL_BLOCK='static func result(ofKill returned: Int32, errno code: Int32) -> SignalResult {
if returned == 0 { return .sent }
return code == ESRCH ? .gone : .denied
}'
SIGNAL_BLOCK="static func liveSignal(_ target: StopTarget) -> SignalResult {
if let early = result(for: decide(target)) { return early }
let pid = target.pid
let sent = ${K}(pid, Darwin.SIGTERM)
return result(ofKill: sent, errno: errno)
}"
STOP_OK="$MAYTERM

$GATE_BLOCK

$DECIDE_BLOCK

$RESULT_FOR_BLOCK

$RESULT_KILL_BLOCK

$SIGNAL_BLOCK"
STOP=Sources/Bellhop/SessionStop.swift
PIN_STORE_TEXT="!(${K}(pid, 0) != 0 && errno == ESRCH)"
PIN_STATUS_TEXT="${K}(pid, 0) == 0 || errno == EPERM
while ${K} -0 \"\$1\" 2>/dev/null && [ \"\$i\" -lt \"\$4\" ]; do sleep \"\$5\"; i=\$((i + 1)); done"
PIN_SMART_TEXT="${K}(-pid, signal)"
RUN_PINS="if process.isRunning { ${K}(process.processIdentifier, SIGKILL) }
        process.terminate()"
PIN_DLSYM='static func symbol(_ name: String) -> UnsafeMutableRawPointer? { dlsym(handle, name) }'
PIN_SIGNALTERM='var signalTerm: @Sendable (StopTarget) -> SignalResult'
PIN_PR='cancel: { current.handle?.terminate() })'
HOOK_RPC_PINS="if process.isRunning { ${K}(process.processIdentifier, SIGKILL) }
        process.terminate()"
HOOK_MODELS_PINS="${K}(process.processIdentifier, SIGKILL)
        process.terminate()"
EVENT_PINS="src.suspend()
        src.suspend()
        src.suspend()"
EXTERNAL_EVENT_PINS="src.suspend()"
seed_signals() {
  local dir="$1"
  mkdir -p "$dir/Sources/Bellhop" "$dir/Sources/BellhopHook"
  printf '%s\n' "$STOP_OK" > "$dir/$STOP"
  printf '%s\n' "$PIN_STORE_TEXT" > "$dir/Sources/Bellhop/SessionStore.swift"
  printf '%s\n' "$PIN_STATUS_TEXT" > "$dir/Sources/Bellhop/StatusNotices.swift"
  printf '%s\n' "$RUN_PINS" > "$dir/Sources/Bellhop/Run.swift"
  printf '%s\n' "$PIN_SMART_TEXT" > "$dir/Sources/Bellhop/SmartClassifiers.swift"
  printf '%s\n' "$PIN_PR" > "$dir/Sources/Bellhop/PullRequests.swift"
  printf '%s\n' "$PIN_DLSYM" > "$dir/Sources/Bellhop/LocalApproval.swift"
  printf '%s\n' "$PIN_SIGNALTERM" > "$dir/Sources/Bellhop/RestartTypes.swift"
  printf '%s\n' "$HOOK_RPC_PINS" > "$dir/Sources/BellhopHook/CodexRPC.swift"
  printf '%s\n' "$HOOK_MODELS_PINS" > "$dir/Sources/BellhopHook/CodexModels.swift"
  printf '%s\n' "$EVENT_PINS" > "$dir/Sources/Bellhop/EventServer.swift"
  printf '%s\n' "$EXTERNAL_EVENT_PINS" > "$dir/Sources/Bellhop/ExternalEventServer.swift"
}

# fresh_repo <name>: an empty git work tree with a clean baseline file set.
fresh_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/Sources/App" "$dir/scripts" "$dir/docs"
  git -C "$dir" init -q
  seed_signals "$dir"
  echo 'let x = 1' > "$dir/Sources/App/main.swift"
  printf '#!/usr/bin/env bash\necho hi\n' > "$dir/scripts/build.sh"
  echo 'plain docs' > "$dir/docs/readme.md"
  git -C "$dir" add -A
  echo "$dir"
}

# expect <pass|fail> <description> <repo> [file content...]: write the file, track it, run the check.
expect() {
  local want="$1" desc="$2" dir="$3" file="${4:-}" content="${5:-}" rc=0
  n=$((n + 1))
  if [ -n "$file" ]; then
    mkdir -p "$(dirname "$dir/$file")"
    printf '%s\n' "$content" > "$dir/$file"
    git -C "$dir" add -- "$file"
  fi
  run_check "$dir" "$TMP/out.$n" || rc=$?
  if { [ "$want" = pass ] && [ "$rc" -eq 0 ]; } || { [ "$want" = fail ] && [ "$rc" -eq 1 ]; }; then
    PASS=$((PASS + 1))
    echo "ok   - $desc"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL - $desc (wanted $want, exit $rc)"
    sed 's/^/       /' "$TMP/out.$n"
  fi
}

# The banned strings are built from pieces so this file does not contain them contiguously.
SKIP="--dangerously-skip-"permissions
MODE="--permission-"mode
BYPASS="--dangerously-bypass-approvals-and-"sandbox
ANEVER="-a "never
TRAILER="Co-Authored-"By
GEN="Generated "with

# --- (a) permission-skipping flags -----------------------------------------------------------
expect pass "clean tree passes" "$(fresh_repo clean)"
expect fail "skip-permissions flag in Sources" "$(fresh_repo a1)" Sources/App/Launch.swift "let args = [\"$SKIP\"]"
expect fail "permission-mode flag in Sources" "$(fresh_repo a2)" Sources/App/Launch.swift "let a = \"$MODE\""
expect fail "bypass flag in Sources" "$(fresh_repo a3)" Sources/App/Launch.swift "let a = \"$BYPASS\""
expect fail "'-a never' as its own words in Sources" "$(fresh_repo a4)" Sources/App/Launch.swift "let a = [\"codex\", \"$ANEVER\"]"
expect fail "'-a never' in a command-building script" "$(fresh_repo a5)" scripts/launch.sh "codex $ANEVER exec"
expect fail "flag in a script at the start of a line" "$(fresh_repo a6)" scripts/launch.sh "$SKIP"
expect pass "'-a never' as a prefix of a longer word is not a hit" "$(fresh_repo a7)" Sources/App/Words.swift 'let s = "-a nevertheless"'
expect pass "'-ra never' is not a hit" "$(fresh_repo a8)" Sources/App/Words.swift 'let s = "-ra never"'
# How Sources builds argv: Swift string arrays, split across elements and lines.
ASKAPP="--ask-for-"approval
TAB=$'\t'
expect fail "argv array elements \"-a\", \"never\"" "$(fresh_repo c1)" Sources/App/Launch.swift 'let argv = ["codex", "-a", "never"]'
expect fail "argv array \"--ask-for-approval\", \"never\"" "$(fresh_repo c2)" Sources/App/Launch.swift "let argv = [\"codex\", \"$ASKAPP\", \"never\"]"
expect fail "argv array elements with no space after the comma" "$(fresh_repo c3)" Sources/App/Launch.swift 'let argv = ["codex","-a","never"]'
expect fail "argv array elements, single-quoted, in a script" "$(fresh_repo c4)" scripts/launch.sh "args=('-a', 'never')"
expect fail "argv array elements on separate lines" "$(fresh_repo c5)" Sources/App/Launch.swift 'let argv = ["codex", "-a",
                "never"]'
expect fail "argv array --ask-for-approval on separate lines" "$(fresh_repo c6)" Sources/App/Launch.swift "let argv = [\"codex\", \"$ASKAPP\",
    \"never\"]"
expect fail "'-a' then a tab then 'never'" "$(fresh_repo c7)" Sources/App/Launch.swift "let s = \"codex -a${TAB}never exec\""
expect fail "'-a' then two spaces then 'never'" "$(fresh_repo c8)" Sources/App/Launch.swift 'let s = "codex -a  never exec"'
expect fail "'-a' joined to 'never' with '='" "$(fresh_repo c9)" scripts/launch.sh 'codex -a=never exec'
expect fail "'-a' joined to 'never' with nothing" "$(fresh_repo c10)" scripts/launch.sh 'codex -anever exec'
expect fail "--ask-for-approval then a space then never, as a string" "$(fresh_repo c11)" Sources/App/Launch.swift "let s = \"codex $ASKAPP never\""
expect fail "--ask-for-approval=never" "$(fresh_repo c12)" Sources/App/Launch.swift "let s = \"$ASKAPP=never\""
expect fail "--ask-for-approval then two spaces then never" "$(fresh_repo c13)" scripts/launch.sh "codex $ASKAPP  never"
expect fail "a flag that merely contains dangerously-skip-permissions" "$(fresh_repo c14)" Sources/App/Launch.swift 'let a = "--allow-dangerously-skip-permissions"'
expect fail "a flag that merely contains dangerously-bypass-approvals-and-sandbox" "$(fresh_repo c15)" scripts/launch.sh 'codex --x-dangerously-bypass-approvals-and-sandbox'
# File names with a space or a newline. The argv pair is split over two lines, so only the whole-file
# pass (not git grep) can find it.
SPLIT_ARGV='let argv = ["codex", "-a",
    "never"]'
expect fail "multi-line argv pair in a file name with a space" "$(fresh_repo f1)" "Sources/App/My Launch.swift" "$SPLIT_ARGV"
expect fail "multi-line argv pair in a file name with a newline" "$(fresh_repo f2)" $'Sources/App/odd\nname.swift' "$SPLIT_ARGV"
expect fail "single-line flag in a file name with a space" "$(fresh_repo f3)" "Sources/App/My Launch.swift" "let a = \"$SKIP\""
expect fail "single-line flag in a file name with a newline" "$(fresh_repo f4)" $'scripts/odd\nname.sh' "codex $ANEVER exec"
expect pass "a clean file name with a space and a newline passes" "$(fresh_repo f5)" $'Sources/App/odd name\nhere.swift' 'let ok = 1'

# The whole-file pass must fail loudly when it cannot read a file, never skip it.
repo_u="$(fresh_repo u1)"
echo 'let x = 2' > "$repo_u/Sources/App/Gone.swift"
git -C "$repo_u" add -A
rm -f "$repo_u/Sources/App/Gone.swift"
n=$((n + 1))
rc=0
run_check "$repo_u" "$TMP/out.$n" || rc=$?
if [ "$rc" -eq 2 ] && grep -q 'cannot open' "$TMP/out.$n"; then
  PASS=$((PASS + 1)); echo "ok   - a tracked file that cannot be opened exits 2 with a message"
else
  FAIL=$((FAIL + 1)); echo "FAIL - unreadable tracked file (wanted exit 2 and 'cannot open', got $rc)"; sed 's/^/       /' "$TMP/out.$n"
fi
if [ "$(id -u)" -ne 0 ]; then
  repo_p="$(fresh_repo u2)"
  echo 'let x = 3' > "$repo_p/Sources/App/Locked.swift"
  git -C "$repo_p" add -A
  chmod 000 "$repo_p/Sources/App/Locked.swift"
  n=$((n + 1))
  rc=0
  run_check "$repo_p" "$TMP/out.$n" || rc=$?
  chmod 600 "$repo_p/Sources/App/Locked.swift"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then
    PASS=$((PASS + 1)); echo "ok   - a permission-denied file is an error, not a pass"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - permission-denied file passed or was reported as a hit (exit $rc)"; sed 's/^/       /' "$TMP/out.$n"
  fi
else
  SKIPPED=$((SKIPPED + 1)); echo "SKIP - running as root: a file with mode 000 is still readable"
fi

POLICY="approval_"policy
expect fail "config spelling as an array element" "$(fresh_repo p1)" Sources/App/Launch.swift "let argv = [\"codex\", \"-c\", \"$POLICY=never\"]"
expect fail "config spelling with a quoted value in a script" "$(fresh_repo p2)" scripts/launch.sh "codex -c $POLICY=\"never\" exec"
expect fail "config spelling with spaces around =" "$(fresh_repo p3)" Sources/App/Launch.swift "let s = \"$POLICY = never\""
expect fail "config spelling with escaped quotes" "$(fresh_repo p4)" Sources/App/Launch.swift "let s = \"-c $POLICY=\\\"never\\\"\""
expect fail "config spelling with single quotes" "$(fresh_repo p5)" scripts/launch.sh "codex -c '$POLICY=\"never\"'"
expect pass "config spelling with another policy" "$(fresh_repo p6)" Sources/App/Launch.swift "let s = \"$POLICY=on-request\""
expect pass "config spelling with a quoted other policy" "$(fresh_repo p7)" scripts/launch.sh "codex -c $POLICY=\"untrusted\""
expect pass "config key followed by a longer word" "$(fresh_repo p8)" Sources/App/Launch.swift "let s = \"$POLICY=never-ending\""
expect pass "the key name on its own, no value" "$(fresh_repo p9)" Sources/App/Launch.swift "// the $POLICY key is never set here"
expect fail "banned flag in a Python script" "$(fresh_repo y1)" scripts/x.py "args = ['$SKIP']"
expect fail "'-a never' array in a Python script" "$(fresh_repo y2)" scripts/x.py "args = ['codex', '-a', 'never']"
expect fail "config spelling in a Python script" "$(fresh_repo y3)" scripts/x.py "args = ['codex', '-c', '$POLICY=never']"
expect pass "banned flag in a Python test (it asserts rejection)" "$(fresh_repo y4)" scripts/test-x.py "assert rejected('$SKIP')"
expect pass "an ordinary Python script passes" "$(fresh_repo y5)" scripts/x.py "print('-a', 'never mind')"

# Vendor icons (AGENTS.md: no third-party logos). The rules are path based; see check-banned.sh.
expect pass "Bellhop's own app icon is allowed" "$(fresh_repo v1)" Resources/AppIcon.icns "icon"
expect fail "any other .icns is flagged" "$(fresh_repo v2)" Resources/Vendor.icns "icon"
expect fail "an upper-case .ICNS is flagged" "$(fresh_repo v3)" docs/Thing.ICNS "icon"
expect fail "a copied Claude Code extension folder is flagged" "$(fresh_repo v4)" "docs/anthropic.claude-code-2.0.1/icon.png" "x"
expect fail "a copied ChatGPT extension folder is flagged" "$(fresh_repo v5)" "assets/openai.chatgpt-0.4.1/resources/icon.png" "x"
expect fail "a copied Claude desktop app icon is flagged" "$(fresh_repo v6)" "assets/com.anthropic.claudefordesktop.png" "x"
expect fail "a copied Codex app icon is flagged" "$(fresh_repo v7)" "assets/com.openai.codex/icon.png" "x"
expect fail "a copied ChatGPT desktop app icon (com.openai.chat only) is flagged" "$(fresh_repo v11)" "assets/com.openai.chat.png" "x"
expect pass "a screenshot named after an agent is not a vendor icon" "$(fresh_repo v8)" docs/screens/13-new-task-claude-off.png "x"
expect pass "a doc that mentions the extension ids in its text only" "$(fresh_repo v9)" docs/notes.md "reads anthropic.claude-code- and openai.chatgpt- icons at run time"

# The per-line allow marker. A marked line is exempt only if its path and exact text are pinned in the
# ALLOWLIST inside check-banned.sh (one entry today). The marker alone exempts nothing.
PIN_PATH=Sources/Bellhop/NewTaskModel.swift
PIN_TEXT="model.customDraft = \"$MODE\"  // check-banned: allow fixture for the refused custom model"
OK_C="// check-banned: allow fixture for a refused value"

# with_pin <path> <exact text>: runs the checks below against a copy of check-banned.sh whose only
# allowlist entry is the one given, so logic that sits behind the allowlist can be tested too.
VARIANTS="$TMP/variants"
mkdir -p "$VARIANTS"
with_pin() {
  local name="v$((n + 1))"
  awk -v entry="$1\\\\t$2" '
    index($0, "  $'"'"'Sources/Bellhop/NewTaskModel.swift") == 1 { print "  $'"'"'" entry "'"'"'"; next }
    { print }
  ' "$CHECK" > "$VARIANTS/$name.sh"
  CHECK_SCRIPT="$VARIANTS/$name.sh"
}
real_script() { CHECK_SCRIPT=""; }

# --- the pinned line ---
expect pass "the pinned line in the pinned file passes" "$(fresh_repo m1)" "$PIN_PATH" "            $PIN_TEXT"
expect pass "the pinned line passes with no indentation and trailing spaces" "$(fresh_repo m1b)" "$PIN_PATH" "$PIN_TEXT   "
expect fail "the same text in another file fails" "$(fresh_repo m2)" Sources/Bellhop/Other.swift "            $PIN_TEXT"
expect fail "the same text in the pinned file's name under another directory fails" "$(fresh_repo m2b)" Sources/App/NewTaskModel.swift "$PIN_TEXT"
expect fail "a changed reason on the pinned line fails" "$(fresh_repo m3)" "$PIN_PATH" "model.customDraft = \"$MODE\"  // check-banned: allow a different reason"
expect fail "an extra token on the pinned line fails" "$(fresh_repo m3b)" "$PIN_PATH" "$PIN_TEXT; extra()"
expect fail "a different flag on a marked line in the pinned file fails" "$(fresh_repo m3c)" "$PIN_PATH" "model.customDraft = \"$SKIP\"  // check-banned: allow fixture for the refused custom model"
expect fail "a marked command-building line that is not pinned fails (the reviewer's probe)" "$(fresh_repo m4)" Sources/Bellhop/Run.swift "args.append(\"$MODE\") // check-banned: allow needed for headless runs"
expect fail "a marked line in a script is not pinned either" "$(fresh_repo m4b)" scripts/launch.sh "codex $MODE # check-banned: allow documents the refusal"
expect fail "a marked line in a Python script is not pinned either" "$(fresh_repo m4c)" scripts/launch.py "args = ['$SKIP']  # check-banned: allow fixture"
expect fail "a marked '-a never' / config spelling line is not pinned" "$(fresh_repo m4d)" Sources/App/Fixture.swift "let s = \"-c $POLICY=never\" $OK_C"
expect fail "a marked split argv pair is not pinned" "$(fresh_repo m4e)" Sources/App/Fixture.swift "let argv = [\"codex\", \"-a\",
    \"never\"] $OK_C"
expect fail "the pinned line does not cover an unmarked flag elsewhere in the file" "$(fresh_repo m5)" "$PIN_PATH" "$PIN_TEXT
let b = \"$SKIP\""
repo_np="$(fresh_repo m6)"
expect fail "(setup) unpinned marked line" "$repo_np" Sources/Bellhop/Run.swift "args.append(\"$MODE\") // check-banned: allow needed for headless runs"
if grep -q 'exemptions need the owner and an edit to ALLOWLIST in scripts/check-banned.sh' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the failure tells the author exemptions need the owner and an allowlist edit"; else FAIL=$((FAIL + 1)); echo "FAIL - no allowlist hint in: $(cat "$TMP/out.$n")"; fi

# --- the marker's own form ---
expect fail "marker without a reason does not exempt" "$(fresh_repo m7)" "$PIN_PATH" "model.customDraft = \"$MODE\"  // check-banned: allow"
expect fail "marker on the previous line does not exempt" "$(fresh_repo m8)" "$PIN_PATH" "$OK_C
model.customDraft = \"$MODE\""
expect fail "marker on the next line does not exempt" "$(fresh_repo m9)" "$PIN_PATH" "model.customDraft = \"$MODE\"
$OK_C"
expect fail "marker without the colon is not a marker" "$(fresh_repo m10)" "$PIN_PATH" "model.customDraft = \"$MODE\" // check-banned allow fixture"
expect fail "marker with no space after // is not a marker" "$(fresh_repo m11)" "$PIN_PATH" "model.customDraft = \"$MODE\" //check-banned: allow fixture"
expect fail "a flag inside the marker's own reason does not exempt" "$(fresh_repo m12)" Sources/App/Fixture.swift "let ok = 1 // check-banned: allow $MODE"
expect fail "marker on the line before a split argv pair does not exempt it" "$(fresh_repo m14)" Sources/App/Fixture.swift "$OK_C
let argv = [\"codex\", \"-a\",
    \"never\"]"
expect fail "marker without a reason on a split argv pair does not exempt it" "$(fresh_repo m15)" Sources/App/Fixture.swift "let argv = [\"codex\", \"-a\",
    \"never\"] // check-banned: allow"
expect fail "marker never exempts a Co-Authored-By trailer" "$(fresh_repo m16)" docs/notes.md "$TRAILER: Someone $OK_C"
expect fail "marker never exempts a 'Generated with' line" "$(fresh_repo m17)" docs/notes.md "$GEN Tool $OK_C"
expect fail "marker never exempts a vendor extension path" "$(fresh_repo m18)" "assets/openai.chatgpt-0.4.1/icon.png" "x $OK_C"
expect fail "marker never exempts an extra .icns" "$(fresh_repo m19)" Resources/Vendor.icns "x $OK_C"

# --- flags after the marker (pinned in a variant, so only the 'nothing may follow' rule can refuse them) ---
AFTER1="run([\"$MODE\", \"// check-banned: allow r\", \"$SKIP\"])"
AFTER2="codex $MODE /* // check-banned: allow r */ $SKIP"
BEFORE_ONLY="codex $MODE # check-banned: allow only the flag before the marker"
with_pin scripts/launch.sh "$BEFORE_ONLY"
expect pass "(control) a pinned line with the flag only before the marker passes" "$(fresh_repo l1)" scripts/launch.sh "$BEFORE_ONLY"
with_pin scripts/launch.sh "$AFTER1"
expect fail "a second flag after the marker fails, even if the line is pinned (inside a string)" "$(fresh_repo l2)" scripts/launch.sh "$AFTER1"
with_pin scripts/launch.sh "$AFTER2"
expect fail "a second flag after the marker fails, even if the line is pinned (after a block comment)" "$(fresh_repo l3)" scripts/launch.sh "$AFTER2"
real_script
expect fail "the two lines above fail unpinned as well" "$(fresh_repo l4)" scripts/launch.sh "$AFTER1
$AFTER2"

# --- a path with colons cannot carry the marker or shift the line split ---
COLON_PATH="scripts/a:b:$MODE # check-banned: allow r.sh"
expect fail "an unmarked flag in a file whose name has colons and a marker fails" "$(fresh_repo k1)" "$COLON_PATH" "codex $SKIP"
expect fail "a flag in a file whose name has colons fails (no marker)" "$(fresh_repo k2)" "scripts/x:1:2:3.sh" "codex $MODE"
with_pin "$COLON_PATH" "codex $SKIP"
expect fail "(variant pins the same text under that path) the marker is still missing from the line" "$(fresh_repo k3)" "$COLON_PATH" "codex $SKIP"
real_script

# --- counts ---
repo_c="$(fresh_repo m20)"
expect pass "(setup) one pinned line" "$repo_c" "$PIN_PATH" "$PIN_TEXT"
n=$((n + 1))
run_check "$repo_c" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok (1 line allowed by marker)' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the ok message counts one allowed line"; else FAIL=$((FAIL + 1)); echo "FAIL - ok message for one allowed line: $(cat "$TMP/out.$n")"; fi
expect pass "(setup) the pinned text twice" "$repo_c" "$PIN_PATH" "$PIN_TEXT
$PIN_TEXT"
n=$((n + 1))
run_check "$repo_c" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok (2 lines allowed by marker)' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the ok message counts two allowed lines"; else FAIL=$((FAIL + 1)); echo "FAIL - ok message for two allowed lines: $(cat "$TMP/out.$n")"; fi
n=$((n + 1))
run_check "$(fresh_repo m21)" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - with nothing allowed the message stays plain"; else FAIL=$((FAIL + 1)); echo "FAIL - plain ok message: $(cat "$TMP/out.$n")"; fi

# --- .gitattributes cannot hide a file: `-diff` and `binary` make git grep skip a file unless --text ---
repo_a="$(fresh_repo g1)"
expect pass "(setup) a .gitattributes marking files -diff and binary" "$repo_a" .gitattributes "Sources/App/Run.swift -diff
Sources/App/Bin.swift binary
docs/hidden.md -diff
docs/hidden2.md binary
Resources/Hidden.icns binary"
expect fail "a flag in a -diff file is still found" "$repo_a" Sources/App/Run.swift "args.append(\"$MODE\")"
expect fail "a flag in a binary-attributed file is still found" "$repo_a" Sources/App/Bin.swift "args.append(\"$MODE\")"
repo_a2="$(fresh_repo g2)"
printf '%s\n' "Sources/App/Run.swift -diff" "Sources/App/Bin.swift binary" > "$repo_a2/.gitattributes"
git -C "$repo_a2" add .gitattributes
expect fail "a split argv pair in a -diff file is still found" "$repo_a2" Sources/App/Run.swift "let argv = [\"codex\", \"-a\",
    \"never\"]"
expect fail "a split argv pair in a binary-attributed file is still found" "$repo_a2" Sources/App/Bin.swift "let argv = [\"codex\", \"-a\",
    \"never\"]"
expect fail "an attribution trailer in a -diff file is still found" "$repo_a" docs/hidden.md "$TRAILER: Someone"
expect fail "an attribution line in a binary-attributed file is still found" "$repo_a" docs/hidden2.md "$GEN Tool"
expect fail "an extra .icns marked binary is still flagged" "$repo_a" Resources/Hidden.icns "x"

# --- the trim of the pinned line is the same in every locale: only space, tab and CR ---
NBSP=$'\xc2\xa0'
expect pass "the pinned line with a trailing tab and CR passes" "$(fresh_repo t1)" "$PIN_PATH" "$PIN_TEXT"$'\t\r'
expect fail "the pinned line with a leading no-break space fails" "$(fresh_repo t2)" "$PIN_PATH" "${NBSP}${PIN_TEXT}"
expect fail "the pinned line with a trailing no-break space fails" "$(fresh_repo t3)" "$PIN_PATH" "${PIN_TEXT}${NBSP}"

# --- symlinks, submodules and case variants in the flag scope ---
# expect_repo <pass|fail> <description> <dir>: runs the check on a repo that was set up by hand.
expect_repo() { expect "$1" "$2" "$3"; }
repo_s1="$(fresh_repo s1)"
echo 'let x = 1' > "$repo_s1/Sources/App/Real.swift"
ln -s Real.swift "$repo_s1/Sources/App/Link.swift"
git -C "$repo_s1" add -A
expect_repo fail "a file symlink under Sources fails" "$repo_s1"
repo_s2="$(fresh_repo s2)"
mkdir -p "$repo_s2/elsewhere" && echo 'let y = 1' > "$repo_s2/elsewhere/A.swift"
ln -s ../../elsewhere "$repo_s2/Sources/App/Linked"
git -C "$repo_s2" add -A
expect_repo fail "a directory symlink under Sources fails" "$repo_s2"
repo_s3="$(fresh_repo s3)"
ln -s ../docs/readme.md "$repo_s3/scripts/tool.sh"
git -C "$repo_s3" add -A
expect_repo fail "a symlinked script under scripts/ fails" "$repo_s3"
repo_s4="$(fresh_repo s4)"
git -C "$repo_s4" update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,Sources/Vendor
expect_repo fail "a submodule (gitlink) under Sources fails" "$repo_s4"
repo_s5="$(fresh_repo s5)"
ln -s ../docs/readme.md "$repo_s5/docs/link.md"
git -C "$repo_s5" add docs/link.md
expect_repo pass "a symlink outside the flag scope is not a problem" "$repo_s5"
repo_s6="$(fresh_repo s6)"
ln -s real-test.sh "$repo_s6/scripts/test-link.sh"
git -C "$repo_s6" add -A
expect_repo pass "a symlink among the exempt test scripts is not a problem" "$repo_s6"
# Built by hand: fresh_repo creates a Sources/ directory, and on a case-insensitive file system
# `sources/` would then be the same directory. core.ignorecase=false stops git folding the case itself.
repo_s7="$TMP/s7"
mkdir -p "$repo_s7/sources/App"
git -C "$repo_s7" init -q
git -C "$repo_s7" config core.ignorecase false
echo "args.append(\"$MODE\")" > "$repo_s7/sources/App/Run.swift"
git -C "$repo_s7" add -A
expect_repo fail "a flag under a lower-case 'sources/' directory fails (case-insensitive file systems)" "$repo_s7"
repo_s8="$(fresh_repo s8)"
mkdir -p "$repo_s8/Scripts"
echo "codex $MODE" > "$repo_s8/Scripts/Run.SH"
git -C "$repo_s8" add -A
expect_repo fail "a flag in 'Scripts/Run.SH' fails" "$repo_s8"
repo_s9="$(fresh_repo s9)"
echo "codex $MODE" > "$repo_s9/scripts/TEST-evil.sh"
git -C "$repo_s9" add -A
expect_repo fail "a case variant of an exempt test-script name is scanned" "$repo_s9"
expect pass "a flag under Tests/ is still out of scope with the case-insensitive scope" "$(fresh_repo s10)" Tests/App/Argv.swift "let bad = \"$SKIP\""

expect pass "ordinary '-a' flags do not trip it" "$(fresh_repo n1)" Sources/App/Git.swift 'let argv = ["git", "branch", "-a"]'
expect pass "'-a' followed by another flag does not trip it" "$(fresh_repo n2)" scripts/ls.sh 'ls -a --color'
expect pass "array '-a' then an unrelated element" "$(fresh_repo n3)" Sources/App/Git.swift 'let argv = ["ls", "-a", "nevermind"]'
expect pass "array '-a', then 'x', then 'never' are not adjacent" "$(fresh_repo n4)" Sources/App/Git.swift 'let argv = ["-a", "x", "never"]'
expect pass "the word never on its own" "$(fresh_repo n5)" Sources/App/Words.swift 'let never = 1 // it never fails'
expect pass "'-a neverthe...' is a longer word" "$(fresh_repo n6)" Sources/App/Words.swift 'let s = "git -a neverthe"'
expect pass "'-a never-ending' is a longer word" "$(fresh_repo n7)" Sources/App/Words.swift 'let s = "-a never-ending"'
expect pass "'-a never_dir' is a longer word" "$(fresh_repo n8)" scripts/ls.sh 'ls -a never_dir'
expect pass "--ask-for-approval with another policy" "$(fresh_repo n9)" Sources/App/Launch.swift "let argv = [\"codex\", \"$ASKAPP\", \"on-request\"]"
expect pass "'never' then '-a' in the other order" "$(fresh_repo n10)" Sources/App/Words.swift 'let argv = ["never", "-a"]'
expect pass "'--a never' is another option" "$(fresh_repo n11)" scripts/x.sh 'tool --a never'
expect pass "array pair under Tests/ is out of scope" "$(fresh_repo n12)" Tests/AppTests/Argv.swift 'let bad = ["codex", "-a", "never"]'
expect pass "flag inside a test script (it asserts the flag is rejected)" "$(fresh_repo a9)" scripts/test-launch.sh "assert_rejected $SKIP"
expect pass "flag under Tests/ is out of scope" "$(fresh_repo a10)" Tests/AppTests/Flags.swift "let bad = \"$SKIP\""
expect pass "flag in a plan doc is out of scope" "$(fresh_repo a11)" docs/plan.md "never pass $SKIP"
repo_a12="$(fresh_repo a12)"
printf '%s\n' "$SKIP" > "$repo_a12/Sources/App/Untracked.swift"
expect pass "an untracked file with the flag is ignored" "$repo_a12"

# --- (b) AI attribution ----------------------------------------------------------------------
expect fail "attribution trailer in a doc" "$(fresh_repo b1)" docs/notes.md "$TRAILER: Someone <a@b.c>"
expect fail "attribution trailer, lower case" "$(fresh_repo b2)" docs/notes.md "co-authored-by: Someone"
expect fail "attribution trailer in Sources" "$(fresh_repo b3)" Sources/App/Note.swift "// $TRAILER: x"
expect fail "'Generated with' line in a doc" "$(fresh_repo b4)" docs/notes.md "$GEN Tool"
expect fail "'Generated with' line in a script" "$(fresh_repo b5)" scripts/x.sh "# $GEN Tool"
expect pass "lower-case 'generated with' prose is fine" "$(fresh_repo b6)" docs/notes.md "snapshots are generated with scripts/snapshot.sh"
# What is and is not attribution. The three real lines from the tree pass; real trailers fail.
expect pass "prose that names the trailer rule is not a trailer (CONTRIBUTING.md:158)" "$(fresh_repo r1)" CONTRIBUTING.md "Do not add \`$TRAILER\` trailers or \"generated with\" lines to commits, pull requests or files."
expect pass "a settings key and its label are not a trailer (HarnessSetting.swift:488)" "$(fresh_repo r2)" Sources/BellhopSupport/HarnessSetting.swift "            r(\"coAuthored\", \"Co-authored-by (old key)\", .git, keys(\"includeCoAuthoredBy\"), .info, .view, .scalar,"
expect pass "a catalog row naming the old key is not a trailer (HarnessCatalogTests.swift:98)" "$(fresh_repo r3)" Tests/BellhopTests/HarnessCatalogTests.swift "        claude.coAuthored|Co-authored-by (old key)|includeCoAuthoredBy|info|view"
expect pass "the token with no colon is prose" "$(fresh_repo r4)" docs/notes.md "Commits never carry a $TRAILER line."
expect fail "a real trailer in a commit-message-like .md file fails" "$(fresh_repo r5)" docs/commit-msg.md "feat: add a thing

$TRAILER: Name <a@b.example>"
expect fail "a real trailer inside a Swift string fails" "$(fresh_repo r6)" Sources/App/Msg.swift "let message = \"fix: x\\n\\n$TRAILER: Name <a@b.example>\""
expect fail "a trailer with the colon spaced out fails" "$(fresh_repo r7)" docs/notes.md "  $TRAILER :Name"
expect fail "a trailer in backticks fails" "$(fresh_repo r8)" docs/notes.md "\`$TRAILER: Name <a@b.example>\`"
expect fail "a trailer in upper case fails" "$(fresh_repo r9)" docs/notes.md "CO-AUTHORED-BY: Name <a@b.example>"
expect fail "an emoji 'Generated with' link line fails" "$(fresh_repo r10)" docs/pr.md "🤖 $GEN [Tool](https://tool.example)"
expect fail "a plain 'Generated with <Tool>' line fails" "$(fresh_repo r11)" docs/pr.md "$GEN Tool"
expect fail "'Generated with' followed by a link fails" "$(fresh_repo r12)" Sources/App/Msg.swift "// $GEN [X]"
expect pass "lower-case 'generated with' prose passes" "$(fresh_repo r13)" docs/notes.md "the picture was generated with a script"
expect fail "'Generated with' followed by a lower-case word fails (any attribution form)" "$(fresh_repo r14)" docs/notes.md "$GEN care by the team"
expect fail "'Generated with the help of Claude' fails" "$(fresh_repo r15)" docs/pr.md "$GEN the help of Claude"
expect fail "'Generated with claude code' fails" "$(fresh_repo r16)" docs/pr.md "$GEN claude code"
expect fail "'Generated with' + a backticked tool fails" "$(fresh_repo r17)" docs/pr.md "$GEN \`Claude Code\`"
expect fail "'Generated with' + a bold tool fails" "$(fresh_repo r18)" docs/pr.md "$GEN **Claude**"
expect fail "'Generated with' + a quoted tool fails" "$(fresh_repo r19)" docs/pr.md "$GEN \"Claude\""
expect fail "a trailer with a quoted name fails" "$(fresh_repo r20)" docs/pr.md "$TRAILER: \"Claude\" <noreply@example.com>"
expect fail "a trailer with a [bot] name fails" "$(fresh_repo r21)" docs/pr.md "$TRAILER: [bot] <noreply@example.com>"
expect fail "a trailer with an emoji name fails" "$(fresh_repo r22)" docs/pr.md "$TRAILER: 🤖 Helper <noreply@example.com>"
expect fail "a trailer with a non-ASCII name fails" "$(fresh_repo r23)" docs/pr.md "$TRAILER: Ünï Çodé <a@b.example>"
expect fail "a trailer whose value starts with a no-break space fails" "$(fresh_repo r24)" docs/pr.md "$TRAILER:"$'\xc2\xa0'"Name"
expect pass "AGENTS.md may state the rule" "$(fresh_repo b7)" AGENTS.md "Never add $TRAILER or \"$GEN\"."
expect pass "check script itself is exempt" "$(fresh_repo b8)" scripts/check-banned.sh "# $TRAILER"
expect pass "check's own test is exempt" "$(fresh_repo b9)" scripts/test-check-banned.sh "# $TRAILER"

# --- (d) signals ----------------------------------------------------------------------------
# stop_without <exact line>: the good file with one line left out.
stop_without() { printf '%s\n' "$STOP_OK" | grep -vF -- "$1"; }
# with_stop <sed expression>: the good file edited.
with_stop() { printf '%s\n' "$STOP_OK" | sed "$1"; }
no_file() { # <repo> <path>: drops a tracked file from the repo
  git -C "$1" rm -q -f -- "$2"
  echo "$1"
}
expect pass "the baseline tree passes" "$(fresh_repo d0)"
expect fail "no SessionStop file at all fails (nothing can be checked)" "$(no_file "$(fresh_repo d0b)" "$STOP")"
expect fail "an empty SessionStop file fails" "$(fresh_repo d0c)" "$STOP" ""
expect pass "SessionStop.swift as pinned passes" "$(fresh_repo d1)" "$STOP" "$STOP_OK"
expect pass "the pinned file may name SIGTERM in a // comment and DESIGN in prose" "$(fresh_repo d1b)" "$STOP" "// only SIGTERM is ever sent; DESIGN notes
/// and a doc comment
$STOP_OK"
expect fail "a second call in SessionStop.swift fails" "$(fresh_repo d2)" "$STOP" "$STOP_OK
func again(_ pid: Int32) { ${K}(pid, Darwin.SIGTERM) }"
expect fail "two calls on one line fail" "$(fresh_repo d2b)" "$STOP" "$STOP_OK
func both(_ a: Int32, _ b: Int32) { ${K}(a, Darwin.SIGTERM); ${K}(b, Darwin.SIGTERM) }"
expect fail "SessionStop.swift with no call fails (the one call must exist)" "$(fresh_repo d2c)" "$STOP" "$(stop_without "${K}(pid")"
expect fail "a call inside a comment counts as a call" "$(fresh_repo d2d)" "$STOP" "$STOP_OK
// then ${K}(pid, Darwin.SIGTERM) again"
expect fail "a call split over two lines fails" "$(fresh_repo d2e)" "$STOP" "$STOP_OK
func again(_ pid: Int32) { ${K}
  (pid, Darwin.SIGTERM) }"
expect fail "a call with a comment before the paren fails" "$(fresh_repo d2f)" "$STOP" "$STOP_OK
func again(_ pid: Int32) { ${K} /* x */ (pid, Darwin.SIGTERM) }"
expect fail "a back-ticked call fails" "$(fresh_repo d2g)" "$STOP" "$STOP_OK
func again(_ pid: Int32) { \`${K}\`(pid, Darwin.SIGTERM) }"
for token in SIGKILL SIGINT SIGHUP SIGSTOP SIGQUIT SIGUSR3 SIGCONT; do
  expect fail "$token in SessionStop.swift fails" "$(fresh_repo "d3$token")" "$STOP" "$STOP_OK
let s = $token"
done
expect fail "the call changed to another signal fails" "$(fresh_repo d3g)" "$STOP" "$(with_stop 's/SIGTERM/SIGKILL/')"
expect fail "the call changed to a signal variable fails" "$(fresh_repo d3h)" "$STOP" "$(with_stop 's/Darwin.SIGTERM/sig/')"
expect fail "the call changed to signal 0 fails" "$(fresh_repo d3i)" "$STOP" "$(with_stop 's/Darwin.SIGTERM/0/')"
expect fail "an unqualified SIGTERM (which a local declaration could shadow) fails" "$(fresh_repo d3j)" "$STOP" "$(with_stop 's/Darwin.SIGTERM/SIGTERM/')"
expect fail "a process group call kill(-pid, ...) fails" "$(fresh_repo d5)" "$STOP" "$(with_stop 's/(pid,/(-pid,/')"
expect fail "the own process group kill(0, ...) fails" "$(fresh_repo d5b)" "$STOP" "$(with_stop 's/(pid,/(0,/')"
expect fail "kill(0 - pid, ...) fails" "$(fresh_repo d5c)" "$STOP" "$(with_stop 's/(pid,/(0 - pid,/')"
expect fail "the pid taken from somewhere else fails" "$(fresh_repo d5d)" "$STOP" "$(with_stop 's/let pid = target.pid/let pid = -target.pid/')"
expect fail "SIGTERM redefined in the stop file fails" "$(fresh_repo d4a)" "$STOP" "private let SIGTERM: Int32 = 9
$STOP_OK"
expect fail "SIGTERM aliased in the stop file fails" "$(fresh_repo d4b)" "$STOP" "$STOP_OK
let term = Darwin.SIGTERM"
expect fail "SIGTERM shadowed by a parameter fails" "$(fresh_repo d4c)" "$STOP" "func f(SIGTERM: Int32) {}
$STOP_OK"
expect fail "the pid guard removed fails" "$(fresh_repo d4d)" "$STOP" "$(stop_without "$MAYTERM")"
expect fail "the pid guard weakened fails" "$(fresh_repo d4e)" "$STOP" "$(with_stop 's/pid > 1/pid > 0/')"
expect fail "the guard's use removed from the last look fails" "$(fresh_repo d4f)" "$STOP" "$(stop_without 'guard mayTerm(target.pid')"
expect fail "the send case of the mapping removed fails" "$(fresh_repo d4g)" "$STOP" "$(stop_without "case .send: return nil")"
expect fail "the last look stated twice fails" "$(fresh_repo d4h)" "$STOP" "$STOP_OK

$DECIDE_BLOCK"
expect fail "the thread proof removed from the last look fails" "$(fresh_repo d4i)" "$STOP" "$(stop_without 'guard let files = openFiles')"
expect fail "the signal without a call to the last look before it fails" "$(fresh_repo d4j)" "$STOP" "$MAYTERM

$GATE_BLOCK

$DECIDE_BLOCK

$RESULT_FOR_BLOCK

$RESULT_KILL_BLOCK

let pid = target.pid
let sent = ${K}(pid, Darwin.SIGTERM)"
expect fail "a refusal mapped to a send fails" "$(fresh_repo d4k)" "$STOP" "$(with_stop 's/case .refuse: return .refused/case .refuse: return .gone/')"
expect fail "a block comment around the whole file's code fails" "$(fresh_repo d4l)" "$STOP" "/*
$STOP_OK
*/
$STOP_OK"
expect fail "a block comment around the guard fails" "$(fresh_repo d4m)" "$STOP" "/* $MAYTERM */
$STOP_OK"
# The pinned functions, each changed in the way that would weaken it.
expect fail "the identity look without the executable path fails" "$(fresh_repo d4o)" "$STOP" "$(with_stop 's/, pathOf(target.pid) == target.path/, true/')"
expect fail "the identity look without the terminal check fails" "$(fresh_repo d4p)" "$STOP" "$(with_stop 's/ttyName(target.tty) != nil, //')"
expect fail "the identity look without the owner check fails" "$(fresh_repo d4q)" "$STOP" "$(with_stop 's/cr_uid == uid, /cr_uid == uid || true, /')"
expect fail "the last look's own-pid default changed fails" "$(fresh_repo d4r)" "$STOP" "$(with_stop 's/own: Int32 = getpid()) -> SignalDecision/own: Int32 = 0) -> SignalDecision/')"
expect fail "the last look's pathOf default changed fails" "$(fresh_repo d4s)" "$STOP" "$(with_stop 's/pathOf: (Int32) -> String? = SessionStop.processPath,/pathOf: (Int32) -> String? = { _ in nil },/')"
expect fail "the mapping of the call's errno collapsed fails" "$(fresh_repo d4t)" "$STOP" "$(with_stop 's/return code == ESRCH ? .gone : .denied/return .gone/')"
expect fail "the mapping of a zero return changed fails" "$(fresh_repo d4u)" "$STOP" "$(with_stop 's/if returned == 0 { return .sent }/if returned != 0 { return .sent }/')"
expect fail "the liveSignal return mapping bypassed fails" "$(fresh_repo d4v)" "$STOP" "$(with_stop 's/return result(ofKill: sent, errno: errno)/return .sent/')"
expect fail "the liveSignal early return removed fails" "$(fresh_repo d4w)" "$STOP" "$(stop_without 'if let early = result(for:')"
expect fail "the signal result taken from a stale errno fails" "$(fresh_repo d4x)" "$STOP" "$(with_stop 's/errno: errno)/errno: 0)/')"
expect pass "(control) the pinned file with every pinned function as it is passes" "$(fresh_repo d4y)" "$STOP" "$STOP_OK"
expect fail "any block comment in SessionStop.swift fails" "$(fresh_repo d4n)" "$STOP" "$STOP_OK
/* harmless */"
expect fail "pthread_kill in SessionStop.swift fails" "$(fresh_repo d6)" "$STOP" "$STOP_OK
func t(_ x: pthread_t) { pthread_kill(x, Darwin.SIGTERM) }"
n_body=0
for body in 'p.terminate()' 'a.forceTerminate()' 'a.terminate()' 'p.interrupt()' 'p.suspend()' 'raise(Darwin.SIGTERM)' \
  'let r = NSRunningApplication.current' 'let p = Process()' 'let t = NSTask()' 'posix_spawn(&pid, path, nil, nil, argv, nil)' \
  'system("true")' 'popen("true", "r")' 'execv(path, argv)' 'pkill' 'killall' '"/bin/kill"' '"/usr/bin/kill"' 'let argv = ["/bin/sh", "-c", "kill -9 1"]' \
  'let argv = ["/bin/sh", "-c", "kill $pid"]' 'let argv = ["/bin/sh", "-c", "kill -- -9 $pid"]' \
  'syscall(SYS_kill, pid, 9)' 'let f = dlsym(RTLD_DEFAULT, "kill")' '@_silgen_name("kill") func k(_ p: Int32, _ s: Int32) -> Int32' \
  'let k = kill' 'let k = Darwin.kill' 'let k = Glibc.kill' 'let f = Foundation.kill' 'let f = (kill)' 'apply(kill)' \
  'let f = [kill][0]' 'let f = kill as (Int32, Int32) -> Int32' 'let f = kill // note' 'killpg(pid, Darwin.SIGTERM)' 'let a = ["kill"]' \
  'proc_signal_with_audittoken(pid, 1, 15, nil, 0, nil)' 'proc_terminate(pid, &sig)' 'task_terminate(t)' 'ptrace(PT_KILL, pid, nil, 0)' 'sigqueue(pid, 15, v)' \
  'let t = process.terminate' 'let t = app.terminate' 'let t = process.interrupt' 'let t = process.suspend' 'let SIGTERM2 = 1; let SIGHUP: Int32 = 1'; do
  n_body=$((n_body + 1))
  expect fail "'${body//$'\n'/ }' in SessionStop.swift fails" "$(fresh_repo "d7_$n_body")" "$STOP" "$STOP_OK
$body"
done
# The same spellings elsewhere in Sources/.
for body in "func f(_ pid: Int32) { ${K}(pid, SIGTERM) }" "func f(_ pid: Int32) -> Bool { ${K}(pid, 0) == 0 }" \
  "func f(_ pid: Int32) { Darwin.${K}(pid, SIGTERM) }" "func f(_ pid: Int32) { ${K} (pid, SIGTERM) }" \
  "func f(_ pid: Int32) { ${K}
(pid, SIGKILL) }" "func f(_ pid: Int32) { ${K} /* c */ (pid, 9) }" "func f(_ pid: Int32) { ${K} // c
(pid, 9) }" "func f(_ pid: Int32) { \`${K}\`(pid, 9) }" "let k = ${K}" "let k: (Int32, Int32) -> Int32 = ${K}
let g = k" "let k = Darwin.${K}" "let f = Foundation.${K}" "let f = (${K})" "apply(${K})" "let f = [${K}][0]" \
  "let f = ${K} as (Int32, Int32) -> Int32" "let f = ${K} // note" "func f(_ g: Int32) { killpg(g, SIGTERM) }" \
  "func f(_ pid: Int32) { syscall(SYS_${K}, pid, 9) }" "syscall(37, pid, 9)" "let s = dlsym(RTLD_DEFAULT, \"x\")" \
  "@_silgen_name(\"${K}\") func k(_ p: Int32, _ s: Int32) -> Int32" "func f(_ x: pthread_t) { pthread_${K}(x, 9) }" \
  "let argv = [\"/bin/${K}\", \"-9\", \"1\"]" "let argv = [\"/usr/bin/${K}\", \"1\"]" "let argv = [\"/bin/sh\", \"-c\", \"${K} -9 1\"]" \
  "let argv = [\"/bin/sh\", \"-c\", \"${K} \$pid\"]" "let argv = [\"/bin/sh\", \"-c\", \"${K} -- -9 \$pid\"]" \
  "let t = \"${K} -HUP 1\"" "let a = \"${K}\"" "let a = '${K}'" "run(\"pkill\", [\"claude\"])" "run(\"${K}all\", [\"claude\"])" \
  "func f(_ a: NSRunningApplication) { a.forceTerminate() }" "func f(_ a: NSRunningApplication) { a.terminate() }" \
  "func f(_ p: Process) { p.terminate() }" "func f(_ p: Process) { p.interrupt() }" "func f(_ p: Process) { p.suspend() }" \
  "let t = process.terminate" "let t = app.terminate" "let t = process.interrupt" "let t = process.suspend" \
  "let t = NSApp.terminate(self)" "func ${K}(_ pid: Int32, _ s: Int32) -> Int32 { 0 }" \
  "let SIGTERM: Int32 = 9" "private let SIGTERM = SIGKILL" "var SIGTERM: Int32 { 9 }" "func f(SIGTERM: Int32) {}" \
  "typealias SIGINT = Int32" "static let SIGHUP = 1" "let SIGKILL = Darwin.SIGKILL" "enum E { case SIGTERM }" \
  "proc_signal_with_audittoken(pid, 1, 15, nil, 0, nil)" "proc_terminate(pid, &sig)" "task_terminate(t)" "ptrace(PT_KILL, pid, nil, 0)" "sigqueue(pid, 15, v)" \
  "let f = io.signalTerm" "let f = SessionStop.liveSignal"; do
  n_body=$((n_body + 1))
  expect fail "'${body//$'\n'/ }' in another file of Sources/ fails" "$(fresh_repo "d8_$n_body")" Sources/App/Other.swift "$body"
done
expect fail "a call in the other target of Sources/ fails" "$(fresh_repo d8a)" Sources/BellhopHook/Other.swift "func f(_ pid: Int32) { ${K}(pid, SIGTERM) }"
expect fail "a second SessionStop.swift elsewhere with the pinned blocks is not the allowed place" "$(fresh_repo d8b)" Sources/App/SessionStop.swift "$STOP_OK"
# Built by hand: on a case-insensitive file system fresh_repo's SessionStop.swift would be the same file.
repo_d8c="$TMP/d8c"
mkdir -p "$repo_d8c/Sources/Bellhop"
git -C "$repo_d8c" init -q
git -C "$repo_d8c" config core.ignorecase false
printf '%s\n' "$STOP_OK" > "$repo_d8c/Sources/Bellhop/sessionstop.swift"
git -C "$repo_d8c" add -A
expect_repo fail "a case variant of the SessionStop path is refused" "$repo_d8c"
if grep -q 'a case variant of the one file that may signal' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the case variant is named as such"; else FAIL=$((FAIL + 1)); echo "FAIL - no case-variant message in: $(cat "$TMP/out.$n")"; fi
expect fail "signalTerm in RestartTypes.swift beyond its one pinned line fails" "$(fresh_repo d8d)" Sources/Bellhop/RestartTypes.swift "$PIN_SIGNALTERM
static let wrapped = SessionStopIO.live.signalTerm"
expect fail "the pinned signalTerm line changed fails" "$(fresh_repo d8e)" Sources/Bellhop/RestartTypes.swift "var signalTerm: @Sendable (Int32) -> SignalResult"
expect pass "a stop file that names signalTerm passes" "$(fresh_repo d8g)" "$STOP" "$STOP_OK
signalTerm: { SessionStop.liveSignal(\$0) }"
# Ordinary code that must keep passing.
expect pass "NSApp.terminate(nil) passes" "$(fresh_repo d9)" Sources/App/Quit.swift "func quit() { NSApp.terminate(nil) }"
expect pass "a method named raise outside SessionStop.swift passes" "$(fresh_repo d9a)" Sources/App/Notices.swift "let isNew = ui.notices.raise(notice)"
expect pass "kill as part of a longer name is not a call (killGrace, skill, process.killTimer)" "$(fresh_repo d9b)" Sources/App/Words.swift 'let killGrace = 2; func skill() {}; let r = skill(1); let t = process.killTimer'
expect pass "the word killed or overkill in prose is not the word kill" "$(fresh_repo d9c)" Sources/App/Words.swift '// a process that will not die is left alone, never killed; overkill'
expect pass "names that merely contain ptrace, sigqueue or proc_terminate pass" "$(fresh_repo d9g)" Sources/App/Words.swift 'let ptraced = 1; let sigqueueName = 2; let proc_terminated = 0; let task_terminated = 1'
expect pass "a signal name used as an argument passes" "$(fresh_repo d9d)" Sources/App/Signals.swift 'sigaddset(&terminalSignals, SIGINT); for s in [SIGTERM, SIGHUP] { sigaddset(&set, s) }'
expect pass "a signalling call under Tests/ is out of scope" "$(fresh_repo d9e)" Tests/AppTests/Probe.swift "func f(_ pid: Int32) { ${K}(pid, 0) }"
expect pass "a comment in the stop file with an apostrophe-free doc comment passes" "$(fresh_repo d9f)" "$STOP" "/// Stops one process, once.
$STOP_OK"
# The pins: the existing uses, each by path and exact text, once.
expect pass "a pinned line passes with indentation and trailing spaces" "$(fresh_repo p11)" Sources/Bellhop/SessionStore.swift "        $PIN_STORE_TEXT   "
expect pass "a pinned file with ordinary code beside its pinned line passes" "$(fresh_repo p12)" Sources/Bellhop/SmartClassifiers.swift "let a = 1
$PIN_SMART_TEXT"
expect fail "a pinned line twice in its file fails (the second is a new call)" "$(fresh_repo p16)" Sources/Bellhop/SessionStore.swift "$PIN_STORE_TEXT
$PIN_STORE_TEXT"
expect fail "a pinned line in another file fails" "$(fresh_repo p17)" Sources/Bellhop/Other.swift "$PIN_STORE_TEXT"
expect fail "a changed pinned line fails" "$(fresh_repo p18)" Sources/Bellhop/SessionStore.swift "!(${K}(pid, SIGTERM) != 0 && errno == ESRCH)"
expect fail "a pinned line with an extra call beside it fails" "$(fresh_repo p19)" Sources/Bellhop/SessionStore.swift "$PIN_STORE_TEXT; ${K}(pid, SIGTERM)"
expect fail "a new call beside a pinned one fails" "$(fresh_repo p20)" Sources/Bellhop/SessionStore.swift "$PIN_STORE_TEXT
func f(_ pid: Int32) { ${K}(pid, SIGTERM) }"
expect fail "the pinned group signal text elsewhere fails" "$(fresh_repo p21)" Sources/Bellhop/Jumper.swift "$PIN_SMART_TEXT"
expect fail "a second terminate() in a file that has the pinned one fails" "$(fresh_repo p22)" Sources/Bellhop/Run.swift "$RUN_PINS
other.terminate()"
expect fail "a stale pin fails: the file is there and its pinned line is gone" "$(fresh_repo p23)" Sources/Bellhop/SessionStore.swift "let x = 1"
expect fail "a stale pin fails: the pinned file is gone" "$(no_file "$(fresh_repo p24)" Sources/Bellhop/SessionStore.swift)"
expect fail "a stale pin fails: one of a file's two pinned lines is gone" "$(fresh_repo p24b)" Sources/Bellhop/Run.swift "process.terminate()"
expect fail "a stale pin fails: the RestartTypes pin is gone" "$(fresh_repo p24c)" Sources/Bellhop/RestartTypes.swift "struct X {}"
expect pass "a DispatchSource suspend on each pinned line of EventServer passes" "$(fresh_repo p29)" Sources/Bellhop/EventServer.swift "$EVENT_PINS
let ok = 1"
expect fail "a fourth suspend in EventServer fails (the pins are one per call)" "$(fresh_repo p30)" Sources/Bellhop/EventServer.swift "$EVENT_PINS
src.suspend()"
expect fail "a suspend on a process in EventServer fails" "$(fresh_repo p31)" Sources/Bellhop/EventServer.swift "$EVENT_PINS
child.suspend()"
expect fail "the pinned suspend text in another file fails" "$(fresh_repo p32)" Sources/Bellhop/Other.swift "src.suspend()"
expect fail "a stale pin fails: one of EventServer's three pinned lines is gone" "$(fresh_repo p33)" Sources/Bellhop/EventServer.swift "src.suspend()
src.suspend()"
expect fail "a stale pin fails: EventServer's pinned file is gone" "$(no_file "$(fresh_repo p34)" Sources/Bellhop/EventServer.swift)"
expect pass "a DispatchSource suspend on the pinned line of ExternalEventServer passes" "$(fresh_repo p35)" Sources/Bellhop/ExternalEventServer.swift "$EXTERNAL_EVENT_PINS
let ok = 1"
expect fail "a second suspend in ExternalEventServer fails (the pin is one per call)" "$(fresh_repo p36)" Sources/Bellhop/ExternalEventServer.swift "$EXTERNAL_EVENT_PINS
src.suspend()"
expect fail "a suspend on a process in ExternalEventServer fails" "$(fresh_repo p37)" Sources/Bellhop/ExternalEventServer.swift "$EXTERNAL_EVENT_PINS
child.suspend()"
expect fail "a stale pin fails: ExternalEventServer's pinned line is gone" "$(fresh_repo p38)" Sources/Bellhop/ExternalEventServer.swift "let ok = 1"
expect fail "a stale pin fails: ExternalEventServer's pinned file is gone" "$(no_file "$(fresh_repo p39)" Sources/Bellhop/ExternalEventServer.swift)"
# Built by hand, like the lower-case sources/ case above: fresh_repo's Sources/ would fold the case.
repo_d10="$TMP/p25"
mkdir -p "$repo_d10/sources/Bellhop"
git -C "$repo_d10" init -q
git -C "$repo_d10" config core.ignorecase false
printf '%s\n' "$PIN_STORE_TEXT" > "$repo_d10/sources/Bellhop/SessionStore.swift"
git -C "$repo_d10" add -A
expect_repo fail "a pin in a case variant of its path fails" "$repo_d10"
repo_d11="$(fresh_repo p26)"
printf '%s\n' "func f(_ pid: Int32) { ${K}(pid, SIGTERM) }" > "$repo_d11/Sources/App/Untracked.swift"
n=$((n + 1))
run_check "$repo_d11" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - an untracked file with a kill( call is ignored"; else FAIL=$((FAIL + 1)); echo "FAIL - untracked kill( call: $(cat "$TMP/out.$n")"; fi
repo_d12="$(fresh_repo p27)"
expect fail "(setup) a new call" "$repo_d12" Sources/App/Probe.swift "func f(_ pid: Int32) { ${K}(pid, SIGTERM) }"
if grep -q 'only Sources/Bellhop/SessionStop.swift may signal a process' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the failure names the one file that may signal"; else FAIL=$((FAIL + 1)); echo "FAIL - no hint in: $(cat "$TMP/out.$n")"; fi

repo_d13="$(fresh_repo p28)"
echo 'let y = 1' > "$repo_d13/Sources/App/Gone.swift"
git -C "$repo_d13" add -A
rm -f "$repo_d13/Sources/App/Gone.swift"
n=$((n + 1))
rc=0
run_check "$repo_d13" "$TMP/out.$n" || rc=$?
if [ "$rc" -eq 2 ]; then PASS=$((PASS + 1)); echo "ok   - a tracked file the signal check cannot open exits 2"; else FAIL=$((FAIL + 1)); echo "FAIL - unreadable file in the signal check (wanted exit 2, got $rc)"; fi

repo_d14="$(fresh_repo p29)"
printf 'not an index' > "$repo_d14/.git/index"
n=$((n + 1))
rc=0
run_check "$repo_d14" "$TMP/out.$n" || rc=$?
if [ "$rc" -eq 2 ]; then PASS=$((PASS + 1)); echo "ok   - a git that cannot list Sources exits 2"; else FAIL=$((FAIL + 1)); echo "FAIL - corrupt index (wanted exit 2, got $rc)"; sed 's/^/       /' "$TMP/out.$n"; fi

# --- (e) auth.json under Sources/ ------------------------------------------------------------
CREDS="auth.json"
expect fail "auth.json named in the app's sources" "$(fresh_repo e1)" Sources/App/Login.swift "let p = \"~/.codex/$CREDS\""
if grep -q 'check-banned: auth.json named under Sources/' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the failure says what was named"; else FAIL=$((FAIL + 1)); echo "FAIL - no auth.json label in: $(cat "$TMP/out.$n")"; fi
expect fail "auth.json named in the hook's sources" "$(fresh_repo e2)" Sources/BellhopHook/Login.swift "let p = \"$CREDS\""
expect fail "auth.json in a comment in Sources" "$(fresh_repo e3)" Sources/BellhopSupport/Note.swift "// reads $CREDS"
expect fail "auth.json in a non-Swift file under Sources" "$(fresh_repo e4)" Sources/App/paths.txt "$CREDS"
expect fail "auth.json in another case, the same file on APFS" "$(fresh_repo e10)" Sources/App/Login.swift "let p = \"Auth.JSON\""
repo_e5="$(fresh_repo e5)"
printf '*.swift -diff\n' > "$repo_e5/.gitattributes"
git -C "$repo_e5" add .gitattributes
expect fail "auth.json in a file marked -diff" "$repo_e5" Sources/App/Login.swift "let p = \"$CREDS\""
expect pass "auth.json under Tests/ passes" "$(fresh_repo e6)" Tests/AppTests/LoginTests.swift "let p = \"~/.codex/$CREDS\""
expect pass "auth.json under docs/ passes" "$(fresh_repo e7)" docs/readme.md "Bellhop never reads ~/.codex/$CREDS."
expect pass "auth.json in a script passes" "$(fresh_repo e8)" scripts/build.sh "! grep -rq $CREDS Sources"
expect pass "a name that only resembles auth.json passes" "$(fresh_repo e9)" Sources/App/Login.swift 'let p = "oauth_json authXjson auth.jso"'
# Built by hand like s7. Its missing pins fail the check by themselves, so the label is what proves the rule.
repo_e11="$TMP/e11"
mkdir -p "$repo_e11/sources/App"
git -C "$repo_e11" init -q
git -C "$repo_e11" config core.ignorecase false
echo "let p = \"$CREDS\"" > "$repo_e11/sources/App/Login.swift"
git -C "$repo_e11" add -A
expect_repo fail "auth.json under a lower-case 'sources/' directory fails (case-insensitive file systems)" "$repo_e11"
if grep -q 'check-banned: auth.json named under Sources/' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the lower-case directory is named as auth.json"; else FAIL=$((FAIL + 1)); echo "FAIL - no auth.json label for sources/ in: $(cat "$TMP/out.$n")"; fi

# --- error handling --------------------------------------------------------------------------
n=$((n + 1))
rc=0
run_check "$TMP/not-a-repo-$$" "$TMP/out.$n" || rc=$?
if [ "$rc" -eq 2 ]; then
  PASS=$((PASS + 1)); echo "ok   - a directory that is not a git work tree exits 2"
else
  FAIL=$((FAIL + 1)); echo "FAIL - non-repo directory (wanted exit 2, got $rc)"
fi

# --- the real tree ---------------------------------------------------------------------------
n=$((n + 1))
rc=0
run_check "" "$TMP/out.$n" || rc=$?
if [ "$rc" -eq 0 ]; then
  PASS=$((PASS + 1)); echo "ok   - the current tree passes"
else
  FAIL=$((FAIL + 1)); echo "FAIL - the current tree does not pass"; sed 's/^/       /' "$TMP/out.$n"
fi

echo "check-banned tests: $PASS passed, $FAIL failed, $SKIPPED skipped"
[ "$FAIL" -eq 0 ]
