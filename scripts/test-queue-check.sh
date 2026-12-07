#!/usr/bin/env bash
# Tests the bellhop-workstream skill's queue-check.py against throwaway queues in a temp dir.
set -euo pipefail
cd "$(dirname "$0")/.."
CHECK="$PWD/.agents/skills/bellhop-workstream/scripts/queue-check.py"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-queue-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
now="$(date '+%Y-%m-%d %H:%M')"
old="2020-01-01 00:00"

fail=0
out=""
code=0

# queue NAME: a fresh queue with one claimed item, "alpha", that is consistent.
queue() {
  q="$dir/$1"
  mkdir -p "$q/items" "$q/claims/alpha" "$q/archive"
  printf '%s\n' "# Board" "" "| id | Workstream | State | Owner |" "|---|---|---|---|" \
    "| alpha | A | building | me |" > "$q/BOARD.md"
  printf -- '---\nid: alpha\nstate: building\nupdated: %s\n---\n## Log\n- %s me: claimed\n' "$now" "$now" > "$q/items/alpha.md"
  echo "me | now" > "$q/claims/alpha/owner.txt"
}
run() { code=0; out="$(python3 -I "$CHECK" "$q" 2>&1)" || code=$?; }
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

queue clean
run
check "a consistent queue exits 0" test "$code" -eq 0
check "a consistent queue says so" has "Queue consistent: 1 items, 1 claims"

queue mismatch
sed -i '' 's/| building |/| review |/' "$q/BOARD.md"
run
check "a board state that differs from the item is reported" test "$code" -eq 1
check "the mismatch names both states" has "alpha shows 'review', item says 'building'"

queue finished
sed -i '' 's/^state: building/state: installed/' "$q/items/alpha.md"
sed -i '' 's/| building |/| installed |/' "$q/BOARD.md"
run
check "a claim on a finished item is reported" has "claims/alpha: item is installed; the owner deletes the claim"

queue noclaim
rmdir "$q/claims/alpha" 2>/dev/null || { rm "$q/claims/alpha/owner.txt"; rmdir "$q/claims/alpha"; }
run
check "an active item without a claim is reported" has "items/alpha.md: state building but no claims/alpha/"

queue stray
printf '\nSome prose.\n| beta | B | queued | - |\n' >> "$q/BOARD.md"
run
check "a board row outside the table is reported" has "row is outside the table"
check "a board row without an item is reported" has "row beta has no items/beta.md"

queue norow
printf -- '---\nid: beta\nstate: queued\nupdated: %s\n---\n' "$now" > "$q/items/beta.md"
run
check "an open item without a board row is reported" has "items/beta.md: open item (queued) has no board row"

queue stale
sed -i '' "s/^- $now /- $old /" "$q/items/alpha.md"
run
check "a claim idle for over two hours is reported" has "claims/alpha: last log line"

queue orphan
mkdir "$q/claims/ghost"
run
check "a claim without an item is reported" has "claims/ghost: no items/ghost.md"

queue archive
sed -i '' 's/^state: building/state: done/; s/^updated: .*/updated: 2020-01-01 00:00/' "$q/items/alpha.md"
rmdir "$q/claims/alpha" 2>/dev/null || { rm "$q/claims/alpha/owner.txt"; rmdir "$q/claims/alpha"; }
sed -i '' '/| alpha |/d' "$q/BOARD.md"
run
check "a finished item over a day old is reported" has "move it to archive/"

[ "$fail" -eq 0 ] && echo "queue-check tests passed"
exit "$fail"
