#!/usr/bin/env bash
# Tests scripts/ci-changes.sh: which changed paths need the macOS suite, and which need the stages that
# test the test runner. The stdin cases pipe real
# `git diff -z` style input (NUL separated). The --diff cases run against a throwaway git repo in a
# temp dir, never this repository.
#   scripts/test-ci-changes.sh
# BELLHOP_CI_CHANGES_SCRIPT points at another copy of the script, to prove a test fails without a rule.
set -euo pipefail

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
# decision CODE RUNNER_TESTS: the output the workflow reads, both lines in order and nothing else.
decision() { printf 'code=%s\nrunner_tests=%s' "$1" "$2"; }
# expect VERDICT DESCRIPTION PATH...: the code line. expect_runner is the same for the runner_tests line.
# Either one also needs the other line to be there, with a verdict in it, and nothing more.
expect() {
  local want="$1" desc="$2" got
  shift 2
  got="$(decide_for "$@")"
  if [ "$got" = "$(decision "$want" true)" ] || [ "$got" = "$(decision "$want" false)" ]; then ok "$desc"
  else bad "$desc (wanted code=$want, got: $got)"; fi
}
expect_runner() {
  local want="$1" desc="$2" got
  shift 2
  got="$(decide_for "$@")"
  if [ "$got" = "$(decision true "$want")" ] || [ "$got" = "$(decision false "$want")" ]; then ok "$desc"
  else bad "$desc (wanted runner_tests=$want, got: $got)"; fi
}

# Docs only: the suite is skipped.
expect false "a docs-only PR (one markdown file under docs/)" docs/smart-titles.md
expect false "docs-only: several allowlisted files" docs/TODO.md CONTRIBUTING.md SECURITY.md CODE_OF_CONDUCT.md MAINTAINERS.md
expect false "docs-only: the wire protocol text" docs/remote/PROTOCOL.md

# Code, and anything that is not on the allowlist: the suite runs.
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

# Mixed lists: one code path decides, wherever it sits in the list.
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
for read_path in scripts/test.sh scripts/hang-guard.sh scripts/blocking-test-suites.txt scripts/ci-changes.sh \
  scripts/test-test-entry.sh scripts/test-hang-guard.sh scripts/test-ci-changes.sh scripts/test-ci-workflows.sh \
  scripts/test-hook.sh scripts/test-task-hook.py scripts/test-not-written-yet.sh \
  .github/workflows/macos-tests.yml .github/workflows/lint.yml .github/workflows/release.yml \
  Tests/BellhopTests/IslandSurfaceTests.swift; do
  expect_runner true "$read_path runs the runner stages" "$read_path"
  expect_runner true "$read_path runs them from the middle of a list" docs/TODO.md "$read_path" Sources/Bellhop/App.swift
  expect true "$read_path is code" "$read_path"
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

# raw DESCRIPTION CODE RUNNER_TESTS INPUT: INPUT goes in as it is, in printf's %b notation.
raw() {
  local desc="$1" want got
  want="$(decision "$2" "$3")"
  got="$(printf '%b' "$4" | "$SCRIPT" 2>&1)" || got="exit $?"
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc (got: $got)"; fi
}
# Input that is not NUL separated is one odd path, so everything runs.
raw "newline separated input is not trusted as two docs paths" true true 'docs/TODO.md\nCONTRIBUTING.md\n'
raw "a last path with no terminating NUL is still judged" true false 'docs/TODO.md\0Sources/Bellhop/App.swift'
raw "a last runner path with no terminating NUL is still judged" true true 'docs/TODO.md\0scripts/test.sh'
raw "a single docs path with no terminating NUL is docs-only" false false 'docs/TODO.md'

# Usage errors exit non-zero and print no verdict, which the workflow treats as "run everything".
rc=0; out="$("$SCRIPT" bogus 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -Eq '^(code|runner_tests)=' <<<"$out"; then ok "an unknown argument exits 2 with no verdict"; else bad "an unknown argument (rc $rc, out: $out)"; fi
rc=0; out="$("$SCRIPT" --diff onlyone 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -Eq '^(code|runner_tests)=' <<<"$out"; then ok "--diff with one argument exits 2 with no verdict"; else bad "--diff with one argument (rc $rc, out: $out)"; fi

# --diff against a throwaway repo.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
repo="$TMP/repo"
git init -q -b main "$repo"
mkdir -p "$repo/Sources/Bellhop" "$repo/docs/screens" "$repo/scripts"
printf 'echo\n' > "$repo/scripts/test.sh"
printf 'let a = 1\n' > "$repo/Sources/Bellhop/Moved.swift"
printf 'doc\n' > "$repo/docs/TODO.md"
printf 'png\n' > "$repo/docs/screens/a.png"
printf 'readme\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"

# diff_verdict DESCRIPTION CODE RUNNER_TESTS: HEAD is compared with base, after the commit made by the caller.
diff_verdict() {
  local desc="$1" want got
  want="$(decision "$2" "$3")"
  got="$(cd "$repo" && "$SCRIPT" --diff "$base" HEAD 2>&1)" || got="exit $?: $got"
  if [ "$got" = "$want" ]; then ok "$desc"; else bad "$desc (wanted code=$2 runner_tests=$3, got: $got)"; fi
}
reset_to_base() { git -C "$repo" reset -q --hard "$base"; git -C "$repo" clean -q -fd; }

printf 'doc2\n' >> "$repo/docs/TODO.md"
git -C "$repo" commit -q -am docs
diff_verdict "--diff: a docs edit is docs-only" false false
reset_to_base

printf 'more\n' >> "$repo/README.md"
git -C "$repo" commit -q -am readme
diff_verdict "--diff: a README edit is code" true false
reset_to_base

printf 'png2\n' >> "$repo/docs/screens/a.png"
git -C "$repo" commit -q -am render
diff_verdict "--diff: a docs/screens edit is code" true false
reset_to_base

git -C "$repo" mv Sources/Bellhop/Moved.swift docs/Moved.md
git -C "$repo" commit -q -m move
diff_verdict "--diff: a Swift file renamed into docs/ still lists the old path, so it is code" true false
reset_to_base

git -C "$repo" commit -q --allow-empty -m empty
diff_verdict "--diff: no changed paths runs everything" true true
reset_to_base

printf 'x\n' > "$repo/docs/we ird.md"
printf 'y\n' > "$repo/docs/"$'caf\xc3\xa9.md'
git -C "$repo" add -A
git -C "$repo" commit -q -m names
diff_verdict "--diff: odd file names on the allowlist (space, non-ASCII) are docs-only" false false
reset_to_base

printf 'more\n' >> "$repo/scripts/test.sh"
git -C "$repo" commit -q -am runner
diff_verdict "--diff: an edit to the test runner runs its stages" true true
reset_to_base

git -C "$repo" mv scripts/test.sh scripts/run.sh
git -C "$repo" commit -q -m rename
diff_verdict "--diff: the test runner renamed away still lists the old path" true true
reset_to_base

rc=0; out="$(cd "$repo" && "$SCRIPT" --diff "$base" no-such-commit 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && ! grep -Eq '^(code|runner_tests)=' <<<"$out"; then ok "--diff: an unknown commit fails with no verdict"; else bad "--diff with an unknown commit (rc $rc, out: $out)"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
