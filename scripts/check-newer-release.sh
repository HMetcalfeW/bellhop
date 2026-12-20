#!/usr/bin/env bash
# Require both the release version and Sparkle build number to advance.
set -euo pipefail
export LC_ALL=C

fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -eq 3 ] || fail 'Usage: scripts/check-newer-release.sh PREVIOUS_ARCHIVE VERSION BUILD'

number='(0|[1-9][0-9]*)'
version_pattern="$number\.$number\.$number"
build_pattern='[1-9][0-9]*'
maximum_build=9223372036854775807 # Sparkle compares build numbers as signed 64-bit integers.

# Compare whole decimal strings so large version components cannot wrap in shell arithmetic.
greater() {
  [ "${#1}" -gt "${#2}" ] || { [ "${#1}" -eq "${#2}" ] && [[ "$1" > "$2" ]]; }
}

[[ "$2" =~ ^$version_pattern$ && "$3" =~ ^$build_pattern$ ]] || fail 'Invalid release version or build.'
if greater "$3" "$maximum_build"; then
  fail "The release build must be at most $maximum_build."
fi
[ -n "$1" ] || exit 0
[[ "$1" =~ ^Bellhop-($version_pattern)-($build_pattern)\.zip$ ]] || fail 'Invalid previous release archive name.'
previous_version=${BASH_REMATCH[1]}
previous_build=${BASH_REMATCH[5]}

if greater "$previous_build" "$maximum_build"; then
  fail "The previous release build must be at most $maximum_build."
fi
greater "$3" "$previous_build" || fail 'The release build must be greater than the latest build.'
IFS=. read -r -a old <<< "$previous_version"
IFS=. read -r -a new <<< "$2"
for index in 0 1 2; do
  if [ "${new[$index]}" != "${old[$index]}" ]; then
    greater "${new[$index]}" "${old[$index]}" || fail 'The release version must be greater than the latest version.'
    exit 0
  fi
done
fail 'The release version must be greater than the latest version.'
