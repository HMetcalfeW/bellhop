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
mkdir "$template/Resources/ThirdPartyLicenses"
cp Resources/ThirdPartyLicenses/Sparkle.txt "$template/Resources/ThirdPartyLicenses/"
cp .gitignore "$template/"
# The fixture uses 32 zero bytes regardless of the source plist's update key.
fixture_update_key="$(head -c 32 /dev/zero | base64)"
[ "${#fixture_update_key}" -eq 44 ]
set_fixture_update_key() {
  plutil -replace SUPublicEDKey -string "$fixture_update_key" "$1"
}
set_fixture_update_key "$template/Resources/Info.plist"

existing_key_plist="$test_dir/existing-key.plist"
plutil -create xml1 "$existing_key_plist"
plutil -insert SUPublicEDKey -string existing-fixture-value "$existing_key_plist"
set_fixture_update_key "$existing_key_plist"
[ "$(plutil -extract SUPublicEDKey raw -expect string "$existing_key_plist")" = "$fixture_update_key" ] || {
  echo 'The fixture did not replace an existing update key.' >&2
  exit 1
}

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
# A copy of this repository can meet the lock that detached maintenance creates and removes.
git_in "$template" config maintenance.auto false
git_in "$template" add -A
GIT_TRACE="$test_dir/commit.trace" git_in "$template" commit -q -m 'Fixture release source'
grep -Fq 'built-in: git commit' "$test_dir/commit.trace" &&
  ! grep -Fq 'maintenance run' "$test_dir/commit.trace" || {
  echo 'The fixture commit was not traced, or it started git maintenance.' >&2
  exit 1
}
head_sha="$(git_in "$template" rev-parse HEAD)"

# Two tiny thin binaries, so one case can run the script's own lipo calls against the real lipo.
thin="$test_dir/thin"
printf 'int main(void) { return 0; }\n' > "$test_dir/tiny.c"
# A toolchain that cannot build one of the architectures skips only the real-lipo case.
real_lipo=1
for arch in arm64 x86_64; do
  mkdir -p "$thin/$arch"
  for executable in Bellhop bellhop-hook; do
    # The rpaths SwiftPM leaves: the OS runtime, the binary's own directory, shared and
    # architecture-specific absolute toolchain directories (not the OS runtime) and Frameworks.
    if ! clang -arch "$arch" -o "$thin/$arch/$executable" "$test_dir/tiny.c" \
        -Wl,-rpath,/usr/lib/swift -Wl,-rpath,@loader_path \
        -Wl,-rpath,/Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx \
        -Wl,-rpath,"/Library/Developer/CommandLineTools/usr/lib/swift-$arch/macosx" \
        -Wl,-rpath,/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx \
        -Wl,-rpath,@executable_path/../Frameworks > /dev/null 2>&1; then
      echo "SKIP real-lipo: $arch compile unavailable"
      real_lipo=0
      break 2
    fi
  done
done

# A Sparkle.framework with the real layout: Versions/B, Versions/Current and the top-level symlinks,
# and the five executables the release checks. With a working toolchain they are universal, as in
# Sparkle's own binary, so the script's lipo calls run for real in the real-lipo case.
sparkle_fixture="$test_dir/sparkle/Sparkle.framework"
sparkle_rel=(Sparkle Autoupdate Updater.app/Contents/MacOS/Updater
  XPCServices/Installer.xpc/Contents/MacOS/Installer XPCServices/Downloader.xpc/Contents/MacOS/Downloader)
for rel in "${sparkle_rel[@]}"; do
  mkdir -p "$(dirname "$sparkle_fixture/Versions/B/$rel")"
  if [ "$real_lipo" = 1 ]; then
    xcrun lipo -create "$thin/arm64/Bellhop" "$thin/x86_64/Bellhop" -output "$sparkle_fixture/Versions/B/$rel"
  else
    printf '#!/bin/bash\nexit 0\n' > "$sparkle_fixture/Versions/B/$rel"
  fi
  chmod +x "$sparkle_fixture/Versions/B/$rel"
done
mkdir "$sparkle_fixture/Versions/B/Resources" "$sparkle_fixture/Versions/B/Headers"
ln -s B "$sparkle_fixture/Versions/Current"
for link in Sparkle Autoupdate Updater.app XPCServices Resources Headers; do
  ln -s "Versions/Current/$link" "$sparkle_fixture/$link"
done

# The release subprocess can only find these tools. Archive and plist operations are real.
for tool in bash cat chmod cp ln mkdir mv rm; do
  ln -s "/bin/$tool" "$tools/$tool"
done
for tool in awk cmp dirname mktemp plutil readlink shasum; do
  ln -s "/usr/bin/$tool" "$tools/$tool"
done
# The real ditto, except that it can fail, and that an archive extracted for the final checks can
# lose what a broken ZIP round trip would lose.
cat > "$tools/ditto" <<'DITTO'
#!/bin/bash
set -euo pipefail
[ "${RELEASE_TEST_MODE:-}" != ditto-fails ] || { echo 'Fixture ditto failed.' >&2; exit 1; }
/usr/bin/ditto "$@"
if [ "${1:-}" = -x ] && [ "${2:-}" = -k ] && [ "${4:-}" != "${4%/extracted}" ]; then
  extracted_app="$4/Bellhop.app"
  case "$RELEASE_TEST_MODE" in
    extract-loses-feed) plutil -remove SUFeedURL "$extracted_app/Contents/Info.plist" ;;
    extract-loses-symlink)
      rm "$extracted_app/Contents/Frameworks/Sparkle.framework/Versions/Current"
      cp -R "$extracted_app/Contents/Frameworks/Sparkle.framework/Versions/B" \
        "$extracted_app/Contents/Frameworks/Sparkle.framework/Versions/Current"
      ;;
    extract-loses-license) rm "$extracted_app/Contents/Resources/Sparkle-LICENSE.txt" ;;
  esac
fi
DITTO
chmod +x "$tools/ditto"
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
      if [ "$RELEASE_TEST_MODE" != no-framework ]; then
        ditto "$RELEASE_TEST_SPARKLE" "$products/Sparkle.framework"
      fi
      if [ "$RELEASE_TEST_MODE" = incomplete-framework ]; then
        rm "$products/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer"
      fi
      for executable in Bellhop bellhop-hook; do
        if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
          cp "$RELEASE_TEST_THIN/${products#products/}/$executable" "$products/$executable"
        else
          arch="${products#products/}"
          {
            printf '#!/bin/bash\n'
            printf '# ARCH %s\n' "$arch"
            printf '# RPATH %s /usr/lib/swift\n' "$arch"
            printf '# RPATH %s @loader_path\n' "$arch"
            if [ "$RELEASE_TEST_MODE" = asymmetric-rpaths ]; then
              printf '# RPATH %s /Library/Developer/CommandLineTools/usr/lib/swift-%s/macosx\n' "$arch" "$arch"
            else
              printf '# RPATH %s /Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx\n' "$arch"
              printf '# RPATH %s /Applications/Xcode.app/usr/lib/swift/macosx\n' "$arch"
            fi
            if [ "$RELEASE_TEST_MODE" != missing-frameworks-x86_64 ] || [ "$arch" != x86_64 ]; then
              printf '# RPATH %s @executable_path/../Frameworks\n' "$arch"
            fi
            printf ': > "$RELEASE_TEST_FORBIDDEN"\nexit 1\n'
          } > "$products/$executable"
        fi
      done
    fi
    ;;
  codesign)
    if [ "$1" = --force ] && [ "$RELEASE_TEST_MODE" = signing-fails ]; then
      echo 'Fixture signing failed.' >&2
      exit 1
    fi
    if [ "$1" = --force ]; then
      case "$RELEASE_TEST_MODE:$*" in
        nested-signing-fails:*Downloader.xpc*)
          echo 'Fixture nested signing failed.' >&2
          exit 1
          ;;
      esac
    fi
    if [ "$1" = --verify ]; then
      case "$RELEASE_TEST_MODE:$*" in
        verify-fails:*|verify-extracted-fails:*/extracted/*|verify-nested-fails:*Installer.xpc*|\
        verify-nested-extracted-fails:*/extracted/*Updater.app*)
          echo 'Fixture signature verification failed.' >&2
          exit 1
          ;;
      esac
    fi
    ;;
  xcrun)
    case "$1 $2" in
      'lipo -archs')
        if [ "$#" -ne 3 ] || [ ! -f "$3" ]; then
          echo 'Fixture expected lipo -archs FILE.' >&2
          exit 1
        fi
        if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
          exec /usr/bin/xcrun "$@"
        fi
        awk '/^# ARCH / { out = (out ? out " " : "") $3 } END { print (out ? out : "arm64") }' "$3"
        ;;
      'lipo -create')
        # Only the real syntax: lipo -create IN1 IN2 -output OUT. [ ] && [ ] would not stop set -e.
        if [ "$#" -ne 6 ] || [ "$5" != -output ] || [ ! -f "$3" ] || [ ! -f "$4" ]; then
          echo 'Fixture expected lipo -create IN1 IN2 -output OUT.' >&2
          exit 1
        fi
        if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
          exec /usr/bin/xcrun "$@"
        fi
        {
          printf '#!/bin/bash\n'
          awk '/^# (ARCH|RPATH) / { print }' "$3" "$4"
          printf ': > "$RELEASE_TEST_FORBIDDEN"\nexit 1\n'
        } > "$6"
        ;;
      'lipo '*)
        if [ "$#" -eq 6 ] && [ -f "$2" ] && [ "$3" = -thin ] && [ -n "$4" ] && [ "$5" = -output ]; then
          if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
            exec /usr/bin/xcrun "$@"
          fi
          awk -v a="$4" '
            $0 == "# ARCH " a { found = 1; print }
            index($0, "# RPATH " a " ") == 1 { print }
            END { if (!found) exit 1 }
          ' "$2" > "$6.meta" || { rm -f "$6.meta"; echo "Fixture lipo -thin: arch $4 not in $2" >&2; exit 1; }
          {
            printf '#!/bin/bash\n'
            cat "$6.meta"
            printf ': > "$RELEASE_TEST_FORBIDDEN"\nexit 1\n'
          } > "$6"
          rm -f "$6.meta"
        elif [ "$#" -eq 5 ] && [ -f "$2" ] && [ "$3" = -verify_arch ] &&
             [ "$4" = arm64 ] && [ "$5" = x86_64 ]; then
          if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
            exec /usr/bin/xcrun "$@"
          fi
        else
          echo 'Fixture expected lipo INPUT -verify_arch arm64 x86_64 or lipo INPUT -thin ARCH -output OUT.' >&2
          exit 1
        fi
        ;;
      'otool -l'|'otool -arch')
        if [ "$2" = -l ]; then
          [ "$#" -eq 3 ] && [ -f "$3" ] || { echo 'Fixture expected otool -l FILE.' >&2; exit 1; }
          otool_arch=""
          otool_file="$3"
        else
          [ "$#" -eq 5 ] && [ -n "$3" ] && [ "$4" = -l ] && [ -f "$5" ] || {
            echo 'Fixture expected otool -arch ARCH -l FILE.' >&2; exit 1; }
          otool_arch="$3"
          otool_file="$5"
        fi
        if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
          exec /usr/bin/xcrun "$@"
        fi
        if awk '/^# ARCH / { found = 1 } END { exit !found }' "$otool_file"; then
          awk -v target_arch="$otool_arch" '
            BEGIN {
              print "Load command 14"
              print "          cmd LC_LOAD_DYLIB"
              print "      cmdsize 56"
              print "         name /usr/lib/libSystem.B.dylib (offset 24)"
              n = 15
            }
            /^# ARCH / {
              if (target_arch == "" || $3 == target_arch) arch_ok = 1
            }
            /^# RPATH / {
              a = $3
              if (target_arch != "" && a != target_arch) next
              rp = $0
              sub(/^# RPATH [^ ]+ /, "", rp)
              printf "Load command %d\n          cmd LC_RPATH\n      cmdsize 80\n         path %s (offset 12)\n", n++, rp
            }
            END { if (!arch_ok) exit 1 }
          ' "$otool_file"
        else
          # Real otool -l layout, with the rpaths SwiftPM leaves behind and a dylib entry that is not one.
          printf '%s\n' 'Load command 14' '          cmd LC_LOAD_DYLIB' '      cmdsize 56' \
            '         name /usr/lib/libSystem.B.dylib (offset 24)' \
            'Load command 15' '          cmd LC_RPATH' '      cmdsize 32' '         path /usr/lib/swift (offset 12)' \
            'Load command 16' '          cmd LC_RPATH' '      cmdsize 32' '         path @loader_path (offset 12)' \
            'Load command 17' '          cmd LC_RPATH' '      cmdsize 80' \
            '         path /Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx (offset 12)' \
            'Load command 18' '          cmd LC_RPATH' '      cmdsize 80' \
            '         path /Applications/Xcode.app/usr/lib/swift/macosx (offset 12)' \
            'Load command 19' '          cmd LC_RPATH' '      cmdsize 56' \
            '         path @executable_path/../Frameworks (offset 12)'
        fi
        ;;
      'install_name_tool -delete_rpath')
        if [ "$#" -ne 4 ] || [ ! -f "$4" ]; then
          echo 'Fixture expected install_name_tool -delete_rpath RPATH FILE.' >&2
          exit 1
        fi
        if [[ "$RELEASE_TEST_MODE" == real-lipo* ]]; then
          exec /usr/bin/xcrun "$@"
        fi
        if [ "$RELEASE_TEST_MODE" = rpath-delete-fails ]; then
          echo 'Fixture rpath deletion failed.' >&2
          exit 1
        fi
        if awk '/^# ARCH / { found = 1 } END { exit !found }' "$4"; then
          # Match real install_name_tool: fail if any architecture slice in the file lacks RPATH.
          awk -v del="$3" '
            /^# ARCH / { archs[++na] = $3; print; next }
            /^# RPATH / {
              a = $3
              rp = $0
              sub(/^# RPATH [^ ]+ /, "", rp)
              if (rp == del) { deleted[a] = 1; next }
              print; next
            }
            { print }
            END {
              for (i = 1; i <= na; i++) {
                if (!deleted[archs[i]]) {
                  printf "install_name_tool: no LC_RPATH %s in %s slice\n", del, archs[i] > "/dev/stderr"
                  exit 1
                }
              }
            }
          ' "$4" > "$4.rpath.tmp" || { rm -f "$4.rpath.tmp"; exit 1; }
          mv "$4.rpath.tmp" "$4"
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
    RELEASE_TEST_THIN="$thin" RELEASE_TEST_SPARKLE="$sparkle_fixture" \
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

When Bellhop 0.3.0 or later offers an update, choose **Update & Restart** in the island or in Settings → About.

From an earlier version, upgrade once with `brew upgrade --cask hmetcalfew/bellhop/bellhop` or download the ZIP below and replace the app.
Plain `brew upgrade` skips this cask because Bellhop provides its own updates.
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
cmp -s "$template/Resources/Info.plist" "$fixture/Resources/Info.plist" || fail 'source plist changed'

check_plist() {
  local key="$1" expected="$2" path="${3:-$app/Contents/Info.plist}"
  [ "$(plutil -extract "$key" raw -expect string "$path")" = "$expected" ] ||
    fail "unexpected value for $key"
}
check_plist CFBundleShortVersionString 1.2.3
check_plist CFBundleVersion 45
# The feed URL exists in the release only, never in the source plist, the repository's own or the fixture's.
feed_url=https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml
check_plist SUFeedURL "$feed_url"
check_plist SUPublicEDKey "$fixture_update_key"
for source_plist in Resources/Info.plist "$fixture/Resources/Info.plist"; do
  if plutil -extract SUFeedURL raw "$source_plist" > /dev/null 2>&1; then
    fail "SUFeedURL is in a source plist: $source_plist"
  fi
done
# The repository's plist carries the update policy keys: automatic checks on, verification before
# extraction, a signed feed required, automatic installs off (the public key arrives from the owner).
for key in SUEnableAutomaticChecks SUVerifyUpdateBeforeExtraction SURequireSignedFeed; do
  [ "$(plutil -extract "$key" raw -expect bool Resources/Info.plist)" = true ] || fail "$key is not true in the source plist"
  [ "$(plutil -extract "$key" raw -expect bool "$app/Contents/Info.plist")" = true ] || fail "$key is not true in the built plist"
done
[ "$(plutil -extract SUAllowsAutomaticUpdates raw -expect bool Resources/Info.plist)" = false ] ||
  fail 'SUAllowsAutomaticUpdates is not false in the source plist'
[ "$(plutil -extract SUSignedFeedFailureExpirationInterval raw -expect integer Resources/Info.plist)" = 0 ] ||
  fail 'SUSignedFeedFailureExpirationInterval is not the number 0 in the source plist'
# Sparkle ships whole: the symlinks survive the ZIP, the licence is in the bundle, both slices are present.
framework="$app/Contents/Frameworks/Sparkle.framework"
[ "$(readlink "$framework/Versions/Current")" = B ] || fail 'Versions/Current is not a symlink to B in the archive'
for link in Sparkle Autoupdate Updater.app XPCServices Resources Headers; do
  [ "$(readlink "$framework/$link")" = "Versions/Current/$link" ] || fail "top-level $link is not a symlink in the archive"
done
for rel in "${sparkle_rel[@]}"; do
  [ -x "$framework/Versions/B/$rel" ] || fail "archived Sparkle part is missing or not executable: $rel"
done
cmp -s Resources/ThirdPartyLicenses/Sparkle.txt "$app/Contents/Resources/Sparkle-LICENSE.txt" ||
  fail "archive lacks Sparkle's licence"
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
# A Developer ID build has a Team ID, so library validation stays on; only local builds drop it.
if grep -Fq 'disable-library-validation' Resources/Release.entitlements; then
  fail 'Release.entitlements must not disable library validation'
fi

developer_id='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "TESTTEAM01"'
sf=STAGE/Bellhop.app/Contents/Frameworks/Sparkle.framework
ef=STAGE/extracted/Bellhop.app/Contents/Frameworks/Sparkle.framework
uf=STAGE/universal/Sparkle.framework
sign="<codesign><--force><--sign><$fixture_identity><--options><runtime><--timestamp>"
diff -u - "$case_dir/trace" <<TRACE || fail 'release command sequence or arguments changed'
<swift><build><-c><release><--triple><arm64-apple-macosx14.0>
<swift><build><-c><release><--triple><arm64-apple-macosx14.0><--show-bin-path>
<swift><build><-c><release><--triple><x86_64-apple-macosx14.0>
<swift><build><-c><release><--triple><x86_64-apple-macosx14.0><--show-bin-path>
<xcrun><lipo><-archs><STAGE/thin/arm64/Bellhop>
<xcrun><otool><-l><STAGE/thin/arm64/Bellhop>
<xcrun><install_name_tool><-delete_rpath></Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx><STAGE/thin/arm64/Bellhop>
<xcrun><install_name_tool><-delete_rpath></Applications/Xcode.app/usr/lib/swift/macosx><STAGE/thin/arm64/Bellhop>
<xcrun><lipo><-archs><STAGE/thin/x86_64/Bellhop>
<xcrun><otool><-l><STAGE/thin/x86_64/Bellhop>
<xcrun><install_name_tool><-delete_rpath></Library/Developer/CommandLineTools/usr/lib/swift-6.2/macosx><STAGE/thin/x86_64/Bellhop>
<xcrun><install_name_tool><-delete_rpath></Applications/Xcode.app/usr/lib/swift/macosx><STAGE/thin/x86_64/Bellhop>
<xcrun><lipo><-create><STAGE/thin/arm64/Bellhop><STAGE/thin/x86_64/Bellhop><-output><STAGE/universal/Bellhop>
<xcrun><lipo><STAGE/universal/Bellhop><-verify_arch><arm64><x86_64>
<xcrun><lipo><-create><products/arm64/bellhop-hook><products/x86_64/bellhop-hook><-output><STAGE/universal/bellhop-hook>
<xcrun><lipo><STAGE/universal/bellhop-hook><-verify_arch><arm64><x86_64>
<xcrun><lipo><$uf/Versions/B/Sparkle><-verify_arch><arm64><x86_64>
<xcrun><lipo><$uf/Versions/B/Autoupdate><-verify_arch><arm64><x86_64>
<xcrun><lipo><$uf/Versions/B/Updater.app/Contents/MacOS/Updater><-verify_arch><arm64><x86_64>
<xcrun><lipo><$uf/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer><-verify_arch><arm64><x86_64>
<xcrun><lipo><$uf/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader><-verify_arch><arm64><x86_64>
<xcrun><lipo><-archs><STAGE/Bellhop.app.partial/Contents/MacOS/Bellhop>
<xcrun><otool><-arch><arm64><-l><STAGE/Bellhop.app.partial/Contents/MacOS/Bellhop>
<xcrun><otool><-arch><x86_64><-l><STAGE/Bellhop.app.partial/Contents/MacOS/Bellhop>
${sign}<$sf/Versions/B/XPCServices/Installer.xpc>
${sign}<--preserve-metadata=entitlements><$sf/Versions/B/XPCServices/Downloader.xpc>
${sign}<$sf/Versions/B/Autoupdate>
${sign}<$sf/Versions/B/Updater.app>
${sign}<$sf>
<codesign><--force><--sign><$fixture_identity><--identifier><dev.bellhop.hook><--options><runtime><--timestamp><STAGE/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--force><--sign><$fixture_identity><--identifier><dev.bellhop.app><--options><runtime><--timestamp><--entitlements><Resources/Release.entitlements><STAGE/Bellhop.app>
<codesign><--verify><--strict><-R><=identifier "dev.bellhop.hook" and $developer_id><STAGE/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--verify><--strict><-R><=$developer_id><$sf/Versions/B/XPCServices/Installer.xpc>
<codesign><--verify><--strict><-R><=$developer_id><$sf/Versions/B/XPCServices/Downloader.xpc>
<codesign><--verify><--strict><-R><=$developer_id><$sf/Versions/B/Autoupdate>
<codesign><--verify><--strict><-R><=$developer_id><$sf/Versions/B/Updater.app>
<codesign><--verify><--strict><-R><=$developer_id><$sf>
<codesign><--verify><--deep><--strict><-R><=identifier "dev.bellhop.app" and $developer_id><STAGE/Bellhop.app>
<xcrun><notarytool><submit><STAGE/submission.zip><--keychain-profile><$fixture_profile><--wait><--output-format><json>
<xcrun><stapler><staple><STAGE/Bellhop.app>
<xcrun><stapler><validate><STAGE/Bellhop.app>
<codesign><--verify><--strict><-R><=identifier "dev.bellhop.hook" and $developer_id><STAGE/extracted/Bellhop.app/Contents/MacOS/bellhop-hook>
<codesign><--verify><--strict><-R><=$developer_id><$ef/Versions/B/XPCServices/Installer.xpc>
<codesign><--verify><--strict><-R><=$developer_id><$ef/Versions/B/XPCServices/Downloader.xpc>
<codesign><--verify><--strict><-R><=$developer_id><$ef/Versions/B/Autoupdate>
<codesign><--verify><--strict><-R><=$developer_id><$ef/Versions/B/Updater.app>
<codesign><--verify><--strict><-R><=$developer_id><$ef>
<codesign><--verify><--deep><--strict><-R><=identifier "dev.bellhop.app" and $developer_id><STAGE/extracted/Bellhop.app>
<xcrun><stapler><validate><STAGE/extracted/Bellhop.app>
<spctl><--assess><--type><execute><--verbose><STAGE/extracted/Bellhop.app>
TRACE

# The seven signatures, by their flags: the entitlements file only on the app, the preserved
# entitlements only on Downloader.xpc, and no --deep beside --sign.
[ "$(grep -c '<--force>' "$case_dir/trace")" -eq 7 ] || fail 'expected exactly seven signatures'
[ "$(grep -Fc '<--entitlements>' "$case_dir/trace")" -eq 1 ] &&
  grep -Fq '<STAGE/Bellhop.app>' < <(grep -F '<--entitlements>' "$case_dir/trace") ||
  fail 'the entitlements file is not on the app alone'
[ "$(grep -Fc '<--preserve-metadata=entitlements>' "$case_dir/trace")" -eq 1 ] &&
  grep -Fq 'Downloader.xpc' < <(grep -F '<--preserve-metadata=entitlements>' "$case_dir/trace") ||
  fail 'preserved entitlements are not on Downloader.xpc alone'
if grep -Fq '<--deep>' < <(grep -F '<--sign>' "$case_dir/trace"); then fail 'a signature used --deep'; fi
# Five Sparkle parts, verified against the team's Developer ID in the stage and again in the extracted archive.
[ "$(grep -Fc '<--strict><-R><=anchor apple generic' "$case_dir/trace")" -eq 10 ] ||
  fail 'expected ten Sparkle part verifications'

# The fake lipo must reject every argument order the real one rejects.
new_case lipo-fixture
: > "$case_dir/thin-in"
for bad in 'lipo -verify_arch arm64 x86_64 thin-in' 'lipo thin-in arm64 x86_64 -verify_arch' \
  'lipo -create -output out thin-in thin-in' 'lipo -create thin-in -output out' \
  'lipo -create thin-in thin-in out -output' \
  'lipo thin-in -archs' 'lipo -archs' \
  'lipo -thin arm64 thin-in -output out' 'lipo thin-in -thin arm64 out -output'; do
  # shellcheck disable=SC2086 # word splitting builds the argument list
  if (cd "$case_dir" && RELEASE_TEST_MODE=lipo-fixture RELEASE_TEST_TRACE=/dev/null \
      RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$tools/xcrun" $bad > /dev/null 2>&1); then
    fail "fixture lipo accepted: $bad"
  fi
done
(cd "$case_dir" && RELEASE_TEST_MODE=lipo-fixture RELEASE_TEST_TRACE=/dev/null \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$tools/xcrun" lipo -create thin-in thin-in -output out) ||
  fail 'fixture lipo rejected the real -create syntax'
(cd "$case_dir" && RELEASE_TEST_MODE=lipo-fixture RELEASE_TEST_TRACE=/dev/null \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$tools/xcrun" lipo -archs thin-in > /dev/null) ||
  fail 'fixture lipo rejected the real -archs syntax'
[ ! -e "$case_dir/forbidden" ] || fail 'fixture lipo self-check hit a forbidden command'

# Thin slices with architecture-specific absolute rpaths scrub cleanly before lipo.
new_case asymmetric-rpaths
run_release 1.2.3 45 || fail 'release with slice-specific rpaths failed'
[ ! -e "$case_dir/forbidden" ] || fail 'asymmetric-rpaths hit a forbidden command'
assert_release_entries 3
grep -Fq '<xcrun><install_name_tool><-delete_rpath></Library/Developer/CommandLineTools/usr/lib/swift-arm64/macosx><STAGE/thin/arm64/Bellhop>' "$case_dir/trace" ||
  fail 'arm64 thin slice did not delete its arm64-only rpath'
grep -Fq '<xcrun><install_name_tool><-delete_rpath></Library/Developer/CommandLineTools/usr/lib/swift-x86_64/macosx><STAGE/thin/x86_64/Bellhop>' "$case_dir/trace" ||
  fail 'x86_64 thin slice did not delete its x86_64-only rpath'

# Missing @executable_path/../Frameworks in even one slice fails closed before lipo or signing.
new_case missing-frameworks-x86_64
expect_failure '@executable_path/../Frameworks' 1.2.3 45
assert_release_entries 0
grep -Fq '<codesign>' "$case_dir/trace" && fail 'signed a release whose x86_64 slice lacked Frameworks rpath'

# The script's own lipo commands, run by the real lipo on real thin binaries (including asymmetric
# per-arch rpaths).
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
  # SwiftPM's absolute toolchain rpaths are gone from every slice, and the app's Frameworks directory stays.
  for arch in arm64 x86_64; do
    rpaths="$(xcrun otool -arch "$arch" -l "$fixture/unpacked/Bellhop.app/Contents/MacOS/Bellhop" |
      awk '$1 == "cmd" { r = ($2 == "LC_RPATH") } r && $1 == "path" { print $2 }')"
    case "
$rpaths
" in *'
@executable_path/../Frameworks
'*) ;; *) fail "$arch: the Frameworks rpath is missing: $rpaths" ;; esac
    case "
$rpaths
" in *'
/usr/lib/swift
'*) ;; *) fail "$arch: the OS Swift runtime rpath was removed: $rpaths" ;; esac
    while IFS= read -r rpath; do
      case "$rpath" in /usr/lib/swift) ;; /*) fail "$arch: an absolute toolchain rpath survived: $rpath" ;; esac
    done <<< "$rpaths"
  done
  for rel in "${sparkle_rel[@]}"; do
    xcrun lipo "$fixture/unpacked/Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B/$rel" \
      -verify_arch arm64 x86_64 || fail "Sparkle part $rel failed real lipo -verify_arch"
  done
  # The swapped order (archs before the file) is invalid, so the check above is not vacuous.
  if xcrun lipo -verify_arch arm64 x86_64 "$universal" > /dev/null 2>&1; then
    fail 'real lipo accepted the old argument order'
  fi

  # Real universal binary passed directly to assemble-app.sh with slice-specific rpaths and a
  # trailing slash on APP: thins, scrubs each slice independently, re-lipos, and stages at sibling.
  new_case real-lipo-assemble-fat
  mkdir -p "$case_dir/bin" "$case_dir/out"
  xcrun lipo -create "$thin/arm64/Bellhop" "$thin/x86_64/Bellhop" -output "$case_dir/bin/Bellhop"
  xcrun lipo -create "$thin/arm64/bellhop-hook" "$thin/x86_64/bellhop-hook" -output "$case_dir/bin/bellhop-hook"
  chmod +x "$case_dir/bin/Bellhop" "$case_dir/bin/bellhop-hook"
  ditto "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
  env -i PATH="$tools" RELEASE_TEST_MODE=real-lipo-assemble-fat RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/out/Bellhop.app/" > "$case_dir/output.log" 2>&1 ||
    fail 'assemble-app.sh failed on a real universal binary with asymmetric rpaths and trailing slash'
  [ -x "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" ] || fail 'assembled universal binary missing'
  [ ! -e "$case_dir/out/Bellhop.app/.partial" ] && [ ! -e "$case_dir/out/Bellhop.app.partial" ] ||
    fail 'trailing-slash assembly left a partial directory'
  xcrun lipo "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" -verify_arch arm64 x86_64 ||
    fail 'assembled universal binary lost an architecture'
  for arch in arm64 x86_64; do
    rpaths="$(xcrun otool -arch "$arch" -l "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" |
      awk '$1 == "cmd" { r = ($2 == "LC_RPATH") } r && $1 == "path" { print $2 }')"
    case "
$rpaths
" in *'
@executable_path/../Frameworks
'*) ;; *) fail "real-lipo-assemble-fat $arch: missing Frameworks rpath: $rpaths" ;; esac
    while IFS= read -r rpath; do
      case "$rpath" in /usr/lib/swift) ;; /*) fail "real-lipo-assemble-fat $arch: stray absolute rpath: $rpath" ;; esac
    done <<< "$rpaths"
  done

  # Real universal binary where arm64 has Frameworks rpath but x86_64 does not: must fail closed.
  new_case real-lipo-assemble-missing-frameworks
  mkdir -p "$case_dir/bin" "$case_dir/out"
  clang -arch x86_64 -o "$case_dir/x86_64-no-fw" "$test_dir/tiny.c" -Wl,-rpath,/usr/lib/swift
  xcrun lipo -create "$thin/arm64/Bellhop" "$case_dir/x86_64-no-fw" -output "$case_dir/bin/Bellhop"
  cp "$thin/arm64/bellhop-hook" "$case_dir/bin/bellhop-hook"
  chmod +x "$case_dir/bin/Bellhop" "$case_dir/bin/bellhop-hook"
  ditto "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
  if env -i PATH="$tools" RELEASE_TEST_MODE=real-lipo-assemble-missing-frameworks \
      RELEASE_TEST_TRACE="$case_dir/trace" RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" \
      "$fixture/scripts/assemble-app.sh" "$case_dir/bin" "$case_dir/out/Bellhop.app" \
      > "$case_dir/output.log" 2>&1; then
    fail 'assemble-app.sh accepted a universal binary missing Frameworks rpath in x86_64'
  fi
  grep -Fq 'x86_64 slice' "$case_dir/output.log" || fail 'missing-slice diagnostic did not name x86_64'
  [ -z "$(ls -A "$case_dir/out")" ] || fail 'failed universal assembly left artifacts on disk'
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

new_case maximum-build
run_release 1.2.3 9223372036854775807 || fail 'release with the maximum build failed'
[ -f "$fixture/build/releases/Bellhop-1.2.3-9223372036854775807.zip" ] ||
  fail 'the maximum build was not used in the archive name'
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
for build in 9223372036854775808 10000000000000000000; do
  expect_failure 'The release build must be at most 9223372036854775807.' 1.2.3 "$build"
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

# The update key and the feed URL are checked before anything is built.
new_case no-update-key
plutil -remove SUPublicEDKey "$fixture/Resources/Info.plist"
git_in "$fixture" commit -q -am 'Drop the update key'
expect_failure 'SUPublicEDKey' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'a missing update key reached build or signing tools'
assert_release_entries 0

new_case malformed-update-key
for bad_key in not-a-key "$(printf 'A%.0s' {1..44})" "$(printf 'A%.0s' {1..42})!=" "${fixture_update_key}A" "$fixture_update_key"$'\n'; do
  plutil -replace SUPublicEDKey -string "$bad_key" "$fixture/Resources/Info.plist"
  git_in "$fixture" commit -q -am "Malformed update key $bad_key"
  expect_failure 'SUPublicEDKey' 1.2.3 45
  [ ! -s "$case_dir/trace" ] || fail 'a malformed update key reached build or signing tools'
  assert_release_entries 0
done

new_case noncanonical-update-key
plutil -replace SUPublicEDKey -string "${fixture_update_key%??}B=" "$fixture/Resources/Info.plist"
git_in "$fixture" commit -q -am 'Set a noncanonical update key'
expect_failure 'SUPublicEDKey' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'a noncanonical update key reached build or signing tools'
assert_release_entries 0

for invalid_minimum in trailing-newline trailing-markup integer; do
  new_case "invalid-minimum-$invalid_minimum"
  case "$invalid_minimum" in
    trailing-newline) type=-string value=$'14.0\n' ;;
    trailing-markup) type=-string value='14.0<' ;;
    integer) type=-integer value=14 ;;
  esac
  plutil -replace LSMinimumSystemVersion "$type" "$value" "$fixture/Resources/Info.plist"
  git_in "$fixture" commit -q -am 'Set an invalid minimum macOS version'
  expect_failure 'LSMinimumSystemVersion' 1.2.3 45
  if grep -Eq '<(codesign|notarytool)>' "$case_dir/trace"; then
    fail 'invalid minimum macOS version reached signing or notarization'
  fi
  assert_release_entries 0
done

new_case feed-url-in-source
plutil -insert SUFeedURL -string https://example.invalid/appcast.xml "$fixture/Resources/Info.plist"
git_in "$fixture" commit -q -am 'Commit a feed URL'
expect_failure 'SUFeedURL' 1.2.3 45
[ ! -s "$case_dir/trace" ] || fail 'a source feed URL reached build or signing tools'
assert_release_entries 0

# assemble-app.sh refuses a bin directory without the framework, and leaves no half-built app.
new_case assemble-no-framework
mkdir "$case_dir/bin"
: > "$case_dir/bin/Bellhop"
: > "$case_dir/bin/bellhop-hook"
if env -i PATH="$tools" "$fixture/scripts/assemble-app.sh" "$case_dir/bin" "$case_dir/Bellhop.app" \
    > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh built an app without Sparkle.framework'
fi
grep -Fq 'Sparkle.framework' "$case_dir/output.log" || fail 'assemble-app.sh did not name the missing framework'
[ ! -e "$case_dir/Bellhop.app" ] || fail 'assemble-app.sh left a half-built app'

# A step that fails midway leaves neither the app nor its work directory.
new_case assemble-ditto-fails
mkdir "$case_dir/bin"
: > "$case_dir/bin/Bellhop"
: > "$case_dir/bin/bellhop-hook"
cp -R "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
if env -i PATH="$tools" RELEASE_TEST_MODE=ditto-fails RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/out/Bellhop.app" > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh succeeded although ditto failed'
fi
grep -Fq 'Fixture ditto failed.' "$case_dir/output.log" || fail 'assemble-app.sh hid the ditto failure'
[ -z "$(ls -A "$case_dir/out")" ] || fail 'a failed assembly left files beside the app path'

# An app that already exists is refused and left alone.
new_case app-exists
mkdir -p "$case_dir/bin" "$case_dir/Bellhop.app"
: > "$case_dir/Bellhop.app/keep"
cp -R "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
if env -i PATH="$tools" RELEASE_TEST_MODE=app-exists RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/Bellhop.app" > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh replaced an existing app'
fi
[ -e "$case_dir/Bellhop.app/keep" ] && [ ! -e "$case_dir/Bellhop.app.partial" ] || fail 'a refused assembly changed the disk'
# An existing app with a trailing slash is refused the same way.
if env -i PATH="$tools" RELEASE_TEST_MODE=app-exists RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/Bellhop.app/" > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh accepted an existing app with a trailing slash'
fi
[ -e "$case_dir/Bellhop.app/keep" ] && [ ! -e "$case_dir/Bellhop.app/.partial" ] && [ ! -e "$case_dir/Bellhop.app.partial" ] ||
  fail 'trailing-slash refusal changed the disk'

# Trailing slashes on APP are stripped before sibling staging and rename; bare / and dot paths are refused.
new_case assemble-trailing-slash
mkdir -p "$case_dir/bin"
: > "$case_dir/bin/Bellhop"
: > "$case_dir/bin/bellhop-hook"
cp -R "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
env -i PATH="$tools" RELEASE_TEST_MODE=assemble-trailing-slash RELEASE_TEST_TRACE="$case_dir/trace" \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
  "$case_dir/bin" "$case_dir/out1/Bellhop.app/" > "$case_dir/output.log" 2>&1 ||
  fail 'assemble-app.sh failed on a single trailing slash'
[ -f "$case_dir/out1/Bellhop.app/Contents/Info.plist" ] || fail 'single trailing slash did not assemble at Bellhop.app'
[ ! -e "$case_dir/out1/Bellhop.app/.partial" ] && [ ! -e "$case_dir/out1/Bellhop.app.partial" ] &&
  [ ! -e "$case_dir/out1/Bellhop.app/Bellhop.app" ] || fail 'single trailing slash left nested or partial dirs'
grep -Fq "<$case_dir/out1/Bellhop.app.partial/Contents/MacOS/Bellhop>" "$case_dir/trace" ||
  fail 'single trailing slash did not stage at sibling Bellhop.app.partial'
env -i PATH="$tools" RELEASE_TEST_MODE=assemble-trailing-slash RELEASE_TEST_TRACE="$case_dir/trace" \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
  "$case_dir/bin" "$case_dir/out2/Bellhop.app///" > "$case_dir/output.log" 2>&1 ||
  fail 'assemble-app.sh failed on multiple trailing slashes'
[ -f "$case_dir/out2/Bellhop.app/Contents/Info.plist" ] && [ ! -e "$case_dir/out2/Bellhop.app.partial" ] ||
  fail 'multiple trailing slashes did not assemble cleanly'
ln -s "$case_dir/no-such-target" "$case_dir/dangling.app"
if env -i PATH="$tools" RELEASE_TEST_MODE=assemble-trailing-slash RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/dangling.app/" > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh replaced a dangling symlink given with a trailing slash'
fi
[ -L "$case_dir/dangling.app" ] || fail 'dangling symlink was altered'
for bad_app in '' / /// . ./ .. "$case_dir/." "$case_dir/.."; do
  if env -i PATH="$tools" RELEASE_TEST_MODE=assemble-trailing-slash RELEASE_TEST_TRACE="$case_dir/trace" \
      RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
      "$case_dir/bin" "$bad_app" > "$case_dir/output.log" 2>&1; then
    fail "assemble-app.sh accepted invalid app path: $bad_app"
  fi
  grep -Fq 'Invalid app path:' "$case_dir/output.log" || fail "missing invalid-path diagnostic for: $bad_app"
done

# Stubbed direct assemble-app.sh on an unscrubbed universal binary with slice-specific rpaths:
# verifies thin-and-scrub handles asymmetric slices and rejects a slice missing Frameworks rpath.
new_case assemble-fat-asymmetric
mkdir -p "$case_dir/bin" "$case_dir/out"
cat > "$case_dir/bin/Bellhop" <<'FAT'
#!/bin/bash
# ARCH arm64
# RPATH arm64 /usr/lib/swift
# RPATH arm64 /Library/Developer/arm64-only/swift
# RPATH arm64 @executable_path/../Frameworks
# ARCH x86_64
# RPATH x86_64 /usr/lib/swift
# RPATH x86_64 /Library/Developer/x86_64-only/swift
# RPATH x86_64 @executable_path/../Frameworks
: > "$RELEASE_TEST_FORBIDDEN"
exit 1
FAT
: > "$case_dir/bin/bellhop-hook"
cp -R "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
env -i PATH="$tools" RELEASE_TEST_MODE=assemble-fat-asymmetric RELEASE_TEST_TRACE="$case_dir/trace" \
  RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
  "$case_dir/bin" "$case_dir/out/Bellhop.app" > "$case_dir/output.log" 2>&1 ||
  fail 'assemble-app.sh failed on stubbed universal binary with asymmetric rpaths'
[ -f "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" ] || fail 'stubbed universal app missing'
grep -Fq 'arm64-only' "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" && fail 'arm64-only rpath survived'
grep -Fq 'x86_64-only' "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" && fail 'x86_64-only rpath survived'
grep -Fq '# RPATH arm64 @executable_path/../Frameworks' "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" ||
  fail 'arm64 lost Frameworks rpath'
grep -Fq '# RPATH x86_64 @executable_path/../Frameworks' "$case_dir/out/Bellhop.app/Contents/MacOS/Bellhop" ||
  fail 'x86_64 lost Frameworks rpath'
[ -z "$(find "$case_dir/out/Bellhop.app" -name '.bellhop-slices.*')" ] || fail 'slice temp dir leaked into app'

new_case assemble-fat-missing-frameworks
mkdir -p "$case_dir/bin" "$case_dir/out"
cat > "$case_dir/bin/Bellhop" <<'FAT'
#!/bin/bash
# ARCH arm64
# RPATH arm64 /usr/lib/swift
# RPATH arm64 @executable_path/../Frameworks
# ARCH x86_64
# RPATH x86_64 /usr/lib/swift
: > "$RELEASE_TEST_FORBIDDEN"
exit 1
FAT
: > "$case_dir/bin/bellhop-hook"
cp -R "$sparkle_fixture" "$case_dir/bin/Sparkle.framework"
if env -i PATH="$tools" RELEASE_TEST_MODE=assemble-fat-missing-frameworks RELEASE_TEST_TRACE="$case_dir/trace" \
    RELEASE_TEST_FORBIDDEN="$case_dir/forbidden" "$fixture/scripts/assemble-app.sh" \
    "$case_dir/bin" "$case_dir/out/Bellhop.app" > "$case_dir/output.log" 2>&1; then
  fail 'assemble-app.sh accepted stubbed universal binary missing x86_64 Frameworks rpath'
fi
grep -Fq 'x86_64 slice' "$case_dir/output.log" || fail 'stubbed missing-slice diagnostic did not name x86_64'
[ -z "$(ls -A "$case_dir/out")" ] || fail 'failed stubbed universal assembly left artifacts on disk'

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

for failure in signing-fails nested-signing-fails verify-fails verify-nested-fails verify-extracted-fails \
  verify-nested-extracted-fails no-framework incomplete-framework rpath-delete-fails ditto-fails \
  extract-loses-feed extract-loses-symlink extract-loses-license notarization-fails rejected missing-status \
  malformed-status stapling-fails gatekeeper-fails; do
  new_case "$failure"
  case "$failure" in
    signing-fails) diagnostic='Fixture signing failed.' ;;
    nested-signing-fails) diagnostic='Fixture nested signing failed.' ;;
    rpath-delete-fails) diagnostic='Fixture rpath deletion failed.' ;;
    ditto-fails) diagnostic='Fixture ditto failed.' ;;
    extract-loses-feed) diagnostic='The archived app lacks the update feed URL.' ;;
    extract-loses-symlink) diagnostic='The archive lost the Sparkle.framework/Versions/Current symlink.' ;;
    extract-loses-license) diagnostic="The archived app lacks Sparkle's licence." ;;
    no-framework) diagnostic='Sparkle.framework is missing from the build products' ;;
    incomplete-framework) diagnostic='Sparkle.framework is incomplete: missing Sparkle.framework/Versions/B/XPCServices/Installer.xpc' ;;
    verify-fails|verify-nested-fails|verify-extracted-fails|verify-nested-extracted-fails)
      diagnostic='Fixture signature verification failed.' ;;
    notarization-fails) diagnostic='Notarytool submission failed (exit 42).' ;;
    rejected|missing-status|malformed-status) diagnostic='Notarization did not return an Accepted status.' ;;
    stapling-fails) diagnostic='Fixture stapling failed.' ;;
    gatekeeper-fails) diagnostic='Fixture Gatekeeper assessment failed.' ;;
  esac
  expect_failure "$diagnostic" 1.2.3 45
  assert_release_entries 0
  case "$failure" in
    verify-fails|verify-nested-fails)
      grep -Fq '<notarytool>' "$case_dir/trace" && fail 'submitted to notarization after failed verification'
      ;;
    verify-extracted-fails|verify-nested-extracted-fails)
      grep -Fq '<spctl>' "$case_dir/trace" && fail 'assessed with Gatekeeper after failed final verification'
      ;;
    nested-signing-fails)
      grep -Fq 'Installer.xpc>' "$case_dir/trace" || fail 'the first nested part was not signed before the failure'
      if grep -Eq '^<codesign>.*(<--identifier>|Autoupdate>)' "$case_dir/trace"; then
        fail 'signing went on after a nested part failed'
      fi
      ;;
    no-framework|incomplete-framework)
      grep -Fq '<codesign>' "$case_dir/trace" && fail 'signed a bundle with no complete framework'
      ;;
    rpath-delete-fails|ditto-fails)
      grep -Fq '<codesign>' "$case_dir/trace" && fail 'signed an app that failed to assemble'
      ;;
    extract-loses-*)
      grep -Fq '<spctl>' "$case_dir/trace" && fail 'assessed with Gatekeeper after the final archive check failed'
      grep -Fq '<stapler><validate><STAGE/extracted' "$case_dir/trace" && fail 'validated a staple on an archive that failed its check'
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
