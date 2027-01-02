#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."

check() {
  local expected="$1" status=0 result
  result="$(scripts/check-newer-release.sh "$2" "$3" "$4" 2>&1)" || status=$?
  if [ "$status" -ne "$expected" ]; then
    printf 'FAIL: expected exit %s, got %s for %s → %s (%s)\n' "$expected" "$status" "$2" "$3" "$4" >&2
    exit 1
  fi
  if [[ "$result" != *"${5:-}"* ]]; then
    printf 'FAIL: expected diagnostic %s, got %s\n' "$5" "$result" >&2
    exit 1
  fi
}

check 0 '' 0.1.0 1
check 0 Bellhop-0.2.0-2.zip 0.3.0 3
check 0 Bellhop-0.9.0-9.zip 0.10.0 10
check 0 Bellhop-0.2.10-2.zip 0.2.11 3
check 0 Bellhop-0.99.99-9223372036854775806.zip 1.0.0 9223372036854775807
check 0 Bellhop-99999999999999999999.0.0-2.zip 100000000000000000000.0.0 3
check 0 '' 0.1.0 9223372036854775807
check 1 '' 0.1.0 9223372036854775808 'The release build must be at most 9223372036854775807.'
check 1 Bellhop-0.2.0-2.zip 0.3.0 10000000000000000000 'The release build must be at most 9223372036854775807.'
check 1 Bellhop-0.2.0-9223372036854775808.zip 0.3.0 9223372036854775807 \
  'The previous release build must be at most 9223372036854775807.'
check 1 Bellhop-0.2.0-9223372036854775807.zip 0.3.0 9223372036854775807 \
  'The release build must be greater than the latest build.'
check 1 Bellhop-0.2.0-2.zip 0.3.0 2
check 1 Bellhop-0.2.0-2.zip 0.3.0 1
check 1 Bellhop-0.2.0-2.zip 0.2.0 3
check 1 Bellhop-0.2.0-2.zip 0.1.9 3
check 1 Bellhop-0.2.0-2.zip 0.3.0 many
check 1 Bellhop-0.2.0-2.zip 0.3.0 03
check 1 Bellhop-0.2.0-2.zip 0.03.0 3
check 1 Bellhop-0.2.0-rc.1-2.zip 0.3.0 3
check 1 '' 0.3.0 0
check 1 '' 0.3.0-rc.1 3
echo 'PASS: newer release checks'
