#!/usr/bin/env bash
# Run the whole suite: Swift Testing, hook end-to-end, release packaging and cask generation.
#   scripts/test.sh                       everything
#   scripts/test.sh unit                  Swift tests only
#   scripts/test.sh unit --filter PATTERN Swift tests whose id matches PATTERN (swift test --filter), for focused runs
#   scripts/test.sh hook                  scripts/test-task-hook.py and scripts/test-hook.sh only
#   (the full run also covers the other scripts/test-*.sh: release, relaunch, build, cask, gate, worktree, install-main, hang-guard)
#
# BELLHOP_SWIFTPM_FLAGS holds extra SwiftPM flags, split on spaces, for every swift test and swift build
# call here. In a sandbox that blocks SwiftPM's nested sandbox, use BELLHOP_SWIFTPM_FLAGS=--disable-sandbox.
#
# BELLHOP_TEST_HANG_SECONDS (default 300) is how long swift test, test-task-hook.py and test-hook.sh may print nothing
# before scripts/hang-guard.sh stops them, names the tests that did not finish and exits 124. Silence
# is counted from "Test run started", not from the start of the build.
#
# With only the Command Line Tools (no Xcode), Swift Testing lives in a private
# Frameworks dir that SwiftPM doesn't search, and plain `swift test` builds but
# silently runs nothing. The extra flags below fix that; with Xcode they are harmless.
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:-all}"
[ $# -eq 0 ] || shift
filter=()
if [ "${1:-}" = --filter ]; then
  [ -n "${2:-}" ] && [ "$what" = unit ] || { echo "Usage: scripts/test.sh unit --filter PATTERN" >&2; exit 2; }
  filter=(--filter "$2")
  shift 2
fi
[ $# -eq 0 ] || { echo "Usage: scripts/test.sh [all|unit|hook] [--filter PATTERN, unit only]" >&2; exit 2; }
read -r -a swiftpm <<<"${BELLHOP_SWIFTPM_FLAGS:-}"

if [ "$what" != hook ]; then
  flags=()
  CLT=/Library/Developer/CommandLineTools/Library/Developer
  if [ -d "$CLT/Frameworks/Testing.framework" ]; then
    flags=(-Xswiftc -F"$CLT/Frameworks"
           -Xlinker -rpath -Xlinker "$CLT/Frameworks"
           -Xlinker -rpath -Xlinker "$CLT/usr/lib")
  fi
  # swift test prints in large blocks when stdout is a pipe, so the guard watches Swift Testing's
  # event file, which is written as the events happen.
  events="$(mktemp "${TMPDIR:-/tmp}/bellhop-test-events.XXXXXXXX")"
  trap 'rm -f "$events"' EXIT
  scripts/hang-guard.sh --after 'Test run started' --events "$events" -- \
    swift test ${swiftpm[@]+"${swiftpm[@]}"} ${filter[@]+"${filter[@]}"} ${flags[@]+"${flags[@]}"} \
    --event-stream-output-path "$events" --event-stream-version 0
fi

if [ "$what" != unit ]; then
  swift build ${swiftpm[@]+"${swiftpm[@]}"} --product bellhop-hook
  scripts/hang-guard.sh -- python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook
  scripts/hang-guard.sh -- scripts/test-hook.sh
fi

if [ "$what" = all ]; then
  scripts/test-release.sh
  bash scripts/test-release-workflow.sh
  bash scripts/test-homebrew-cask.sh
  bash scripts/test-relaunch.sh
  bash scripts/test-build.sh
  bash scripts/test-gate.sh
  bash scripts/test-worktree.sh
  bash scripts/test-install-main.sh
  bash scripts/test-hang-guard.sh
fi
