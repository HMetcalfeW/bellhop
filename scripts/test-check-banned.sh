#!/usr/bin/env bash
# Tests scripts/check-banned.sh against throwaway git repos. No network, no real repo state, and
# no HOME: git's global and system config are switched off. Needs git and perl, which every Mac
# has; without them it prints a SKIP line and counts it instead of passing quietly.
set -euo pipefail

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
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
SKIPPED=0
n=0

# The check runs under macOS's /bin/bash (3.2) and the bash on PATH, in the C locale and en_US.UTF-8
# (the hosted macOS runner's), and must give the same answer every time: bracket ranges and
# character classes can be collated differently by locale.
# Interpreters and locales for the matrix: /bin/bash, the bash on PATH, and Homebrew's bash if it is
# installed. Shells are de-duplicated by $BASH_VERSION, not by path, so
# the matrix is only as wide as the distinct bash versions that exist (macOS: 3.2 plus a newer one).
# The UTF-8 locale is looked up with `locale -a` and used under whatever spelling exists. When a leg
# is missing, a counted SKIP line says which one; the run still passes on the legs it has.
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
  local dir="$1" out="$2" sh loc rc first=""
  for sh in "${SHELLS[@]}"; do
    for loc in "${LOCALES[@]}"; do
      rc=0
      LC_ALL="$loc" "$sh" "$CHECK" ${dir:+"$dir"} >"$out.next" 2>&1 || rc=$?
      if [ -z "$first" ]; then
        first="$rc"; cp "$out.next" "$out"
      elif [ "$rc" != "$first" ]; then
        FAIL=$((FAIL + 1)); echo "FAIL - ${dir:-the real tree}: exit $rc under $sh with LC_ALL=$loc, but $first under the first combination"
      fi
    done
  done
  return "$first"
}

# fresh_repo <name>: an empty git work tree with a clean baseline file set.
fresh_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/Sources/App" "$dir/scripts" "$dir/docs"
  git -C "$dir" init -q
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

# The config spelling of the same policy, and Python scripts.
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

# The per-line allow marker: a trailing `// check-banned: allow <reason>` (or `#`) after the match.
OK_C="// check-banned: allow fixture for a refused value"
expect pass "marker with a reason exempts a flag in Swift" "$(fresh_repo m1)" Sources/App/Fixture.swift "let draft = \"$MODE\"  $OK_C"
expect pass "marker with '#' exempts a flag in a shell script" "$(fresh_repo m2)" scripts/launch.sh "codex $MODE # check-banned: allow documents the refusal"
expect pass "marker with '#' exempts a flag in a Python script" "$(fresh_repo m3)" scripts/launch.py "args = ['$SKIP']  # check-banned: allow fixture"
expect pass "marker exempts '-a never' and the config spelling too" "$(fresh_repo m4)" Sources/App/Fixture.swift "let s = \"-c $POLICY=never\" $OK_C"
expect fail "marker without a reason does not exempt" "$(fresh_repo m5)" Sources/App/Fixture.swift "let draft = \"$MODE\"  // check-banned: allow"
expect fail "marker with only spaces after it does not exempt" "$(fresh_repo m6)" Sources/App/Fixture.swift "let draft = \"$MODE\"  // check-banned: allow   "
expect fail "marker on the previous line does not exempt" "$(fresh_repo m7)" Sources/App/Fixture.swift "$OK_C
let draft = \"$MODE\""
expect fail "marker on the next line does not exempt" "$(fresh_repo m8)" Sources/App/Fixture.swift "let draft = \"$MODE\"
$OK_C"
expect fail "a flag that sits inside the marker's own reason does not exempt" "$(fresh_repo m9)" Sources/App/Fixture.swift "let ok = 1 // check-banned: allow $MODE"
expect fail "marker without the colon is not a marker" "$(fresh_repo m10)" Sources/App/Fixture.swift "let draft = \"$MODE\" // check-banned allow fixture"
expect fail "marker with no space after // is not a marker" "$(fresh_repo m11)" Sources/App/Fixture.swift "let draft = \"$MODE\" //check-banned: allow fixture"
expect fail "a marked line does not exempt an unmarked flag elsewhere in the file" "$(fresh_repo m12)" Sources/App/Fixture.swift "let a = \"$MODE\" $OK_C
let b = \"$SKIP\""
expect pass "marker at the end of a split argv pair exempts it" "$(fresh_repo m13)" Sources/App/Fixture.swift "let argv = [\"codex\", \"-a\",
    \"never\"] $OK_C"
expect fail "marker on the line before a split argv pair does not exempt it" "$(fresh_repo m14)" Sources/App/Fixture.swift "$OK_C
let argv = [\"codex\", \"-a\",
    \"never\"]"
expect fail "marker without a reason on a split argv pair does not exempt it" "$(fresh_repo m15)" Sources/App/Fixture.swift "let argv = [\"codex\", \"-a\",
    \"never\"] // check-banned: allow"
expect fail "marker never exempts a Co-Authored-By trailer" "$(fresh_repo m16)" docs/notes.md "$TRAILER: Someone $OK_C"
expect fail "marker never exempts a 'Generated with' line" "$(fresh_repo m17)" docs/notes.md "$GEN a tool $OK_C"
expect fail "marker never exempts a vendor extension path" "$(fresh_repo m18)" "assets/openai.chatgpt-0.4.1/icon.png" "x $OK_C"
expect fail "marker never exempts an extra .icns" "$(fresh_repo m19)" Resources/Vendor.icns "x $OK_C"

# Allowed lines are counted in the ok message.
repo_m="$(fresh_repo m20)"
expect pass "(setup) one marked line" "$repo_m" Sources/App/A.swift "let a = \"$MODE\" $OK_C"
n=$((n + 1))
run_check "$repo_m" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok (1 line allowed by marker)' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the ok message counts one allowed line"; else FAIL=$((FAIL + 1)); echo "FAIL - ok message for one allowed line: $(cat "$TMP/out.$n")"; fi
expect pass "(setup) a second marked line" "$repo_m" scripts/b.sh "codex $MODE # check-banned: allow fixture"
n=$((n + 1))
run_check "$repo_m" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok (2 lines allowed by marker)' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - the ok message counts two allowed lines"; else FAIL=$((FAIL + 1)); echo "FAIL - ok message for two allowed lines: $(cat "$TMP/out.$n")"; fi
n=$((n + 1))
run_check "$(fresh_repo m21)" "$TMP/out.$n" || true
if grep -qx 'check-banned: ok' "$TMP/out.$n"; then PASS=$((PASS + 1)); echo "ok   - with nothing allowed the message stays plain"; else FAIL=$((FAIL + 1)); echo "FAIL - plain ok message: $(cat "$TMP/out.$n")"; fi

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
expect fail "'Generated with' line in a doc" "$(fresh_repo b4)" docs/notes.md "$GEN a tool"
expect fail "'Generated with' line in a script" "$(fresh_repo b5)" scripts/x.sh "# $GEN a tool"
expect pass "lower-case 'generated with' prose is fine" "$(fresh_repo b6)" docs/notes.md "snapshots are generated with scripts/snapshot.sh"
expect pass "AGENTS.md may state the rule" "$(fresh_repo b7)" AGENTS.md "Never add $TRAILER or \"$GEN\"."
expect pass "check script itself is exempt" "$(fresh_repo b8)" scripts/check-banned.sh "# $TRAILER"
expect pass "check's own test is exempt" "$(fresh_repo b9)" scripts/test-check-banned.sh "# $TRAILER"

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
