#!/usr/bin/env bash
# Run the whole suite: Swift Testing, hook end-to-end, release packaging and cask generation.
#   scripts/test.sh            everything
#   scripts/test.sh unit       Swift tests only
#   scripts/test.sh hook       scripts/test-hook.sh only
#   (the full run also covers scripts/test-release.sh, scripts/test-relaunch.sh and scripts/test-homebrew-cask.sh)
#
# With only the Command Line Tools (no Xcode), Swift Testing lives in a private
# Frameworks dir that SwiftPM doesn't search, and plain `swift test` builds but
# silently runs nothing. The extra flags below fix that; with Xcode they are harmless.
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:-all}"

if [ "$what" != hook ]; then
  flags=()
  CLT=/Library/Developer/CommandLineTools/Library/Developer
  if [ -d "$CLT/Frameworks/Testing.framework" ]; then
    flags=(-Xswiftc -F"$CLT/Frameworks"
           -Xlinker -rpath -Xlinker "$CLT/Frameworks"
           -Xlinker -rpath -Xlinker "$CLT/usr/lib")
  fi
  swift test ${flags[@]+"${flags[@]}"}
fi

if [ "$what" != unit ]; then
  swift build --product bellhop-hook
  python3 -I scripts/test-task-hook.py .build/debug/bellhop-hook
  scripts/test-hook.sh
fi

if [ "$what" = all ]; then
  scripts/test-release.sh
  bash scripts/test-homebrew-cask.sh
  bash scripts/test-relaunch.sh
fi
