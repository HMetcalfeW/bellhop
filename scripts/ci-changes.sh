#!/usr/bin/env bash
# Decides what a change needs from the macOS test suite. Prints two lines, "code=true|false" and
# "runner_tests=true|false", for .github/workflows/macos-tests.yml to read.
#
#   scripts/ci-changes.sh                    changed paths on stdin, separated by NUL (git diff -z)
#   scripts/ci-changes.sh --diff BASE HEAD   the paths that differ between two commits
#
# For code, the default is "code": the answer is false only when the list is non-empty and every path
# is on the docs allowlist below. An empty list, an unknown path, a path git has quoted, a failed
# `git diff` and a bad argument all give code=true or a non-zero exit, and the workflow treats a
# non-zero exit as "run the suite".
#
# Keep a file OUT of the allowlist when a test or script reads it. README.md is read by
# SetupFlowTests, docs/screens holds renders that scripts/gate.sh compares, and AGENTS.md,
# ARCHITECTURE.md, .agents/ and everything under .github/ describe or drive the checks themselves,
# and so do scripts/ci-changes.sh and scripts/test-ci-changes.sh (the workflow also forces the suite
# for a diff that touches them or .github/, without asking this script).
#
# runner_tests says whether the test-entry and hang-guard stages, which test only the test runner,
# can give a different result: it is true when a path is one they read, and for an empty list or a
# path that is not in the form `git diff -z` prints.
set -euo pipefail

is_docs() { # PATH
  local p="$1" rest
  case "$p" in
    CONTRIBUTING.md|CODE_OF_CONDUCT.md|SECURITY.md|MAINTAINERS.md) return 0 ;;
    docs/remote/PROTOCOL.md) return 0 ;;
    docs/*.md) rest="${p#docs/}"; [[ "$rest" != */* ]] && return 0 ;;
  esac
  return 1
}

# What scripts/test-test-entry.sh and scripts/test-hang-guard.sh read. Keep this list in step with
# them: a missing entry lets a pull request break them unseen until main runs.
# Every scripts/test-* is here because test-test-entry.sh compares their names on disk with the stages
# in test.sh, and it reads IslandSurfaceTests.swift to check the annotations test.sh writes.
affects_runner_tests() { # PATH
  case "$1" in
    scripts/test.sh|scripts/hang-guard.sh|scripts/blocking-test-suites.txt|scripts/test-*) return 0 ;;
    scripts/ci-changes.sh|.github/workflows/*) return 0 ;;
    Tests/BellhopTests/IslandSurfaceTests.swift) return 0 ;;
    # Another spelling of a path, or several in one, could hide any of the above.
    /*|./*|'"'*|*$'\n'*|../*|*/../*) return 0 ;;
  esac
  return 1
}

decide() { # reads NUL-separated paths on stdin
  local p seen=0 code=false runner_tests=false
  # `|| [ -n "$p" ]` keeps a final path that has no terminating NUL; dropping it could hide a code path.
  while IFS= read -r -d '' p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    seen=1
    is_docs "$p" || code=true
    ! affects_runner_tests "$p" || runner_tests=true
  done
  if [ "$seen" -eq 0 ]; then
    code=true
    runner_tests=true
  fi
  echo "code=$code"
  echo "runner_tests=$runner_tests"
}

if [ "${1:-}" = --diff ]; then
  [ $# -eq 3 ] || { echo "Usage: scripts/ci-changes.sh [--diff BASE HEAD]" >&2; exit 2; }
  # --no-renames lists both sides of a move, so a file moved out of Sources/ into docs/ still shows
  # its old path. core.quotePath is moot with -z.
  list="$(mktemp "${TMPDIR:-/tmp}/ci-changes.XXXXXX")"
  trap 'rm -f "$list"' EXIT
  git diff --no-renames --name-only -z "$2" "$3" -- >"$list"
  decide <"$list"
elif [ $# -eq 0 ]; then
  decide
else
  echo "Usage: scripts/ci-changes.sh [--diff BASE HEAD]" >&2
  exit 2
fi
