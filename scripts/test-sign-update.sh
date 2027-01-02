#!/usr/bin/env bash
# Exercise the pinned signer with disposable synthetic material held only in memory.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."
# shellcheck source=/dev/null
. scripts/test-linked-fakes.bash

sign="$PWD/scripts/sign-update.sh"
verify="$PWD/scripts/verify-update-signature.swift"
real_signer="$PWD/.build/artifacts/sparkle/Sparkle/bin/sign_update"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-sign-update.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ -x "$real_signer" ] || fail 'Missing pinned Sparkle sign_update. Run swift build first.'
key_pipe_only() { ! grep -qF '<<' "$1"; }
key_pipe_only "$sign" || fail 'The signing script must not contain a here-document or here-string.'
printf 'printf "%%s" <<< example\n' > "$scratch/mutation.sh"
key_pipe_only "$scratch/mutation.sh" && fail 'The key pipe check accepted a here-string.'

unset key
fixture="$(swift -e 'import CryptoKit; import Foundation
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString())
print(key.publicKey.rawRepresentation.base64EncodedString())
print(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())')"
key=${fixture%%$'\n'*}
rest=${fixture#*$'\n'}
public_key=${rest%%$'\n'*}
other_key=${rest#*$'\n'}
unset fixture

mkdir "$scratch/bin"
cat > "$scratch/bin/date" <<'STUB'
#!/bin/bash
[ "$#" -eq 2 ] && [ "$1" = -u ] || exit 1
printf '%s\n' 'Tue, 15 Dec 2026 18:00:00 +0000'
STUB
link_fakes "$scratch/bin/date"
export PATH="$scratch/bin:$PATH"

feed_url=https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml
archive="$scratch/Bellhop-0.3.0-3.zip"
output="$scratch/appcast.xml"
make_archive() {
  python3 - "$@" <<'PY'
import plistlib, sys, zipfile

file, key, version, build, minimum, feed, *integer_fields = sys.argv[1:]
info = {
    "CFBundleShortVersionString": version,
    "CFBundleVersion": build,
    "LSMinimumSystemVersion": minimum,
    "SUPublicEDKey": key,
}
if feed:
    info["SUFeedURL"] = feed
for field in integer_fields:
    info[field] = 3
with zipfile.ZipFile(file, "w") as archive:
    archive.writestr("Bellhop.app/Contents/Info.plist", plistlib.dumps(info))
PY
}
make_archive "$archive" "$public_key" 0.3.0 3 14.0 "$feed_url"

cat > "$scratch/bin/record-signer" <<'STUB'
#!/bin/bash
set -eu
printf '%s\n' "${3-}" >> "$CALLS"
[ "${SPARKLE_ED_PRIVATE_KEY+set}${key+set}" = '' ] || exit 1
[ "$1" = --ed-key-file ] && [ "$2" = - ] && [ "$#" -ge 3 ] && [ "$#" -le 4 ] || exit 1
exec "$REAL_SIGNER" "$@"
STUB
link_fakes "$scratch/bin/record-signer"
export REAL_SIGNER="$real_signer" CALLS="$scratch/calls"

# Match the workflow's unset environment and missing newline; the second call matches Keychain.
sign_as_workflow() {
  SPARKLE_ED_PRIVATE_KEY=$key
  printf '%s' "$SPARKLE_ED_PRIVATE_KEY" |
    env -u SPARKLE_ED_PRIVATE_KEY BELLHOP_SIGN_UPDATE="$scratch/bin/record-signer" /bin/bash -a "$sign" "$archive" "$output"
}
result="$(sign_as_workflow 2>&1)" || fail 'Signing fixture without a trailing newline failed.'
[[ "$result" != *"$key"* ]] || fail 'The signing key appeared in output.'
[ "$(wc -l < "$CALLS" | tr -d '[:space:]')" -eq 3 ] || fail 'Expected archive signing, feed signing and feed verification.'

result="$(printf '%s\n' "$key" | "$sign" "$archive" "$scratch/newline.xml" 2>&1)" || fail 'Signing fixture with a trailing newline failed.'
[[ "$result" != *"$key"* ]] || fail 'The signing key appeared in output.'
cmp -s "$output" "$scratch/newline.xml" || fail 'The two stdin formats produced different feeds.'
printf '%s' "$key" | "$real_signer" --ed-key-file - --verify "$output" >/dev/null

signature="$(python3 - "$output" "$archive" <<'PY'
from pathlib import Path
import sys, xml.etree.ElementTree as ET

feed, archive = map(Path, sys.argv[1:])
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = ET.parse(feed).findall("./channel/item")
assert len(items) == 1
item = items[0]
assert item.findtext("title") == "0.3.0"
assert item.findtext("pubDate") == "Tue, 15 Dec 2026 18:00:00 +0000"
assert item.findtext("link") == "https://github.com/HMetcalfeW/bellhop/releases/tag/v0.3.0"
assert item.findtext(ns + "version") == "3"
assert item.findtext(ns + "shortVersionString") == "0.3.0"
assert item.findtext(ns + "minimumSystemVersion") == "14.0"
enclosure = item.find("enclosure")
assert enclosure.get("length") == str(archive.stat().st_size)
assert enclosure.get("type") == "application/octet-stream"
assert enclosure.get("url") == "https://github.com/HMetcalfeW/bellhop/releases/download/v0.3.0/" + archive.name
print(enclosure.get(ns + "edSignature"))
PY
)"
swift "$verify" "$public_key" "$archive" "$signature"
cp "$archive" "$scratch/changed.zip"
printf 'changed' >> "$scratch/changed.zip"
check_verify_failure() {
  local expected="$1" status=0
  shift
  swift "$verify" "$@" >/dev/null 2>&1 || status=$?
  [ "$status" -eq "$expected" ] || fail "Verifier returned $status, expected $expected."
}
check_verify_failure 1 "$public_key" "$scratch/changed.zip" "$signature"
check_verify_failure 1 "$other_key" "$archive" "$signature"
check_verify_failure 1 "$public_key" "$archive" 'bad signature'
check_verify_failure 2

check_sign_failure() {
  local label="$1" input="$2" bad_archive="$3" result
  if result="$(printf '%s' "$input" | "$sign" "$bad_archive" "$scratch/rejected.xml" 2>&1)"; then
    fail "Accepted $label."
  fi
  [[ "$result" != *"$key"* ]] || fail 'The signing key appeared in a diagnostic.'
  [[ "$result" = *"${4:-}"* ]] || fail "Unexpected diagnostic for $label."
  [ ! -e "$scratch/rejected.xml" ] || fail "An appcast was written for $label."
}
check_sign_failure 'an empty key' '' "$archive"
check_sign_failure 'a two-line key' "$key"$'\n'"$key" "$archive"
check_sign_failure 'a second newline' "$key"$'\n\n' "$archive"
check_sign_failure 'a key with other characters' "$key!" "$archive"
if printf '%s\0' "$key" | "$sign" "$archive" "$scratch/rejected.xml" >/dev/null 2>&1; then
  fail 'Accepted NUL in key input.'
fi
cp "$archive" "$scratch/Bellhop-0.3.0-rc.1-3.zip"
check_sign_failure 'a prerelease archive name' "$key" "$scratch/Bellhop-0.3.0-rc.1-3.zip"
if printf '%s' "$key" | "$sign" "$archive" "$output" >/dev/null 2>&1; then
  fail 'Accepted an existing output.'
fi
cmp -s "$output" "$scratch/newline.xml" || fail 'The existing appcast was modified.'

python3 - "$sign" "$archive" "$scratch/rejected.xml" <<'PY'
import os, pty, subprocess, sys
master, slave = pty.openpty()
try:
    result = subprocess.run(sys.argv[1:], stdin=slave, capture_output=True, check=False)
finally:
    os.close(slave)
    os.close(master)
assert result.returncode != 0 and b"Pipe the Sparkle signing key" in result.stderr
PY
[ ! -e "$scratch/rejected.xml" ] || fail 'An appcast was written with terminal input.'

cat > "$scratch/bin/fail-signer" <<'STUB'
#!/bin/bash
case "$3" in
  "$FAIL_AT")
    # Model the signer echoing rejected input to both streams.
    IFS= read -r input || :
    printf '%s\n' "$input"
    printf '%s\n' "$input" >&2
    exit 1 ;;
  *) exec "$REAL_SIGNER" "$@" ;;
esac
STUB
link_fakes "$scratch/bin/fail-signer"
for stage in -p appcast.xml --verify; do
  BELLHOP_SIGN_UPDATE="$scratch/bin/fail-signer" FAIL_AT="$stage" \
    check_sign_failure "a signer failure at $stage" "$key" "$archive"
done

make_archive "$archive" "$other_key" 0.3.0 3 14.0 "$feed_url"
check_sign_failure 'a non-matching public update key' "$key" "$archive"
check_metadata_failure() {
  : > "$CALLS"
  BELLHOP_SIGN_UPDATE="$scratch/bin/record-signer" check_sign_failure "$1" "$key" "$archive" "${2:-}"
  [ ! -s "$CALLS" ] || fail "The signer was invoked for $1."
}
make_archive "$archive" "$public_key" 0.3.0 4 14.0 "$feed_url"
check_metadata_failure 'a mismatched bundle build'
make_archive "$archive" "$public_key" 0.3.1 3 14.0 "$feed_url"
check_metadata_failure 'a mismatched bundle version'
make_archive "$archive" "$public_key" 0.3.0 3 14.0 ''
check_metadata_failure 'an archive without a feed URL'
make_archive "$archive" "$public_key" 0.3.0 3 14.0 'https://example.test/appcast.xml'
check_metadata_failure 'an archive with the wrong feed URL'
make_archive "$archive" "$public_key" 0.3.0 3 '14.0<' "$feed_url"
check_metadata_failure 'an archive with malformed minimum macOS'
make_archive "$archive" "$public_key" 0.3.0 3 14.0 "$feed_url"$'\n'
check_metadata_failure 'a trailing newline in the feed URL'
make_archive "$archive" "$public_key" $'0.3.0\n' 3 14.0 "$feed_url"
check_metadata_failure 'a trailing newline in the bundle version'
make_archive "$archive" "$public_key" 0.3.0 $'3\n' 14.0 "$feed_url"
check_metadata_failure 'a trailing newline in the bundle build'
make_archive "$archive" "$public_key" 0.3.0 3 $'14.0\n' "$feed_url"
check_metadata_failure 'a trailing newline in minimum macOS'
make_archive "$archive" "$public_key"$'\n' 0.3.0 3 14.0 "$feed_url"
check_metadata_failure 'a trailing newline in the public update key'
make_archive "$archive" "$(printf 'A%.0s' {1..42})B=" 0.3.0 3 14.0 "$feed_url"
check_metadata_failure 'a noncanonical public update key'
for field in CFBundleShortVersionString CFBundleVersion SUFeedURL LSMinimumSystemVersion SUPublicEDKey; do
  make_archive "$archive" "$public_key" 0.3.0 3 14.0 "$feed_url" "$field"
  check_metadata_failure "an integer $field" "Missing or invalid $field"
done

build=9223372036854775807
archive="$scratch/Bellhop-0.3.0-$build.zip"
make_archive "$archive" "$public_key" 0.3.0 "$build" 14.0 "$feed_url"
result="$(printf '%s' "$key" | "$sign" "$archive" "$scratch/maximum.xml" 2>&1)" ||
  fail 'Signing the maximum build failed.'
[[ "$result" != *"$key"* ]] || fail 'The signing key appeared in output.'
grep -Fq "<sparkle:version>$build</sparkle:version>" "$scratch/maximum.xml" ||
  fail 'The maximum build was not used in the appcast.'
for build in 9223372036854775808 10000000000000000000; do
  archive="$scratch/Bellhop-0.3.0-$build.zip"
  make_archive "$archive" "$public_key" 0.3.0 "$build" 14.0 "$feed_url"
  check_metadata_failure "a build of $build" 'The release build must be at most 9223372036854775807.'
done

printf '%s' "$key" | python3 -c '
from pathlib import Path
import sys
key = sys.stdin.buffer.read()
for file in Path(sys.argv[1]).rglob("*"):
    assert not file.is_file() or key not in file.read_bytes(), "Signing key appeared in an artifact"
' "$scratch"
unset key
echo 'PASS: archive and appcast signing checks'
