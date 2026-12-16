#!/usr/bin/env bash
# Run the whole suite: Swift Testing, hook end-to-end, release packaging and cask generation.
#   scripts/test.sh                       everything
#   scripts/test.sh unit                  Swift tests only
#   scripts/test.sh unit --filter PATTERN Swift tests whose id matches PATTERN (swift test --filter), for focused runs
#   scripts/test.sh hook                  scripts/test-hook.sh only
#   (the full run also covers the other scripts/test-*.sh: release, relaunch, build, cask, gate, worktree, install-main, test-runner)
#
# BELLHOP_SWIFTPM_FLAGS holds extra SwiftPM flags, split on spaces, for every swift test and swift build
# call here. In a sandbox that blocks SwiftPM's nested sandbox, use BELLHOP_SWIFTPM_FLAGS=--disable-sandbox.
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
  # The hosted UI tests and relay tests share the main actor. Running them all at once can hit
  # test time limits while that actor is busy rendering or driving AppKit.
  swift test ${swiftpm[@]+"${swiftpm[@]}"} --no-parallel ${filter[@]+"${filter[@]}"} ${flags[@]+"${flags[@]}"}
fi

if [ "$what" != unit ]; then
  swift build ${swiftpm[@]+"${swiftpm[@]}"} --product bellhop-hook
  python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook
  scripts/test-hook.sh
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
  bash scripts/test-test-runner.sh
fi
