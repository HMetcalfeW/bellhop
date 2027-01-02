#!/usr/bin/env bash
# Tests scripts/ci-changes.sh. The stdin cases pipe NUL-separated input, the --diff cases use a throwaway repo.
#   scripts/test-ci-changes.sh
# BELLHOP_CI_CHANGES_SCRIPT points at another copy of the script, to prove a test fails without a rule.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${BELLHOP_CI_CHANGES_SCRIPT:-$ROOT/scripts/ci-changes.sh}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-ci-changes.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }

# The script's whole output for these paths, which go in NUL separated.
decide_for() { { [ $# -eq 0 ] || printf '%s\0' "$@"; } | "$SCRIPT" 2>&1 || echo "exit $?"; }
# decision CODE RUNNER_TESTS SCRIPT_TESTS: the output the workflow reads, the lines in order and nothing else.
decision() { printf 'code=%s\nrunner_tests=%s\nscript_tests=%s' "$1" "$2" "$3"; }
all_lines=$'^code=(true|false)\nrunner_tests=(true|false)\nscript_tests=(true|false)$'
# expect_line INDEX KEY VERDICT DESCRIPTION PATH...: one line's verdict. The other lines must be there too,
# each with a verdict, and nothing more.
expect_line() {
  local index="$1" key="$2" want="$3" desc="$4" got
  shift 4
  got="$(decide_for "$@")"
  if [[ "$got" =~ $all_lines ]] && [ "${BASH_REMATCH[$index]}" = "$want" ]; then ok "$desc"
  else bad "$desc (wanted $key=$want, got: $got)"; fi
}
# expect VERDICT DESCRIPTION PATH...: the code line. The two others are the same for their own lines.
expect() { expect_line 1 code "$@"; }
expect_runner() { expect_line 2 runner_tests "$@"; }
expect_script() { expect_line 3 script_tests "$@"; }

expect false "a docs-only PR (one markdown file under docs/)" docs/smart-titles.md
expect false "docs-only: several allowlisted files" docs/TODO.md CONTRIBUTING.md SECURITY.md CODE_OF_CONDUCT.md MAINTAINERS.md
expect false "docs-only: the wire protocol text" docs/remote/PROTOCOL.md

expect true "a code PR (Swift source)" Sources/Bellhop/App.swift
expect true "a code PR (a test)" Tests/BellhopTests/SetupFlowTests.swift
expect true "a script change" scripts/test.sh
expect true "Package.swift" Package.swift
expect true "Package.resolved" Package.resolved
expect true "a Resources file" Resources/Info.plist
expect true "a workflow change" .github/workflows/macos-tests.yml
# The decision scripts and everything under .github/ are never docs, so a PR that edits them runs the suite.
for guarded in scripts/ci-changes.sh scripts/test-ci-changes.sh scripts/test-ci-workflows.sh \
  .github/workflows/lint.yml .github/required-status-checks.json .github/CODEOWNERS \
  .github/pull_request_template.md .github/ISSUE_TEMPLATE/bug_report.yml .github/ISSUE_TEMPLATE/config.yml; do
  expect true "$guarded is code" "$guarded"
  expect true "$guarded next to a docs path is code" docs/TODO.md "$guarded"
done
expect true "a repo skill" .agents/skills/bellhop-grade-pr/SKILL.md
expect true "AGENTS.md" AGENTS.md
expect true "CLAUDE.md" CLAUDE.md
expect true "ARCHITECTURE.md" ARCHITECTURE.md

# README.md is read by a Swift test, so it is code.
expect true "a README-only PR" README.md
expect true "README plus docs" README.md docs/TODO.md

expect true "docs then code" docs/TODO.md Sources/Bellhop/App.swift
expect true "code then docs" Sources/Bellhop/App.swift docs/TODO.md
expect true "code between docs" CONTRIBUTING.md Package.swift SECURITY.md

# docs/screens holds committed renders that scripts/gate.sh compares.
expect true "a docs/screens PNG" docs/screens/1-collapsed.png
expect true "a docs/screens markdown file" docs/screens/notes.md
expect true "docs plus a docs/screens PNG" docs/TODO.md docs/screens/1-collapsed.png
expect true "docs/icon-preview.png (written by make-icon.swift)" docs/icon-preview.png
expect true "the phone page code under docs/remote" docs/remote/relay.mjs
expect true "a non-markdown file under docs/" docs/.nojekyll
expect true "a nested markdown file under docs/" docs/remote/other.md
expect true "a nested issue template file" .github/ISSUE_TEMPLATE/sub/x.yml
expect true "a CODEOWNERS look-alike" .github/CODEOWNERS.swift

# Fail-safe: nothing to look at, or something unrecognisable.
expect true "an empty list"
expect true "an unknown path" Whatever/file.xyz
expect true "an unknown root file" LICENSE
expect true "a markdown file at an unlisted root path" NOTES.md
expect true "case matters: Docs/ is not docs/" Docs/TODO.md
expect true "a path with spaces" "docs/my notes.txt"
expect false "a path with spaces on the allowlist side" "docs/my notes.md"
expect true "a path with a quote and a tab" $'docs/we"ird\t.swift'
expect true "a path with a newline" $'docs/a.md\nSources/b.swift'
expect true "a git-quoted path" '"docs/caf\303\251.md"'
expect true "a dot-dot path that ends in .md" docs/../Sources/x.md
expect true "an absolute path" /docs/TODO.md
expect true "a leading ./" ./docs/TODO.md

# What test-test-entry.sh and test-hang-guard.sh read: each of these runs their stages, wherever it sits
# in the list. A test script that does not exist yet counts, because it has to be wired into test.sh.
for read_path in scripts/test.sh scripts/hang-guard.sh scripts/signal-box.bash scripts/build-slot.py scripts/blocking-test-suites.txt scripts/ci-changes.sh \
  Tests/TestOrphanGuard/TestOrphanGuard.c Tests/TestOrphanGuard/include/TestOrphanGuard.h \
  scripts/test-test-entry.sh scripts/test-hang-guard.sh scripts/test-ci-changes.sh scripts/test-ci-workflows.sh \
  scripts/test-hook.sh scripts/test-task-hook.py scripts/test-not-written-yet.sh \
  .github/workflows/macos-tests.yml .github/workflows/lint.yml .github/workflows/release.yml \
  Tests/BellhopTests/IslandSurfaceTests.swift; do
  expect_runner true "$read_path runs the runner stages" "$read_path"
  expect_runner true "$read_path runs them from the middle of a list" docs/TODO.md "$read_path" Sources/Bellhop/App.swift
  expect true "$read_path is code" "$read_path"
  expect_script true "$read_path runs the script stages too" "$read_path"
done
# Nothing else does, so that an ordinary pull request leaves the two stages out.
for other_path in Sources/Bellhop/App.swift Sources/BellhopSupport/test.sh Tests/BellhopTests/SetupFlowTests.swift \
  Package.swift Package.resolved Resources/Info.plist README.md AGENTS.md CONTRIBUTING.md docs/TODO.md \
  docs/screens/1-collapsed.png scripts/gate.sh scripts/release.sh scripts/check-banned.sh scripts/worktree.sh \
  .github/CODEOWNERS .github/required-status-checks.json .agents/skills/bellhop-grade-pr/SKILL.md Whatever/file.xyz; do
  expect_runner false "$other_path alone leaves the runner stages out" "$other_path"
done
expect_runner false "several ordinary paths leave them out" Sources/Bellhop/App.swift docs/TODO.md Package.swift

# Fail-safe: with no list, or a path that could be any file, the stages run.
expect_runner true "an empty list runs the runner stages"
expect_runner true "a list of one empty entry runs them" ""
expect_runner true "a path with a newline runs them" $'docs/a.md\nscripts/test.sh'
expect_runner true "a git-quoted path runs them" '"scripts/test\303\251.sh"'
expect_runner true "a dot-dot path runs them" docs/../scripts/test.sh
expect_runner true "a leading ../ runs them" ../scripts/test.sh
expect_runner true "an absolute path runs them" /scripts/test.sh
expect_runner true "a leading ./ runs them" ./scripts/test.sh

# script_tests=false: every kind of path no hook or script stage reads, alone and together.
unread_paths=(Sources/Bellhop/App.swift Sources/Bellhop/Sub/View.swift Sources/Bellhop/notes.txt
  Tests/BellhopTests/SetupFlowTests.swift Tests/BellhopTests/Sub/MoreTests.swift docs/screens/1-collapsed.png
  README.md docs/TODO.md docs/remote/PROTOCOL.md CONTRIBUTING.md CODE_OF_CONDUCT.md SECURITY.md MAINTAINERS.md)
for unread in "${unread_paths[@]}"; do
  expect_script false "$unread alone leaves the script stages out" "$unread"
done
expect_script false "every unread kind together leaves them out" "${unread_paths[@]}"

# Every other path runs them, on its own and next to an unread one on either side.
for read_path in Sources/BellhopHook/CodexRPC.swift Sources/BellhopSupport/ReplyReader.swift Sources/New.swift \
  Sources/BellhopNew/App.swift Sources/Bellhop.swift scripts/gate.sh scripts/release.sh scripts/check-banned.sh \
  scripts/worktree.sh scripts/test.sh Resources/Info.plist Resources/AppIcon.icns Package.swift Package.resolved \
  .github/CODEOWNERS .github/workflows/release.yml Tests/BellhopTests/IslandSurfaceTests.swift \
  Tests/BellhopTests/Fixtures/external-v1/event.json Tests/OtherTests/A.swift AGENTS.md ARCHITECTURE.md \
  .agents/skills/bellhop-grade-pr/SKILL.md docs/icon-preview.png docs/remote/relay.mjs LICENSE NOTES.md \
  Whatever/file.xyz sources/Bellhop/App.swift; do
  expect_script true "$read_path runs the script stages" "$read_path"
  expect_script true "$read_path runs them after an unread path" Sources/Bellhop/App.swift "$read_path"
  expect_script true "$read_path runs them before an unread path" "$read_path" docs/TODO.md
done

expect_script true "an empty list runs the script stages"
expect_script true "a list of one empty entry runs them" ""
for odd in $'Sources/Bellhop/a.swift\nPackage.swift' $'docs/a.md\nscripts.md' '"Sources/Bellhop/caf\303\251.swift"' \
  Sources/Bellhop/../BellhopHook/CodexRPC.swift Tests/BellhopTests/../../Package.swift docs/screens/../../Package.swift \
  ../Sources/Bellhop/App.swift /Sources/Bellhop/App.swift ./Sources/Bellhop/App.swift ./README.md; do
  expect_script true "an oddly spelled path runs them: $(printf '%q' "$odd")" "$odd"
done

# The list above holds only while no stage of the macOS `scripts` group reads the allowlisted files.
# app_reads DIR reads the text of every script in DIR but the portable stages' and prints each non-comment
# line naming Sources, Tests, docs, README or a root docs file in a way not listed here. A tripwire: a read
# that spells none of those names (a glob such as *.md, a path built from parts) gets past it.
cat > "$TMP/known-reads" <<'KNOWN'
gate.sh: [ -d docs/screens ] || { echo "FAIL docs/screens is missing, so the renders cannot be compared"; fail_gate "docs/screens is missing"; }
gate.sh: pngs docs/screens >"$out/committed.txt"
make-icon.swift: let prev = root.appendingPathComponent("docs/icon-preview.png")
test-gate.sh: mkdir -p "$repo/scripts" "$repo/docs/screens"
test-gate.sh: rmdir "$repo/docs/screens"
test-gate.sh: check "a missing docs/screens exits 1" test "$code" -eq 1
test-gate.sh: check "a missing docs/screens says so" has "FAIL docs/screens is missing"
test-gate.sh: check "a missing docs/screens shows no raw find error" lacks "find:"
test-gate.sh: check "a missing docs/screens posts failure" posted_as failure "gate.sh: docs/screens is missing"
test-gate.sh: check "a missing docs/screens fails a plain run the same way" test "$code" -eq 1
test-gate.sh: check "a missing docs/screens says so in a plain run" has "FAIL docs/screens is missing"
test-gate.sh: mkdir "$repo/docs/screens"
test-gate.sh: mkdir -p "$loose/scripts" "$loose/docs/screens"
test-hook.sh: claude_pr pr-mention "$PR_LINK" "$(record 42 created)" "rg 'gh pr create' Tests"
test-hook.sh: check "models/rules: no file under Sources names auth.json" bash -c "! grep -rq 'auth\\.json' Sources"
test-hook.sh: check "harness-config/rules: no source file names auth.json" bash -c "! grep -rq 'auth\\.json' Sources"
test.sh: root = Path("Tests/BellhopTests")
test-hang-guard.sh: guard_source=Tests/TestOrphanGuard
KNOWN
app_reads() {
  local f name
  for f in "$1"/*; do
    [ -f "$f" ] || continue
    name="${f##*/}"
    case "$name" in
      check-banned.sh|ci-changes.sh|test-check-banned.sh|test-ci-changes.sh|test-ci-workflows.sh) continue ;;
    esac
    awk -v name="$name" '
      function drop(lit,    i) { while ((i = index(line, lit)) > 0) line = substr(line, 1, i - 1) substr(line, i + length(lit)) }
      /^[[:space:]]*(#|\/\/)/ { next }
      {
        line = $0
        # A change in either runs the stages.
        drop("Sources/BellhopHook"); drop("Sources/BellhopSupport")
        # A made-up compiler warning.
        if (name == "test-gate.sh") drop("Sources/Bellhop/X.swift")
        # test_file is IslandSurfaceTests.swift, which runs the stages; the others are in a throwaway tree.
        if (name == "test-test-entry.sh") {
          drop("Tests/$test_file"); drop("$fixture/Tests/BellhopTests"); drop("Tests/BellhopTests/FixtureTests.swift")
          if (line ~ /(^|[^A-Za-z0-9_])test_file=/ && $0 != "test_file=BellhopTests/IslandSurfaceTests.swift") { print name ": " $0; next }
        }
        if (line ~ /(^|[^A-Za-z0-9_])(Sources|Tests|docs|README|CONTRIBUTING|CODE_OF_CONDUCT|SECURITY|MAINTAINERS)($|[^A-Za-z0-9_])/) print name ": " $0
      }' "$f" || echo "$name: could not be read"
  done | grep -vxF -f "$TMP/known-reads" || true
}
got="$(app_reads "$ROOT/scripts")"
if [ -z "$got" ]; then ok "no stage script reads the allowlisted files"
else bad "a script reads an allowlisted file, so script_tests=false could hide a break: $got"; fi

# planted SCRIPT LINE: the tripwire reports LINE once it is in a copy of SCRIPT.
planted() {
  rm -rf "$TMP/scripts-copy"
  cp -R "$ROOT/scripts" "$TMP/scripts-copy"
  printf '%s\n' "$2" >> "$TMP/scripts-copy/$1"
  app_reads "$TMP/scripts-copy"
}
while IFS='|' read -r script line; do
  if [ "$(planted "$script" "$line")" = "$script: $line" ]; then ok "the tripwire reports $script reading: $line"
  else bad "the tripwire misses $script reading: $line"; fi
done <<'PLANTED'
test-relaunch.sh|cat Sources/Bellhop/App.swift
test-linked-fakes.bash|cat Sources/Bellhop/App.swift
test-fake-runner|cat Sources/Bellhop/App.swift
test-build.sh|grep -rq 'Island' Sources
test-gate.sh|cp -R Tests "$dir/tests"
test-worktree.sh|cp "$SRC/Sources/Bellhop/Theme.swift" "$dir/"
assemble-app.sh|cp Sources/Bellhop/Theme.swift "$app/"
test-task-hook.py|SOURCE = open("Sources/Bellhop/App.swift").read()
test-hook.sh|grep -q Island Sources/Bellhop/App.swift
test-test-entry.sh|cat Tests/BellhopTests/SetupFlowTests.swift
test-test-entry.sh|test_file=BellhopTests/SetupFlowTests.swift
test-build.sh|grep -q Bellhop README.md
test-build.sh|ls docs/screens/*.png
test-build.sh|grep -q x docs/TODO.md
test-build.sh|grep -q x CONTRIBUTING.md
test-build.sh|grep -q x CODE_OF_CONDUCT.md
test-build.sh|grep -q x SECURITY.md
test-build.sh|grep -q x MAINTAINERS.md
PLANTED
if [ -z "$(planted test-relaunch.sh '# reads Sources/Bellhop and Tests/')" ]; then ok "the tripwire ignores a comment"
else bad "the tripwire reports a comment"; fi

# raw DESCRIPTION CODE RUNNER_TESTS SCRIPT_TESTS INPUT: INPUT goes in as it is, in printf's %b notation.
raw() {
  local desc="$1" want got
  want="$(decision "$2" "$3" "$4")"
  got="$(printf '%b' "$5" | "$SCRIPT" 2>&1)" || got="exit $?"
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc (got: $got)"; fi
}
# Input that is not NUL separated is one odd path, so everything runs.
raw "newline separated input is not trusted as two docs paths" true true true 'docs/TODO.md\nCONTRIBUTING.md\n'
raw "a last path with no terminating NUL is still judged" true false false 'docs/TODO.md\0Sources/Bellhop/App.swift'
raw "a last hook path with no terminating NUL is still judged" true false true 'docs/TODO.md\0Sources/BellhopHook/Main.swift'
raw "a last runner path with no terminating NUL is still judged" true true true 'docs/TODO.md\0scripts/test.sh'
raw "a single docs path with no terminating NUL is docs-only" false false false 'docs/TODO.md'

# Usage errors exit non-zero and print no verdict, which the workflow treats as "run everything".
rc=0; out="$("$SCRIPT" bogus 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -Eq '^(code|runner_tests|script_tests)=' <<<"$out"; then ok "an unknown argument exits 2 with no verdict"; else bad "an unknown argument (rc $rc, out: $out)"; fi
rc=0; out="$("$SCRIPT" --diff onlyone 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -Eq '^(code|runner_tests|script_tests)=' <<<"$out"; then ok "--diff with one argument exits 2 with no verdict"; else bad "--diff with one argument (rc $rc, out: $out)"; fi

# --diff against a throwaway repo.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
repo="$TMP/repo"
git init -q -b main "$repo"
mkdir -p "$repo/Sources/Bellhop" "$repo/Sources/BellhopHook" "$repo/docs/screens" "$repo/scripts"
printf 'let h = 1\n' > "$repo/Sources/BellhopHook/Hook.swift"
printf 'echo\n' > "$repo/scripts/test.sh"
printf 'let a = 1\n' > "$repo/Sources/Bellhop/Moved.swift"
printf 'doc\n' > "$repo/docs/TODO.md"
printf 'png\n' > "$repo/docs/screens/a.png"
printf 'readme\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"

# diff_verdict DESCRIPTION CODE RUNNER_TESTS SCRIPT_TESTS: HEAD is compared with base, after the commit made by
# the caller.
diff_verdict() {
  local desc="$1" want got
  want="$(decision "$2" "$3" "$4")"
  got="$(cd "$repo" && "$SCRIPT" --diff "$base" HEAD 2>&1)" || got="exit $?: $got"
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc (wanted code=$2 runner_tests=$3 script_tests=$4, got: $got)"; fi
}
reset_to_base() { git -C "$repo" reset -q --hard "$base"; git -C "$repo" clean -q -fd; }

printf 'doc2\n' >> "$repo/docs/TODO.md"
git -C "$repo" commit -q -am docs
diff_verdict "--diff: a docs edit is docs-only" false false false
reset_to_base

printf 'more\n' >> "$repo/README.md"
git -C "$repo" commit -q -am readme
diff_verdict "--diff: a README edit is code" true false false
reset_to_base

printf 'png2\n' >> "$repo/docs/screens/a.png"
git -C "$repo" commit -q -am render
diff_verdict "--diff: a docs/screens edit is code" true false false
reset_to_base

git -C "$repo" mv Sources/Bellhop/Moved.swift docs/Moved.md
git -C "$repo" commit -q -m move
diff_verdict "--diff: a Swift file renamed into docs/ still lists the old path, so it is code" true false false
reset_to_base

git -C "$repo" commit -q --allow-empty -m empty
diff_verdict "--diff: no changed paths runs everything" true true true
reset_to_base

printf 'x\n' > "$repo/docs/we ird.md"
printf 'y\n' > "$repo/docs/"$'caf\xc3\xa9.md'
git -C "$repo" add -A
git -C "$repo" commit -q -m names
diff_verdict "--diff: odd file names on the allowlist (space, non-ASCII) are docs-only" false false false
reset_to_base

printf 'more\n' >> "$repo/scripts/test.sh"
git -C "$repo" commit -q -am runner
diff_verdict "--diff: an edit to the test runner runs its stages" true true true
reset_to_base

git -C "$repo" mv scripts/test.sh scripts/run.sh
git -C "$repo" commit -q -m rename
diff_verdict "--diff: the test runner renamed away still lists the old path" true true true
reset_to_base

git -C "$repo" mv Sources/BellhopHook/Hook.swift Sources/Bellhop/Hook.swift
git -C "$repo" commit -q -m move-hook
diff_verdict "--diff: a file moved out of Sources/BellhopHook into the app runs the script stages" true false true
reset_to_base

git -C "$repo" mv Sources/Bellhop/Moved.swift Sources/Bellhop/Renamed.swift
git -C "$repo" commit -q -m move-app
diff_verdict "--diff: a file renamed inside the app leaves them out" true false false
reset_to_base

rc=0; out="$(cd "$repo" && "$SCRIPT" --diff "$base" no-such-commit 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && ! grep -Eq '^(code|runner_tests|script_tests)=' <<<"$out"; then ok "--diff: an unknown commit fails with no verdict"; else bad "--diff with an unknown commit (rc $rc, out: $out)"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
