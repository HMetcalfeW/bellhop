#!/usr/bin/env bash
# Sign the final release archive and its appcast. The private key comes from stdin.
set +x +a
set -euo pipefail
export LC_ALL=C

fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -eq 2 ] && [ -n "$1" ] && [ -n "$2" ] || fail 'Usage: scripts/sign-update.sh ARCHIVE OUTPUT'
[ ! -t 0 ] || fail 'Pipe the Sparkle signing key on standard input.'

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
signer="${BELLHOP_SIGN_UPDATE:-$repo/.build/artifacts/sparkle/Sparkle/bin/sign_update}"
archive="$1"
output="$2"
[[ "$signer" = /* ]] || signer="$PWD/$signer"
[[ "$archive" = /* ]] || archive="$PWD/$archive"
[[ "$output" = /* ]] || output="$PWD/$output"
[ -x "$signer" ] || fail 'Pinned Sparkle sign_update is missing. Run swift build first.'
[ -f "$archive" ] || fail 'The release archive is missing.'
[ ! -e "$output" ] && [ ! -L "$output" ] || fail 'The appcast output already exists.'

name=${archive##*/}
number='(0|[1-9][0-9]*)'
[[ "$name" =~ ^Bellhop-($number\.$number\.$number)-([1-9][0-9]*)\.zip$ ]] ||
  fail 'Expected a release archive named Bellhop-X.Y.Z-B.zip.'
version=${BASH_REMATCH[1]}
build=${BASH_REMATCH[5]}
# Sparkle compares build numbers as signed 64-bit integers.
maximum_build=9223372036854775807
if [ "${#build}" -gt "${#maximum_build}" ] ||
   { [ "${#build}" -eq "${#maximum_build}" ] && test "$build" \> "$maximum_build"; }; then
  fail "The release build must be at most $maximum_build."
fi

scratch="$(mktemp -d "${output%/*}/.bellhop-appcast.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Sparkle interprets `--ed-key-file -` as stdin only when a file named `-` is absent.
cd "$scratch"
releases=https://github.com/HMetcalfeW/bellhop/releases
# Validate the original strings before command substitution can strip trailing newlines.
metadata="$(python3 -c '
import plistlib, re, subprocess, sys, zipfile

filename, version, build, feed_url, number = sys.argv[1:]
with zipfile.ZipFile(filename) as archive:
    entry = "Bellhop.app/Contents/Info.plist"
    if archive.namelist().count(entry) != 1:
        sys.exit("Expected one Bellhop.app/Contents/Info.plist in the release archive.")
    try:
        # Use the macOS parser for every supported plist format.
        binary = subprocess.check_output(
            ["plutil", "-convert", "binary1", "-o", "-", "-"],
            input=archive.read(entry), stderr=subprocess.DEVNULL,
        )
        info = plistlib.loads(binary)
    except (subprocess.CalledProcessError, plistlib.InvalidFileException):
        sys.exit("Invalid Info.plist in the release archive.")
if not isinstance(info, dict):
    sys.exit("Expected a dictionary in the release archive Info.plist.")

def plist_string(key):
    value = info.get(key)
    if not isinstance(value, str):
        sys.exit(f"Missing or invalid {key} in the archive Info.plist.")
    return value

if (plist_string("CFBundleShortVersionString"), plist_string("CFBundleVersion")) != (version, build):
    sys.exit("The archive name does not match the bundled version and build.")
if plist_string("SUFeedURL") != feed_url:
    sys.exit("The archive does not use the stable feed URL.")
minimum = plist_string("LSMinimumSystemVersion")
if not re.fullmatch(rf"{number}\.{number}(\.{number})?", minimum):
    sys.exit("Invalid minimum macOS version.")
public_key = plist_string("SUPublicEDKey")
# A 32-byte key has two zero padding bits in the final Base64 symbol before "=".
if not re.fullmatch(r"[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=", public_key):
    sys.exit("Invalid public update key.")
print(minimum, public_key)
' "$archive" "$version" "$build" "$releases/latest/download/appcast.xml" "$number")"
minimum=${metadata%% *}
public_key=${metadata#* }
length="$(wc -c < "$archive" | tr -d '[:space:]')"
[[ "$length" =~ ^[1-9][0-9]*$ ]] || fail 'Invalid archive length.'

# Bash 3.2 can put here-documents and here-strings in a file. Use pipes for every use
# of the key. Reading through EOF accepts a single optional newline and detects NULs.
unset key
if IFS= read -r -d '' key; then
  fail 'Expected a single base64 signing key.'
fi
key=${key%$'\n'}
[[ "$key" =~ ^([A-Za-z0-9+/]{43}=|[A-Za-z0-9+/]{128})$ ]] || fail 'Expected a single base64 signing key.'

sign_update() {
  # The pinned tool can include invalid input in a diagnostic. Its output is private
  # until a caller has checked that the captured stdout is a valid public signature.
  printf '%s' "$key" | "$signer" --ed-key-file - "$@" 2>/dev/null
}
signature="$(sign_update -p "$archive")" || fail 'Sparkle could not sign the archive.'
[[ "$signature" =~ ^[A-Za-z0-9+/]{86}==$ ]] || fail 'Sparkle returned an invalid archive signature.'
swift "$repo/scripts/verify-update-signature.swift" "$public_key" "$archive" "$signature" ||
  fail 'The archive signature does not match its bundled update key.'

printf '%s\n' \
  '<?xml version="1.0" encoding="utf-8"?>' \
  '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">' \
  '  <channel>' \
  '    <title>Bellhop</title>' \
  '    <item>' \
  "      <title>$version</title>" \
  "      <pubDate>$(date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>" \
  "      <link>$releases/tag/v$version</link>" \
  "      <sparkle:version>$build</sparkle:version>" \
  "      <sparkle:shortVersionString>$version</sparkle:shortVersionString>" \
  "      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>" \
  "      <enclosure url=\"$releases/download/v$version/$name\" length=\"$length\" type=\"application/octet-stream\" sparkle:edSignature=\"$signature\"/>" \
  '    </item>' \
  '  </channel>' \
  '</rss>' > appcast.xml

sign_update appcast.xml >/dev/null || fail 'Sparkle could not sign the appcast.'
sign_update --verify appcast.xml >/dev/null || fail 'Sparkle could not verify the signed appcast.'
unset key

# A hard link publishes the complete file, refusing any output path that appeared meanwhile.
python3 -c 'import os, sys; os.link("appcast.xml", sys.argv[1])' "$output" || fail 'Could not publish the signed appcast.'
