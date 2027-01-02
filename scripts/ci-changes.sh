#!/usr/bin/env bash
# Decides what a change needs from the macOS suite, printing "code=true|false", "runner_tests=true|false" and
# "script_tests=true|false" for .github/workflows/macos-tests.yml.
#   scripts/ci-changes.sh                    changed paths on stdin, NUL separated (git diff -z)
#   scripts/ci-changes.sh --diff BASE HEAD   the paths that differ between two commits
#
# It errs towards running: code=false only when the list is non-empty and every path is on the docs
# allowlist. The workflow treats a non-zero exit as "run the suite".
#
# Keep a file OUT of the docs allowlist when a test or script reads it (README.md, docs/screens) or when it
# describes or drives the checks (AGENTS.md, ARCHITECTURE.md, .agents/, .github/, this script and its test).
#
# runner_tests is true for a path the test-entry or hang-guard stages read, and for an empty list or a path
# not in `git diff -z` form.
#
# script_tests=false only when the list is non-empty and every path is one that no hook or script stage of
# scripts/test.sh reads, so a pull request can go without them. It is true whenever runner_tests is.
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

# What test-test-entry.sh and test-hang-guard.sh read. A missing entry lets a pull request break them unseen
# until main runs. All of scripts/test-* counts because their names are checked against test.sh's stages,
# and IslandSurfaceTests.swift counts because it is read to check the annotations test.sh writes.
affects_runner_tests() { # PATH
  case "$1" in
    scripts/test.sh|scripts/hang-guard.sh|scripts/signal-box.bash|scripts/build-slot.py|scripts/blocking-test-suites.txt|scripts/test-*) return 0 ;;
    scripts/ci-changes.sh|.github/workflows/*) return 0 ;;
    Tests/BellhopTests/IslandSurfaceTests.swift|Tests/TestOrphanGuard/*) return 0 ;;
    # Another spelling of a path, or several in one, could hide any of the above.
    /*|./*|'"'*|*$'\n'*|../*|*/../*) return 0 ;;
  esac
  return 1
}

# What no stage of the macOS `scripts` group reads. test-hook.sh's search of all of Sources/ for auth.json
# is the one exception, and check-banned.sh makes the same search on every pull request. The paths
# affects_runner_tests names stay out whatever this says.
skips_script_tests() { # PATH
  case "$1" in
    Sources/Bellhop/*|Tests/BellhopTests/*.swift|docs/screens/*|README.md) return 0 ;;
  esac
  is_docs "$1"
}

decide() { # reads NUL-separated paths on stdin
  local p seen=0 code=false runner_tests=false script_tests=false
  # `|| [ -n "$p" ]` keeps a final path that has no terminating NUL; dropping it could hide a code path.
  while IFS= read -r -d '' p || [ -n "$p" ]; do
    [ -n "$p" ] || continue
    seen=1
    is_docs "$p" || code=true
    skips_script_tests "$p" || script_tests=true
    # Also covers an oddly spelled path, which could name any file.
    ! affects_runner_tests "$p" || { runner_tests=true; script_tests=true; }
  done
  if [ "$seen" -eq 0 ]; then
    code=true
    runner_tests=true
    script_tests=true
  fi
  echo "code=$code"
  echo "runner_tests=$runner_tests"
  echo "script_tests=$script_tests"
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
