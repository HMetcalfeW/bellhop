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
cp .gitignore "$template/"

# Release builds only from a committed tree, so the template is a throwaway git repository.
# Ignore the user's and the system's git config so signing or hooks never apply.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git_in() {
  local repository="$1"
  shift
  git -C "$repository" -c user.name='Release Fixture' -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false -c tag.gpgsign=false "$@"
}
git_in "$template" init -q
git_in "$template" add -A
git_in "$template" commit -q -m 'Fixture release source'
head_sha="$(git_in "$template" rev-parse HEAD)"

# Two tiny thin binaries, so one case can run the script's own lipo calls against the real lipo.
thin="$test_dir/thin"
printf 'int main(void) { return 0; }\n' > "$test_dir/tiny.c"
# A toolchain that cannot build one of the architectures skips only the real-lipo case.
real_lipo=1
for arch in arm64 x86_64; do
  mkdir -p "$thin/$arch"
  for executable in Bellhop bellhop-hook; do
    if ! clang -arch "$arch" -o "$thin/$arch/$executable" "$test_dir/tiny.c" > /dev/null 2>&1; then
      echo "SKIP real-lipo: $arch compile unavailable"
      real_lipo=0
      break 2
    fi
  done
done

# The release subprocess can only find these tools. Archive and plist operations are real.
for tool in bash cat chmod cp ln mkdir rm; do
  ln -s "/bin/$tool" "$tools/$tool"
done
for tool in cmp dirname ditto mktemp plutil shasum; do
  ln -s "/usr/bin/$tool" "$tools/$tool"
done
ln -s "$(command -v git)" "$tools/git"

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
        if [ "$RELEASE_TEST_MODE" = real-lipo ]; then
          cp "$RELEASE_TEST_THIN/${products#products/}/$executable" "$products/$executable"
        else
          printf '#!/bin/bash\n: > "$RELEASE_TEST_FORBIDDEN"\nexit 1\n' > "$products/$executable"
        fi
      done
    fi
    ;;
  codesign)
    if [ "$1" = --force ] && [ "$RELEASE_TEST_MODE" = signing-fails ]; then
      echo 'Fixture signing failed.' >&2
      exit 1
    fi
    if [ "$1" = --verify ]; then
      case "$RELEASE_TEST_MODE:$*" in
        verify-fails:*|verify-extracted-fails:*/extracted/*)
          echo 'Fixture signature verification failed.' >&2
          exit 1
          ;;
      esac
    fi
    ;;
  xcrun)
    case "$1 $2" in
      'lipo -create')
        # Only the real syntax: lipo -create IN1 IN2 -output OUT. [ ] && [ ] would not stop set -e.
        if [ "$#" -ne 6 ] || [ "$5" != -output ] || [ ! -f "$3" ] || [ ! -f "$4" ]; then
          echo 'Fixture expected lipo -create IN1 IN2 -output OUT.' >&2
          exit 1
        fi
        if [ "$RELEASE_TEST_MODE" = real-lipo ]; then
          exec /usr/bin/xcrun "$@"
        fi
        cp "$3" "$6"
        ;;
      'lipo '*)
        if [ "$#" -ne 5 ] || [ ! -f "$2" ] || [ "$3" != -verify_arch ] ||
           [ "$4" != arm64 ] || [ "$5" != x86_64 ]; then
          echo 'Fixture expected lipo INPUT -verify_arch arm64 x86_64.' >&2
          exit 1
        fi
        if [ "$RELEASE_TEST_MODE" = real-lipo ]; then
          exec /usr/bin/xcrun "$@"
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
      late-checksum) printf 'existing checksum\n' > "$archive.sha256" ;;
      late-notes) printf 'existing notes\n' > "build/releases/Bellhop-1.2.3-45-notes.md" ;;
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
  if [ -f "$case_dir/output.log" ]; then
    cat "$case_dir/output.log" >&2
  fi
  exit 1
}

fixture_identity='Developer ID Application: Bellhop Fixture (TESTTEAM01)'
fixture_profile='Bellhop Fixture Profile'
fixture_submission_id=00000000-0000-0000-0000-000000000001
archive_name=Bellhop-1.2.3-45.zip

new_case() {
  case_name="$1"
  case_dir="$test_dir/$case_name"
  fixture="$case_dir/fixture repository"
  mkdir -p "$case_dir"
  cp -R "$template" "$fixture"
  # Logs live beside the repository, which must stay clean for the release's own git check.
  : > "$case_dir/trace"
  archive="$fixture/build/releases/$archive_name"
  checksum="$archive.sha256"
}

run_release() {
  env -i PATH="$tools" HOME="$test_dir/home" \
    BELLHOP_DEVELOPER_ID="${identity-$fixture_identity}" \
    BELLHOP_NOTARY_PROFILE="${profile-$fixture_profile}" \
    RELEASE_TEST_TRACE="$case_dir/trace" RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" \
    RELEASE_TEST_MODE="$case_name" RELEASE_TEST_SUBMISSION_ID="$fixture_submission_id" \
    RELEASE_TEST_THIN="$thin" \
    "$fixture/scripts/release.sh" "$@" > "$case_dir/output.log" 2>&1
}

expect_failure() {
  local diagnostic="$1"
  shift
  if run_release "$@"; then
    fail 'release unexpectedly succeeded'
  fi
  grep -Fq -- "$diagnostic" "$case_dir/output.log" || fail "missing diagnostic: $diagnostic"
  [ ! -e "$case_dir/forbidden" ] || fail 'release attempted a forbidden command'
}

assert_release_entries() (
  shopt -s dotglob nullglob
  entries=("$fixture/build/releases/"*)
  [ "${#entries[@]}" -eq "$1" ] || fail 'release directory contains unexpected files or staging directories'
)

new_case success
run_release 1.2.3 45 || fail 'release failed'
[ ! -e "$case_dir/forbidden" ] || fail 'release attempted a forbidden command'
[ -f "$archive" ] || fail 'missing versioned archive'
[ -f "$checksum" ] || fail 'missing checksum file'
assert_release_entries 3
grep -Fxq "Releasing 1.2.3 (45) from HEAD $head_sha. Tag v1.2.3 does not exist yet." "$case_dir/output.log" ||
  fail 'release did not print the HEAD it built from'
# The checksum names the archive without a path and matches the published bytes.
[ "$(cat "$checksum")" = "$(cd "$fixture/build/releases" && shasum -a 256 "$archive_name")" ] ||
  fail 'checksum file does not match the archive'
(cd "$fixture/build/releases" && shasum -a 256 -c "$archive_name.sha256" > /dev/null) ||
  fail 'shasum cannot verify the published archive'
mkdir "$case_dir/tampered"
cp "$archive" "$checksum" "$case_dir/tampered/"
printf 'x' >> "$case_dir/tampered/$archive_name"
if (cd "$case_dir/tampered" && shasum -a 256 -c "$archive_name.sha256" > /dev/null 2>&1); then
  fail 'checksum accepted a modified archive'
fi
notes="$fixture/build/releases/Bellhop-1.2.3-45-notes.md"
[ -f "$notes" ] || fail 'missing release notes'
diff -u - "$notes" <<'NOTES' || fail 'release notes differ'
## Install

```sh
brew install --cask hmetcalfew/bellhop/bellhop
```

Open Bellhop, then click Connect in the island at the top of your screen.
NOTES
grep -Fq "Release notes: build/releases/Bellhop-1.2.3-45-notes.md" "$case_dir/output.log" || fail 'release did not say where the notes are'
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
diff -u - "$case_dir/trace" <<TRACE || fail 'release command sequence or arguments changed'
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

# The fake lipo must reject every argument order the real one rejects.
new_case lipo-fixture
: > "$case_dir/thin-in"
for bad in 'lipo -verify_arch arm64 x86_64 thin-in' 'lipo thin-in arm64 x86_64 -verify_arch' \
  'lipo -create -output out thin-in thin-in' 'lipo -create thin-in -output out' \
  'lipo -create thin-in thin-in out -output'; do
  # shellcheck disable=SC2086 # word splitting builds the argument list
  if (cd "$case_dir" && RELEASE_TEST_MODE=lipo-fixture RELEASE_TEST_TRACE=/dev/null \
      RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$tools/xcrun" $bad > /dev/null 2>&1); then
    fail "fixture lipo accepted: $bad"
  fi
done
(cd "$case_dir" && RELEASE_TEST_MODE=lipo-fixture RELEASE_TEST_TRACE=/dev/null \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$tools/xcrun" lipo -create thin-in thin-in -output out) ||
  fail 'fixture lipo rejected the real -create syntax'
[ ! -e "$case_dir/forbidden" ] || fail 'fixture lipo self-check hit a forbidden command'

# The script's own lipo commands, run by the real lipo on real thin binaries.
if [ "$real_lipo" = 1 ]; then
  new_case real-lipo
  run_release 1.2.3 45 || fail 'release with real lipo failed'
  [ ! -e "$case_dir/forbidden" ] || fail 'release attempted a forbidden command'
  ditto -x -k "$archive" "$fixture/unpacked"
  for executable in Bellhop bellhop-hook; do
    universal="$fixture/unpacked/Bellhop.app/Contents/MacOS/$executable"
    archs="$(xcrun lipo -archs "$universal")"
    [[ " $archs " == *' arm64 '* && " $archs " == *' x86_64 '* ]] ||
      fail "$executable is not universal: $archs"
    xcrun lipo "$universal" -verify_arch arm64 x86_64 || fail "$executable failed real lipo -verify_arch"
  done
  # The swapped order (archs before the file) is invalid, so the check above is not vacuous.
  if xcrun lipo -verify_arch arm64 x86_64 "$universal" > /dev/null 2>&1; then
    fail 'real lipo accepted the old argument order'
  fi
fi

# The release must come from committed code.
new_case dirty-tracked
printf '\n' >> "$fixture/Resources/Info.plist"
expect_failure 'uncommitted changes' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'dirty tree reached build or signing tools'
assert_release_entries 0

new_case dirty-untracked
: > "$fixture/stray-file"
expect_failure 'uncommitted changes' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'dirty tree reached build or signing tools'
assert_release_entries 0

new_case tag-mismatch
git_in "$fixture" tag v1.2.3
printf 'later\n' > "$fixture/later.txt"
git_in "$fixture" add later.txt
git_in "$fixture" commit -q -m 'Later commit'
expect_failure "Tag v1.2.3 points at $head_sha, but HEAD is $(git_in "$fixture" rev-parse HEAD)." 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'tag mismatch reached build or signing tools'
assert_release_entries 0

new_case tag-match
git_in "$fixture" tag v1.2.3
run_release 1.2.3 45 || fail 'release at the tagged commit failed'
grep -Fxq "Releasing 1.2.3 (45) from HEAD $head_sha, tagged v1.2.3." "$case_dir/output.log" ||
  fail 'release did not report the matching tag'
assert_release_entries 3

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
[ ! -s "$case_dir/trace" ] || fail 'invalid inputs reached build or signing tools'
assert_release_entries 0

new_case early-collision
mkdir -p "$(dirname "$archive")"
printf 'existing archive\n' > "$archive"
expect_failure 'Release path already exists:' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'collision reached build or signing tools'
cmp -s "$archive" <(printf 'existing archive\n') || fail 'existing archive changed'
assert_release_entries 1

new_case early-checksum-collision
mkdir -p "$(dirname "$archive")"
printf 'existing checksum\n' > "$checksum"
expect_failure "Release path already exists: build/releases/$archive_name.sha256" 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'checksum collision reached build or signing tools'
cmp -s "$checksum" <(printf 'existing checksum\n') || fail 'existing checksum changed'
assert_release_entries 1

for failure in signing-fails verify-fails verify-extracted-fails notarization-fails rejected missing-status \
  malformed-status stapling-fails gatekeeper-fails; do
  new_case "$failure"
  case "$failure" in
    signing-fails) diagnostic='Fixture signing failed.' ;;
    verify-fails|verify-extracted-fails) diagnostic='Fixture signature verification failed.' ;;
    notarization-fails) diagnostic='Notarytool submission failed (exit 42).' ;;
    rejected|missing-status|malformed-status) diagnostic='Notarization did not return an Accepted status.' ;;
    stapling-fails) diagnostic='Fixture stapling failed.' ;;
    gatekeeper-fails) diagnostic='Fixture Gatekeeper assessment failed.' ;;
  esac
  expect_failure "$diagnostic" 1.2.3 45
  assert_release_entries 0
  case "$failure" in
    verify-fails)
      grep -Fq '<notarytool>' "$case_dir/trace" && fail 'submitted to notarization after failed verification'
      ;;
    verify-extracted-fails)
      grep -Fq '<spctl>' "$case_dir/trace" && fail 'assessed with Gatekeeper after failed final verification'
      ;;
  esac
  case "$failure" in
    notarization-fails) status='In Progress' ;;
    rejected) status=Invalid ;;
    *) continue ;;
  esac
  case "$failure" in
    notarization-fails) notarytool_stderr="notarytool reported:
Fixture error for $fixture_profile
" ;;
    *) notarytool_stderr= ;;
  esac
  diff -u - "$case_dir/output.log" <<NOTARY || fail 'unexpected notarization diagnostic'
Releasing 1.2.3 (45) from HEAD $head_sha. Tag v1.2.3 does not exist yet.
${notarytool_stderr}Notarization status: $status
Notarization submission ID: $fixture_submission_id
$diagnostic
NOTARY
done

new_case early-notes-collision
mkdir -p "$(dirname "$archive")"
printf 'existing notes\n' > "$(dirname "$archive")/Bellhop-1.2.3-45-notes.md"
expect_failure 'Release path already exists:' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'notes collision reached build or signing tools'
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

new_case late-checksum
expect_failure 'Could not publish release checksum:' 1.2.3 45
cmp -s "$checksum" <(printf 'existing checksum\n') || fail 'competing checksum changed'
[ ! -e "$archive" ] && [ ! -L "$archive" ] || fail 'archive published without its checksum'
assert_release_entries 1

new_case late-notes
expect_failure 'Could not publish release notes:' 1.2.3 45
cmp -s "$fixture/build/releases/Bellhop-1.2.3-45-notes.md" <(printf 'existing notes\n') || fail 'competing notes changed'
[ ! -e "$archive" ] && [ ! -L "$archive" ] && [ ! -e "$checksum" ] || fail 'archive or checksum published without the notes'
assert_release_entries 1

echo 'Release packaging tests passed.'
