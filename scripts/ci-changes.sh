#!/usr/bin/env bash
# Decides whether a change needs the macOS test suite. Prints one line, "code=true" or
# "code=false", for .github/workflows/macos-tests.yml to read.
#
#   scripts/ci-changes.sh                    changed paths on stdin, separated by NUL (git diff -z)
#   scripts/ci-changes.sh --diff BASE HEAD   the paths that differ between two commits
#
# The default is "code": the answer is false only when the list is non-empty and every path is on
# the docs allowlist below. An empty list, an unknown path, a path git has quoted, a failed
# `git diff` and a bad argument all give code=true or a non-zero exit, and the workflow treats a
# non-zero exit as "run the suite".
#
# Keep a file OUT of the allowlist when a test or script reads it. README.md is read by
# SetupFlowTests, docs/screens holds renders that scripts/gate.sh compares, and AGENTS.md,
# ARCHITECTURE.md, .agents/ and everything under .github/ describe or drive the checks themselves,
# and so do scripts/ci-changes.sh and scripts/test-ci-changes.sh (the workflow also forces the suite
# for a diff that touches them or .github/, without asking this script).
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

decide() { # reads NUL-separated paths on stdin
  local p seen=0
  # `|| [ -n "$p" ]` keeps a final path that has no terminating NUL; dropping it could hide a code path.
  while IFS= read -r -d '' p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    seen=1
    if ! is_docs "$p"; then
      echo "code=true"
      return 0
    fi
  done
  if [ "$seen" -eq 0 ]; then
    echo "code=true"
  else
    echo "code=false"
  fi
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
