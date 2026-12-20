#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "$*" >&2
  exit 1
}

plist_string() {
  plutil -extract "$2" raw -expect string -n "$1" 2>/dev/null
}

plist_string_matches() {
  local LC_ALL=C value
  # Read through EOF to preserve newlines and reject NULs before matching.
  plist_string "$1" "$2" | (
    ! IFS= read -r -d '' value && [[ "$value" =~ $3 ]]
  )
}

plist_string_equals() {
  plist_string "$1" "$2" | cmp -s - <(printf '%s' "$3")
}

check_update_metadata() {
  local plist="$1" description="$2"
  if ! plist_string_equals "$plist" CFBundleShortVersionString "$version" ||
     ! plist_string_equals "$plist" CFBundleVersion "$build"; then
    fail "$description has the wrong version or build."
  fi
  plist_string_equals "$plist" SUFeedURL "$feed_url" || fail "$description lacks the update feed URL."
  plist_string_matches "$plist" LSMinimumSystemVersion "$minimum_pattern" ||
    fail "$description has an invalid LSMinimumSystemVersion."
  plist_string_matches "$plist" SUPublicEDKey "$public_key_pattern" ||
    fail "$description has an invalid SUPublicEDKey."
}

number='(0|[1-9][0-9]*)'
version_pattern="^$number\\.$number\\.$number$"
build_pattern='^[1-9][0-9]*$'
minimum_pattern="^$number\\.$number(\\.$number)?$"
# A 32-byte key has two zero padding bits in the final Base64 symbol before "=".
public_key_pattern='^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$'
if [ "$#" -ne 2 ] || ! [[ "$1" =~ $version_pattern && "$2" =~ $build_pattern ]]; then
  fail 'Usage: scripts/release.sh VERSION BUILD (for example, 1.2.3 45)'
fi
version="$1"
build="$2"
# Sparkle compares build numbers as signed 64-bit integers.
maximum_build=9223372036854775807
if [ "${#build}" -gt "${#maximum_build}" ] ||
   { [ "${#build}" -eq "${#maximum_build}" ] && LC_ALL=C test "$build" \> "$maximum_build"; }; then
  fail "The release build must be at most $maximum_build."
fi

identity="${BELLHOP_DEVELOPER_ID:-}"
identity_pattern='^Developer ID Application: .+ \(([A-Z0-9]{10})\)$'
[[ "$identity" =~ $identity_pattern ]] ||
  fail 'Set BELLHOP_DEVELOPER_ID to the full Developer ID Application identity name, including its team ID.'
team_id="${BASH_REMATCH[1]}"
notary_profile="${BELLHOP_NOTARY_PROFILE:-}"
[[ "$notary_profile" =~ [^[:space:]] ]] ||
  fail 'Set BELLHOP_NOTARY_PROFILE to an existing notarytool profile name.'

cd "$(dirname "$0")/.."
[ -f Resources/AppIcon.icns ] || fail 'The release requires Resources/AppIcon.icns.'

# The update-signing public key ships in the app, so a release without it could never be updated
# in place. The feed URL is stamped below, and a source build must never carry it.
plist_string_matches Resources/Info.plist SUPublicEDKey "$public_key_pattern" ||
  fail 'Resources/Info.plist needs SUPublicEDKey: the 44-character base64 public update key.'
if plutil -extract SUFeedURL raw Resources/Info.plist > /dev/null 2>&1; then
  fail 'Resources/Info.plist must not contain SUFeedURL: this script stamps it into the release.'
fi
feed_url=https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml
output=build/releases
archive="Bellhop-$version-$build.zip"
checksum="$archive.sha256"
notes="Bellhop-$version-$build-notes.md"
for published in "$archive" "$checksum" "$notes"; do
  if [ -e "$output/$published" ] || [ -L "$output/$published" ]; then
    fail "Release path already exists: $output/$published"
  fi
done

# The release is built from committed code only, so the archive can be traced to a commit.
[ -z "$(git status --porcelain)" ] ||
  fail 'The working tree has uncommitted changes. Commit or stash them before releasing.'
head_sha="$(git rev-parse HEAD)"
if tag_sha="$(git rev-parse --verify --quiet "refs/tags/v$version^{commit}")"; then
  [ "$tag_sha" = "$head_sha" ] ||
    fail "Tag v$version points at $tag_sha, but HEAD is $head_sha. Check out the tag to release it."
  echo "Releasing $version ($build) from HEAD $head_sha, tagged v$version."
else
  echo "Releasing $version ($build) from HEAD $head_sha. Tag v$version does not exist yet."
fi

mkdir -p "$output"
stage="$(mktemp -d "$output/.release.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

arm_target=arm64-apple-macosx14.0
intel_target=x86_64-apple-macosx14.0
swift build -c release --triple "$arm_target"
arm_bin="$(swift build -c release --triple "$arm_target" --show-bin-path)"
swift build -c release --triple "$intel_target"
intel_bin="$(swift build -c release --triple "$intel_target" --show-bin-path)"

# Scrub and verify rpaths on each thin slice before lipo so slice-specific rpaths are handled per
# architecture without mutating SwiftPM's build products.
mkdir -p "$stage/thin/arm64" "$stage/thin/x86_64" "$stage/universal"
cp "$arm_bin/Bellhop" "$stage/thin/arm64/Bellhop"
cp "$intel_bin/Bellhop" "$stage/thin/x86_64/Bellhop"
scripts/assemble-app.sh --scrub-rpaths "$stage/thin/arm64/Bellhop"
scripts/assemble-app.sh --scrub-rpaths "$stage/thin/x86_64/Bellhop"
xcrun lipo -create "$stage/thin/arm64/Bellhop" "$stage/thin/x86_64/Bellhop" -output "$stage/universal/Bellhop"
xcrun lipo "$stage/universal/Bellhop" -verify_arch arm64 x86_64
chmod +x "$stage/universal/Bellhop"

xcrun lipo -create "$arm_bin/bellhop-hook" "$intel_bin/bellhop-hook" -output "$stage/universal/bellhop-hook"
xcrun lipo "$stage/universal/bellhop-hook" -verify_arch arm64 x86_64
chmod +x "$stage/universal/bellhop-hook"

# One universal copy of Sparkle serves both architectures, so the arm64 build products supply it.
[ -d "$arm_bin/Sparkle.framework" ] || fail "Sparkle.framework is missing from the build products: $arm_bin"
ditto "$arm_bin/Sparkle.framework" "$stage/universal/Sparkle.framework"
sparkle_version_dir="$stage/universal/Sparkle.framework/Versions/B"
sparkle_executables=(
  "$sparkle_version_dir/Sparkle"
  "$sparkle_version_dir/Autoupdate"
  "$sparkle_version_dir/Updater.app/Contents/MacOS/Updater"
  "$sparkle_version_dir/XPCServices/Installer.xpc/Contents/MacOS/Installer"
  "$sparkle_version_dir/XPCServices/Downloader.xpc/Contents/MacOS/Downloader"
)
for executable in "${sparkle_executables[@]}"; do
  [ -f "$executable" ] || fail "Sparkle.framework is incomplete: missing ${executable#"$stage/universal/"}"
  xcrun lipo "$executable" -verify_arch arm64 x86_64
done

app="$stage/Bellhop.app"
scripts/assemble-app.sh "$stage/universal" "$app"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$app/Contents/Info.plist"
plutil -insert SUFeedURL -string "$feed_url" "$app/Contents/Info.plist"
check_update_metadata "$app/Contents/Info.plist" 'The assembled app'

hook_id=dev.bellhop.hook
app_id=dev.bellhop.app
# Sparkle's documented order, inside out, and never --deep. Each part keeps its own identifier, and
# only the app gets the entitlements file. Downloader.xpc keeps the entitlements it ships with.
sparkle_dir="$app/Contents/Frameworks/Sparkle.framework"
sparkle_parts=(
  "$sparkle_dir/Versions/B/XPCServices/Installer.xpc"
  "$sparkle_dir/Versions/B/XPCServices/Downloader.xpc"
  "$sparkle_dir/Versions/B/Autoupdate"
  "$sparkle_dir/Versions/B/Updater.app"
  "$sparkle_dir"
)
for part in "${sparkle_parts[@]}"; do
  preserve=()
  [ "$part" = "$sparkle_dir/Versions/B/XPCServices/Downloader.xpc" ] && preserve=(--preserve-metadata=entitlements)
  codesign --force --sign "$identity" --options runtime --timestamp ${preserve[@]+"${preserve[@]}"} "$part"
done
codesign --force --sign "$identity" --identifier "$hook_id" --options runtime --timestamp \
  "$app/Contents/MacOS/bellhop-hook"
codesign --force --sign "$identity" --identifier "$app_id" --options runtime --timestamp \
  --entitlements Resources/Release.entitlements "$app"

verify_signatures() {
  local bundle="$1" part
  local developer_id="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team_id\""
  codesign --verify --strict -R "=identifier \"$hook_id\" and $developer_id" \
    "$bundle/Contents/MacOS/bellhop-hook"
  # Library validation loads Sparkle only if its code is signed by the app's own team. Launching is
  # the only other way to see that, and a release script must not launch the app.
  for part in "${sparkle_parts[@]}"; do
    codesign --verify --strict -R "=$developer_id" "$bundle/${part#"$app/"}"
  done
  codesign --verify --deep --strict -R "=identifier \"$app_id\" and $developer_id" "$bundle"
}

check_update_contents() {
  local bundle="$1"
  check_update_metadata "$bundle/Contents/Info.plist" 'The archived app'
  [ "$(readlink "$bundle/Contents/Frameworks/Sparkle.framework/Versions/Current")" = B ] ||
    fail 'The archive lost the Sparkle.framework/Versions/Current symlink.'
  cmp -s Resources/ThirdPartyLicenses/Sparkle.txt "$bundle/Contents/Resources/Sparkle-LICENSE.txt" ||
    fail "The archived app lacks Sparkle's licence."
}

fail_notarization() {
  local result="$1" message="$2" notary_errors="$3" status submission_id
  # notarytool explains most failures on stderr, so show it before the summary.
  if [ -s "$notary_errors" ]; then
    echo 'notarytool reported:' >&2
    cat "$notary_errors" >&2
  fi
  local uuid_pattern='^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$'
  # Keep trailing newlines from making malformed values look valid.
  status="$(plutil -extract status raw -expect string -n "$result" 2>/dev/null && printf '.')" || status=
  submission_id="$(plutil -extract id raw -expect string -n "$result" 2>/dev/null && printf '.')" || submission_id=
  case "$status" in
    Accepted.|'In Progress.'|Invalid.|Rejected.)
      printf 'Notarization status: %s\n' "${status%.}" >&2
      ;;
  esac
  if [[ "${submission_id%.}" =~ $uuid_pattern ]]; then
    printf 'Notarization submission ID: %s\n' "${submission_id%.}" >&2
  fi
  fail "$message"
}

verify_signatures "$app"
submission="$stage/submission.zip"
notary_result="$stage/notarization.json"
notary_errors="$stage/notarytool.stderr"
ditto -c -k --sequesterRsrc --keepParent "$app" "$submission"
xcrun notarytool submit "$submission" --keychain-profile "$notary_profile" --wait \
  --output-format json > "$notary_result" 2> "$notary_errors" ||
  fail_notarization "$notary_result" "Notarytool submission failed (exit $?)." "$notary_errors"
if ! plutil -extract status raw -expect string -n "$notary_result" 2>/dev/null |
     cmp -s - <(printf 'Accepted'); then
  fail_notarization "$notary_result" 'Notarization did not return an Accepted status.' "$notary_errors"
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"

ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/$archive"
ditto -x -k "$stage/$archive" "$stage/extracted"
extracted="$stage/extracted/Bellhop.app"
verify_signatures "$extracted"
check_update_contents "$extracted"
xcrun stapler validate "$extracted"
spctl --assess --type execute --verbose "$extracted"

# The GitHub release's notes: how to install and what to do first, for the owner to publish with
# `gh release create ... --notes-file`. This script never publishes anything itself.
printf '%s\n' '## Install' '' '```sh' 'brew install --cask hmetcalfew/bellhop/bellhop' '```' '' \
  'Open Bellhop, then click Connect in the island at the top of your screen.' '' \
  'When Bellhop 0.3.0 or later offers an update, choose **Update & Restart** in the island or in Settings → About.' '' \
  'From an earlier version, upgrade once with `brew upgrade --cask hmetcalfew/bellhop/bellhop` or download the ZIP below and replace the app.' \
  'Plain `brew upgrade` skips this cask because Bellhop provides its own updates.' > "$stage/$notes"

# The checksum covers the archive that passed every check above, with a bare file name so
# `shasum -a 256 -c` works from the directory the two files are downloaded to.
(cd "$stage" && shasum -a 256 "$archive" > "$checksum")

# Link into the output directory so a competing publication cannot replace any of the files.
ln "$stage/$archive" "$output" || fail "Could not publish release archive: $output/$archive"
if ! ln "$stage/$checksum" "$output"; then
  rm -f "$output/$archive" # our own link; never publish an archive without its checksum
  fail "Could not publish release checksum: $output/$checksum"
fi
if ! ln "$stage/$notes" "$output"; then
  rm -f "$output/$archive" "$output/$checksum" # our own links; a release is all three files or none
  fail "Could not publish release notes: $output/$notes"
fi
echo "Built $output/$archive"
echo "Checksum $output/$checksum"
echo "Release notes: $output/$notes"
