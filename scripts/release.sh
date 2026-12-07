#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "$*" >&2
  exit 1
}

version_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
build_pattern='^[1-9][0-9]*$'
if [ "$#" -ne 2 ] || ! [[ "$1" =~ $version_pattern && "$2" =~ $build_pattern ]]; then
  fail 'Usage: scripts/release.sh VERSION BUILD (for example, 1.2.3 45)'
fi
version="$1"
build="$2"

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

mkdir "$stage/universal"
for binary in Bellhop bellhop-hook; do
  xcrun lipo -create "$arm_bin/$binary" "$intel_bin/$binary" -output "$stage/universal/$binary"
  xcrun lipo "$stage/universal/$binary" -verify_arch arm64 x86_64
  chmod +x "$stage/universal/$binary"
done

app="$stage/Bellhop.app"
scripts/assemble-app.sh "$stage/universal" "$app"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build" "$app/Contents/Info.plist"

hook_id=dev.bellhop.hook
app_id=dev.bellhop.app
codesign --force --sign "$identity" --identifier "$hook_id" --options runtime --timestamp \
  "$app/Contents/MacOS/bellhop-hook"
codesign --force --sign "$identity" --identifier "$app_id" --options runtime --timestamp \
  --entitlements Resources/Release.entitlements "$app"

verify_signatures() {
  local bundle="$1"
  local developer_id="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team_id\""
  codesign --verify --strict -R "=identifier \"$hook_id\" and $developer_id" \
    "$bundle/Contents/MacOS/bellhop-hook"
  codesign --verify --deep --strict -R "=identifier \"$app_id\" and $developer_id" "$bundle"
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
xcrun stapler validate "$extracted"
spctl --assess --type execute --verbose "$extracted"

# The GitHub release's notes: how to install and what to do first, for the owner to publish with
# `gh release create ... --notes-file`. This script never publishes anything itself.
printf '%s\n' '## Install' '' '```sh' 'brew install --cask hmetcalfew/bellhop/bellhop' '```' '' \
  'Open Bellhop, then click Connect in the island at the top of your screen.' > "$stage/$notes"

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
