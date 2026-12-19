#!/usr/bin/env bash
# Tests scripts/ci-changes.sh: which changed paths need the macOS suite. The stdin cases pipe real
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

# expect VERDICT DESCRIPTION PATH...: the paths go in NUL separated.
expect() {
  local want="$1" desc="$2" got
  shift 2
  got="$( { [ $# -eq 0 ] || printf '%s\0' "$@"; } | "$SCRIPT" 2>&1)" || got="exit $?: $got"
  if [ "$got" = "code=$want" ]; then ok "$desc"; else bad "$desc (wanted code=$want, got: $got)"; fi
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

# Input that is not NUL separated is one odd path, so it is code.
got="$(printf 'docs/TODO.md\nCONTRIBUTING.md\n' | "$SCRIPT" 2>&1)" || got="exit $?"
if [ "$got" = "code=true" ]; then ok "newline separated input is not trusted as two docs paths"; else bad "newline separated input (got: $got)"; fi

got="$(printf 'docs/TODO.md\0Sources/Bellhop/App.swift' | "$SCRIPT" 2>&1)" || got="exit $?"
if [ "$got" = "code=true" ]; then ok "a last path with no terminating NUL is still judged"; else bad "unterminated last path (got: $got)"; fi
got="$(printf 'docs/TODO.md' | "$SCRIPT" 2>&1)" || got="exit $?"
if [ "$got" = "code=false" ]; then ok "a single docs path with no terminating NUL is docs-only"; else bad "unterminated docs path (got: $got)"; fi

# Usage errors exit non-zero and print no verdict, which the workflow treats as "run the suite".
rc=0; out="$("$SCRIPT" bogus 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q '^code=' <<<"$out"; then ok "an unknown argument exits 2 with no verdict"; else bad "an unknown argument (rc $rc, out: $out)"; fi
rc=0; out="$("$SCRIPT" --diff onlyone 2>&1)" || rc=$?
if [ "$rc" -eq 2 ] && ! grep -q '^code=' <<<"$out"; then ok "--diff with one argument exits 2 with no verdict"; else bad "--diff with one argument (rc $rc, out: $out)"; fi

# --diff against a throwaway repo.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
repo="$TMP/repo"
git init -q -b main "$repo"
mkdir -p "$repo/Sources/Bellhop" "$repo/docs/screens"
printf 'let a = 1\n' > "$repo/Sources/Bellhop/Moved.swift"
printf 'doc\n' > "$repo/docs/TODO.md"
printf 'png\n' > "$repo/docs/screens/a.png"
printf 'readme\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
base="$(git -C "$repo" rev-parse HEAD)"

# diff_verdict DESCRIPTION WANT: HEAD is compared with base, after the commit made by the caller.
diff_verdict() {
  local desc="$1" want="$2" got
  got="$(cd "$repo" && "$SCRIPT" --diff "$base" HEAD 2>&1)" || got="exit $?: $got"
  if [ "$got" = "code=$want" ]; then ok "$desc"; else bad "$desc (wanted code=$want, got: $got)"; fi
}
reset_to_base() { git -C "$repo" reset -q --hard "$base"; git -C "$repo" clean -q -fd; }

printf 'doc2\n' >> "$repo/docs/TODO.md"
git -C "$repo" commit -q -am docs
diff_verdict "--diff: a docs edit is docs-only" false
reset_to_base

printf 'more\n' >> "$repo/README.md"
git -C "$repo" commit -q -am readme
diff_verdict "--diff: a README edit is code" true
reset_to_base

printf 'png2\n' >> "$repo/docs/screens/a.png"
git -C "$repo" commit -q -am render
diff_verdict "--diff: a docs/screens edit is code" true
reset_to_base

git -C "$repo" mv Sources/Bellhop/Moved.swift docs/Moved.md
git -C "$repo" commit -q -m move
diff_verdict "--diff: a Swift file renamed into docs/ still lists the old path, so it is code" true
reset_to_base

git -C "$repo" commit -q --allow-empty -m empty
diff_verdict "--diff: no changed paths is code" true
reset_to_base

printf 'x\n' > "$repo/docs/we ird.md"
printf 'y\n' > "$repo/docs/"$'caf\xc3\xa9.md'
git -C "$repo" add -A
git -C "$repo" commit -q -m names
diff_verdict "--diff: odd file names on the allowlist (space, non-ASCII) are docs-only" false
reset_to_base

rc=0; out="$(cd "$repo" && "$SCRIPT" --diff "$base" no-such-commit 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && ! grep -q '^code=' <<<"$out"; then ok "--diff: an unknown commit fails with no verdict"; else bad "--diff with an unknown commit (rc $rc, out: $out)"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
