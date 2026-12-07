#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-release-tests.XXXXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
tools="$test_dir/tools"
template="$test_dir/template"
mkdir -p "$tools" "$template/scripts" "$template/Resources" "$test_dir/home"
cp scripts/release.sh scripts/assemble-app.sh "$template/scripts/"
cp Resources/Info.plist Resources/AppIcon.icns Resources/Release.entitlements "$template/Resources/"

# The release subprocess can only find these tools. Archive and plist operations are real.
for tool in bash chmod cp ln mkdir rm; do
  ln -s "/bin/$tool" "$tools/$tool"
done
for tool in cmp dirname ditto mktemp plutil; do
  ln -s "/usr/bin/$tool" "$tools/$tool"
done

cat > "$tools/fixture-tool" <<'STUB'
#!/bin/bash
set -euo pipefail

tool="${0##*/}"
{
  printf '<%s>' "$tool"
  for arg; do
    case "$arg" in
      build/releases/.release.*/*) arg="STAGE/${arg#build/releases/.release.*/}" ;;
    esac
    printf '<%s>' "$arg"
  done
  printf '\n'
} >> "$RELEASE_TEST_TRACE"

case "$tool" in
  swift)
    [ "$#" -eq 5 ] || [ "$#" -eq 6 ]
    [ "$1 $2 $3 $4" = "build -c release --triple" ]
    case "$5" in
      arm64-apple-macosx14.0) products=products/arm64 ;;
      x86_64-apple-macosx14.0) products=products/x86_64 ;;
      *) exit 1 ;;
    esac
    if [ "${6:-}" = --show-bin-path ]; then
      printf '%s\n' "$products"
    else
      mkdir -p "$products"
      for executable in Bellhop bellhop-hook; do
        printf '#!/bin/bash\n: > "$RELEASE_TEST_FORBIDDEN"\nexit 1\n' > "$products/$executable"
      done
    fi
    ;;
  codesign)
    if [ "$1" = --force ] && [ "$RELEASE_TEST_MODE" = signing-fails ]; then
      echo 'Fixture signing failed.' >&2
      exit 1
    fi
    ;;
  xcrun)
    case "$1 $2" in
      'lipo -create')
        [ "$#" -eq 6 ] && [ "$5" = -output ]
        [ -f "$3" ] && [ -f "$4" ]
        cp "$3" "$6"
        ;;
      'lipo '*)
        if [ "$#" -ne 5 ] || [ ! -f "$2" ] || [ "$3" != -verify_arch ] ||
           [ "$4" != arm64 ] || [ "$5" != x86_64 ]; then
          echo 'Fixture expected lipo INPUT -verify_arch arm64 x86_64.' >&2
          exit 1
        fi
        ;;
      'notarytool submit')
        ditto -x -k "$3" submitted
        [ -x submitted/Bellhop.app/Contents/MacOS/Bellhop ]
        [ ! -e submitted/Bellhop.app/Contents/fixture-ticket ]
        case "$RELEASE_TEST_MODE" in
          notarization-fails)
            printf '{"status":"In Progress","id":"%s"}\n' "$RELEASE_TEST_SUBMISSION_ID"
            printf 'Fixture error for %s\n' "$BELLHOP_NOTARY_PROFILE" >&2
            exit 42
            ;;
          rejected)
            printf '{"status":"Invalid","id":"%s","message":"Fixture internal detail"}\n' \
              "$RELEASE_TEST_SUBMISSION_ID"
            ;;
          missing-status) printf '{"id":"fixture"}\n' ;;
          malformed-status) printf '{"status":"Accepted\\n"}\n' ;;
          *) printf '{"status":"Accepted"}\n' ;;
        esac
        ;;
      'stapler staple')
        if [ "$RELEASE_TEST_MODE" = stapling-fails ]; then
          echo 'Fixture stapling failed.' >&2
          exit 1
        fi
        : > "$3/Contents/fixture-ticket"
        ;;
      'stapler validate')
        [ -f "$3/Contents/fixture-ticket" ]
        ;;
      *) : > "$RELEASE_TEST_FORBIDDEN"; exit 1 ;;
    esac
    ;;
  spctl)
    archive=build/releases/Bellhop-1.2.3-45.zip
    [ ! -e "$archive" ] && [ ! -L "$archive" ]
    [ -f "$5/Contents/fixture-ticket" ]
    case "$RELEASE_TEST_MODE" in
      gatekeeper-fails) echo 'Fixture Gatekeeper assessment failed.' >&2; exit 1 ;;
      late-file) printf 'existing archive\n' > "$archive" ;;
      late-directory) mkdir "$archive" ;;
    esac
    ;;
  *)
    : > "$RELEASE_TEST_FORBIDDEN"
    echo "Unexpected fixture command: $tool" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$tools/fixture-tool"
for tool in swift codesign xcrun spctl security open pkill osascript curl wget gh; do
  ln -s fixture-tool "$tools/$tool"
done

fail() {
  echo "FAIL $case_name — $*" >&2
  if [ -f "$fixture/output.log" ]; then
    cat "$fixture/output.log" >&2
  fi
  exit 1
}

fixture_identity='Developer ID Application: Bellhop Fixture (TESTTEAM01)'
fixture_profile='Bellhop Fixture Profile'
fixture_submission_id=00000000-0000-0000-0000-000000000001
archive_name=Bellhop-1.2.3-45.zip

new_case() {
  case_name="$1"
  fixture="$test_dir/$case_name/fixture repository"
  mkdir -p "$(dirname "$fixture")"
  cp -R "$template" "$fixture"
  : > "$fixture/trace"
  archive="$fixture/build/releases/$archive_name"
}

run_release() {
  env -i PATH="$tools" HOME="$test_dir/home" \
    BELLHOP_DEVELOPER_ID="${identity-$fixture_identity}" \
    BELLHOP_NOTARY_PROFILE="${profile-$fixture_profile}" \
    RELEASE_TEST_TRACE="$fixture/trace" RELEASE_TEST_FORBIDDEN="$fixture/forbidden" \
    RELEASE_TEST_MODE="$case_name" RELEASE_TEST_SUBMISSION_ID="$fixture_submission_id" \
    "$fixture/scripts/release.sh" "$@" > "$fixture/output.log" 2>&1
}

expect_failure() {
  local diagnostic="$1"
  shift
  if run_release "$@"; then
    fail 'release unexpectedly succeeded'
  fi
  grep -Fq -- "$diagnostic" "$fixture/output.log" || fail "missing diagnostic: $diagnostic"
  [ ! -e "$fixture/forbidden" ] || fail 'release attempted a forbidden command'
}

assert_release_entries() (
  shopt -s dotglob nullglob
  entries=("$fixture/build/releases/"*)
  [ "${#entries[@]}" -eq "$1" ] || fail 'release directory contains unexpected files or staging directories'
)

new_case success
run_release 1.2.3 45 || fail 'release failed'
[ ! -e "$fixture/forbidden" ] || fail 'release attempted a forbidden command'
[ -f "$archive" ] || fail 'missing versioned archive'
assert_release_entries 2
notes="$fixture/build/releases/Bellhop-1.2.3-45-notes.md"
[ -f "$notes" ] || fail 'missing release notes'
diff -u - "$notes" <<'NOTES' || fail 'release notes differ'
## Install

```sh
brew install --cask hmetcalfew/bellhop/bellhop
```

Open Bellhop, then click Connect in the island at the top of your screen.
NOTES
grep -Fq "Release notes: build/releases/Bellhop-1.2.3-45-notes.md" "$fixture/output.log" || fail 'release did not say where the notes are'
ditto -x -k "$archive" "$fixture/unpacked"
app="$fixture/unpacked/Bellhop.app"
[ -d "$app" ] || fail 'missing top-level Bellhop.app'
(
  shopt -s nullglob dotglob
  entries=("$fixture/unpacked/"*)
  [ "${#entries[@]}" -eq 1 ] || fail 'extra top-level archive entries'
)
[ -x "$app/Contents/MacOS/Bellhop" ] && [ -x "$app/Contents/MacOS/bellhop-hook" ] ||
  fail 'archived executables are missing or not executable'
[ -f "$app/Contents/fixture-ticket" ] || fail 'final archive lacks the staple mark'
cmp -s Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns" || fail 'archived icon differs'
cmp -s Resources/Info.plist "$fixture/Resources/Info.plist" || fail 'source plist changed'

check_plist() {
  local key="$1" expected="$2" path="${3:-$app/Contents/Info.plist}"
  [ "$(plutil -extract "$key" raw -expect string "$path")" = "$expected" ] ||
    fail "unexpected value for $key"
}
check_plist CFBundleShortVersionString 1.2.3
check_plist CFBundleVersion 45
check_plist CFBundleIdentifier dev.bellhop.app
check_plist CFBundleExecutable Bellhop
check_plist LSMinimumSystemVersion 14.0
check_plist NSAppleEventsUsageDescription \
  "$(plutil -extract NSAppleEventsUsageDescription raw Resources/Info.plist)"
# The folder and volume prompts (Bellhop reads each session folder's Git branch) must say why, in the
# source plist and in the built app.
for key in NSDocumentsFolderUsageDescription NSDesktopFolderUsageDescription NSDownloadsFolderUsageDescription \
           NSRemovableVolumesUsageDescription NSNetworkVolumesUsageDescription; do
  expected="$(plutil -extract "$key" raw -expect string Resources/Info.plist)" || fail "source plist lacks $key"
  case "$expected" in *"Git branch"*"to label sessions."*) ;; *) fail "$key does not say why Bellhop reads the folder" ;; esac
  case "$key" in  # each string names the place its own prompt asks about
    NSDocumentsFolderUsageDescription) place=Documents ;;
    NSDesktopFolderUsageDescription) place=Desktop ;;
    NSDownloadsFolderUsageDescription) place=Downloads ;;
    NSRemovableVolumesUsageDescription) place="external drives" ;;
    NSNetworkVolumesUsageDescription) place="network volumes" ;;
  esac
  case "$expected" in *"$place"*) ;; *) fail "$key does not name $place" ;; esac
  check_plist "$key" "$expected"
done
[ "$(plutil -extract 'com\.apple\.security\.automation\.apple-events' raw -expect bool Resources/Release.entitlements)" = true ] ||
  fail 'Apple Events entitlement missing'

developer_id='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "TESTTEAM01"'
diff -u - "$fixture/trace" <<TRACE || fail 'release command sequence or arguments changed'
<swift><build><-c><release><--triple><arm64-apple-macosx14.0>
<swift><build><-c><release><--triple><arm64-apple-macosx14.0><--show-bin-path>
<swift><build><-c><release><--triple><x86_64-apple-macosx14.0>
<swift><build><-c><release><--triple><x86_64-apple-macosx14.0><--show-bin-path>
<xcrun><lipo><-create><products/arm64/Bellhop><products/x86_64/Bellhop><-output><STAGE/universal/Bellhop>
<xcrun><lipo><STAGE/universal/Bellhop><-verify_arch><arm64><x86_64>
<xcrun><lipo><-create><products/arm64/bellhop-hook><products/x86_64/bellhop-hook><-output><STAGE/universal/bellhop-hook>
<xcrun><lipo><STAGE/universal/bellhop-hook><-verify_arch><arm64><x86_64>
<codesign><--force><--sign><$fixture_identity><--identifier><dev.bellhop.hook><--options><runtime><--timestamp><STAGE/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--force><--sign><$fixture_identity><--identifier><dev.bellhop.app><--options><runtime><--timestamp><--entitlements><Resources/Release.entitlements><STAGE/Bellhop.app>
<codesign><--verify><--strict><-R><=identifier "dev.bellhop.hook" and $developer_id><STAGE/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--verify><--deep><--strict><-R><=identifier "dev.bellhop.app" and $developer_id><STAGE/Bellhop.app>
<xcrun><notarytool><submit><STAGE/submission.zip><--keychain-profile><$fixture_profile><--wait><--output-format><json>
<xcrun><stapler><staple><STAGE/Bellhop.app>
<xcrun><stapler><validate><STAGE/Bellhop.app>
<codesign><--verify><--strict><-R><=identifier "dev.bellhop.hook" and $developer_id><STAGE/extracted/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--verify><--deep><--strict><-R><=identifier "dev.bellhop.app" and $developer_id><STAGE/extracted/Bellhop.app>
<xcrun><stapler><validate><STAGE/extracted/Bellhop.app>
<spctl><--assess><--type><execute><--verbose><STAGE/extracted/Bellhop.app>
TRACE

new_case invalid-inputs
expect_failure 'Usage:'
expect_failure 'Usage:' 1.2.3
expect_failure 'Usage:' 1.2.3 45 extra
for version in 1.2 1.2.3.4 1.2.3-rc.1 1.2.3+local 01.2.3 1.02.3 1.2.03 1.2/3; do
  expect_failure 'Usage:' "$version" 45
done
for build in '' 0 045 -1 +45 45a 4/5; do
  expect_failure 'Usage:' 1.2.3 "$build"
done
for identity in '' '-' 'Bellhop Local Signing' 'Developer ID Application:' \
  'Developer ID Application: Bellhop Fixture'; do
  expect_failure BELLHOP_DEVELOPER_ID 1.2.3 45
done
unset identity
for profile in '' ' '; do
  expect_failure BELLHOP_NOTARY_PROFILE 1.2.3 45
done
unset profile
rm "$fixture/Resources/AppIcon.icns"
expect_failure 'The release requires Resources/AppIcon.icns.' 1.2.3 45
[ ! -s "$fixture/trace" ] || fail 'invalid inputs reached build or signing tools'
assert_release_entries 0

new_case early-collision
mkdir -p "$(dirname "$archive")"
printf 'existing archive\n' > "$archive"
expect_failure 'Release path already exists:' 1.2.3 45
[ ! -s "$fixture/trace" ] || fail 'collision reached build or signing tools'
cmp -s "$archive" <(printf 'existing archive\n') || fail 'existing archive changed'
assert_release_entries 1

for failure in signing-fails notarization-fails rejected missing-status malformed-status stapling-fails gatekeeper-fails; do
  new_case "$failure"
  case "$failure" in
    signing-fails) diagnostic='Fixture signing failed.' ;;
    notarization-fails) diagnostic='Notarytool submission failed (exit 42).' ;;
    rejected|missing-status|malformed-status) diagnostic='Notarization did not return an Accepted status.' ;;
    stapling-fails) diagnostic='Fixture stapling failed.' ;;
    gatekeeper-fails) diagnostic='Fixture Gatekeeper assessment failed.' ;;
  esac
  expect_failure "$diagnostic" 1.2.3 45
  assert_release_entries 0
  case "$failure" in
    notarization-fails) status='In Progress' ;;
    rejected) status=Invalid ;;
    *) continue ;;
  esac
  diff -u - "$fixture/output.log" <<NOTARY || fail 'unexpected notarization diagnostic'
Notarization status: $status
Notarization submission ID: $fixture_submission_id
$diagnostic
NOTARY
done

new_case early-notes-collision
mkdir -p "$(dirname "$archive")"
printf 'existing notes\n' > "$(dirname "$archive")/Bellhop-1.2.3-45-notes.md"
expect_failure 'Release path already exists:' 1.2.3 45
[ ! -s "$fixture/trace" ] || fail 'notes collision reached build or signing tools'
assert_release_entries 1

new_case late-file
expect_failure 'Could not publish release archive:' 1.2.3 45
cmp -s "$archive" <(printf 'existing archive\n') || fail 'competing archive changed'
assert_release_entries 1

new_case late-directory
expect_failure 'Could not publish release archive:' 1.2.3 45
(
  shopt -s nullglob dotglob
  entries=("$archive/"*)
  [ -d "$archive" ] && [ "${#entries[@]}" -eq 0 ] || fail 'wrote inside a competing directory'
)
assert_release_entries 1

echo 'Release packaging tests passed.'
