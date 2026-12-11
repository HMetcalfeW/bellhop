#!/usr/bin/env bash
# The merge gate as one command, for the checkout it runs in:
#   1. release build from a fresh build path, failing on any compiler warning
#   2. scripts/test.sh (everything) under throwaway homes, RUNS times; a run whose log has no
#      "Test run with N tests ... passed" line fails the gate
#   3. a snapshot render from that release binary (`Bellhop --snapshot`), listing images that are
#      new or stale against docs/screens. Changed images are for you to open and look at.
#
#   scripts/gate.sh [--out DIR] [--runs N]     DIR defaults to a new temp dir; N defaults to 1
#
# The release build uses its own build path because SwiftPM prints a warning only when it
# compiles the file, so a cached .build can hide warnings. Expect a full release compile.
# In a sandboxed agent that blocks SwiftPM's nested sandbox, set BELLHOP_SWIFTPM_FLAGS=--disable-sandbox.
# Exit 0 only when every step passed. Logs and renders stay in DIR.
# Test seams (scripts/test-gate.sh): BELLHOP_GATE_SWIFT (default swift) and BELLHOP_GATE_TEST
# (default scripts/test.sh). The test command gets BELLHOP_TEST_HOMES_PROVIDED=1 and the four homes.
set -euo pipefail

abs() { case "$1" in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
out="" runs=1
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] || { echo "Usage: scripts/gate.sh [--out DIR] [--runs N]" >&2; exit 2; }
           out="$(abs "$2")"; shift 2 ;;
    --runs) [ $# -ge 2 ] || { echo "Usage: scripts/gate.sh [--out DIR] [--runs N]" >&2; exit 2; }
            runs="$2"; shift 2 ;;
    *) echo "Usage: scripts/gate.sh [--out DIR] [--runs N]" >&2; exit 2 ;;
  esac
done
case "$runs" in ''|*[!0-9]*|0) echo "--runs needs a positive number" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.."
swift_cmd="${BELLHOP_GATE_SWIFT:-swift}"
test_cmd="${BELLHOP_GATE_TEST:-scripts/test.sh}"
[ -n "$out" ] || out="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-gate.XXXXXX")"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
read -r -a swiftpm <<<"${BELLHOP_SWIFTPM_FLAGS:-}"

head="$(git rev-parse HEAD)"
dirty=""; [ -z "$(git status --porcelain)" ] || dirty=" + uncommitted changes"
echo "Gate for $head$dirty; logs in $out"

echo "== release build (fresh build path)"
if ! "$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} >"$out/release.log" 2>&1; then
  tail -n 30 "$out/release.log"; echo "FAIL release build"; exit 1
fi
if grep -E 'warning: ' "$out/release.log" >"$out/warnings.txt"; then
  cat "$out/warnings.txt"; echo "FAIL $(wc -l <"$out/warnings.txt" | tr -d ' ') release warning(s)"; exit 1
fi
echo "ok   0 warnings"

for ((run = 1; run <= runs; run++)); do
  home="$out/run-$run/home"
  mkdir -p "$home/bellhop" "$home/codex"
  echo "== $test_cmd ($run of $runs), temp home $home"
  # BELLHOP_TEST_HOMES_PROVIDED tells test.sh to use these homes, kept under $out, instead of making its own.
  # -u: a floor or seam inherited from the caller must not weaken the gate's test run.
  if ! env -u BELLHOP_TEST_MIN_TESTS -u BELLHOP_TEST_SWIFT -u BELLHOP_TEST_STAGE_DIR \
      -u BELLHOP_TEST_MOUNT -u BELLHOP_TEST_DETACH -u BELLHOP_TEST_RM BELLHOP_TEST_HOMES_PROVIDED=1 HOME="$home" CFFIXED_USER_HOME="$home" BELLHOP_HOME="$home/bellhop" CODEX_HOME="$home/codex" \
      "$test_cmd" >"$out/test-$run.log" 2>&1; then
    tail -n 40 "$out/test-$run.log"; echo "FAIL $test_cmd run $run (log: $out/test-$run.log)"; exit 1
  fi
  count_line="$(grep -Eo 'Test run with [0-9,]+ tests?[^.]*passed' "$out/test-$run.log" | tail -n 1 || true)"
  [ -n "$count_line" ] || {
    tail -n 40 "$out/test-$run.log"
    echo "FAIL $test_cmd run $run printed no \"Test run with N tests ... passed\" line (log: $out/test-$run.log)"; exit 1; }
  echo "ok   $count_line"
done

echo "== snapshots"
bin="$("$swift_cmd" build -c release --build-path "$out/release-build" ${swiftpm[@]+"${swiftpm[@]}"} --show-bin-path)"
shots="$out/snapshots"
# Only ever `--snapshot DIR`: any other launch starts a second live island.
"$bin/Bellhop" --snapshot "$shots" >"$out/snapshots.log" 2>&1 || {
  tail -n 20 "$out/snapshots.log"; echo "FAIL snapshot render (log: $out/snapshots.log)"; exit 1; }
pngs() { find "$1" -maxdepth 1 -name '*.png' -exec basename {} \; | sort; }
pngs "$shots" >"$out/rendered.txt"
[ -s "$out/rendered.txt" ] || { echo "FAIL snapshot render produced no PNGs"; exit 1; }
pngs docs/screens >"$out/committed.txt"
echo "$(wc -l <"$out/rendered.txt" | tr -d ' ') images rendered to $shots"
comm -23 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/NEW    /'
comm -13 "$out/rendered.txt" "$out/committed.txt" | sed 's/^/STALE  /'
echo "Open the NEW images and every image the change could affect (see the bellhop-snapshots skill)."
echo "PASS $head$dirty"
