#!/usr/bin/env bash
# Tests scripts/build.sh in a throwaway project with fake swift, security, codesign and ditto and a
# fake relaunch. The real build, keychain, signing, install and app are never run or touched.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$PWD"

dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-build-tests.XXXXXXXX")"
trap 'rm -rf "$dir"' EXIT
dir="$(cd "$dir" && pwd -P)"
fakes="$dir/fakes"
proj="$dir/proj"
mkdir -p "$fakes" "$proj/scripts" "$proj/Resources/ThirdPartyLicenses" "$dir/bin" "$dir/home"
cp "$SRC/scripts/build.sh" "$SRC/scripts/assemble-app.sh" "$proj/scripts/"
cp "$SRC/Resources/Info.plist" "$SRC/Resources/Release.entitlements" "$proj/Resources/"
cp "$SRC/Resources/ThirdPartyLicenses/Sparkle.txt" "$proj/Resources/ThirdPartyLicenses/"
# A Sparkle.framework with the real layout SwiftPM leaves in the bin directory: the parts the build
# signs, and the Versions/Current symlink the signature seals.
sparkle="$dir/bin/Sparkle.framework/Versions/B"
mkdir -p "$sparkle/XPCServices/Installer.xpc" "$sparkle/XPCServices/Downloader.xpc" "$sparkle/Updater.app"
: > "$sparkle/Sparkle"
: > "$sparkle/Autoupdate"
ln -s B "$dir/bin/Sparkle.framework/Versions/Current"
# The fake app binary logs how it was run, including the --snapshot directory it was given, which
# must exist while it runs. FAKE_LAUNCH_FAILS=1 makes it die as dyld does when
# library validation rejects a framework.
cat > "$dir/bin/Bellhop" <<'STUB'
#!/bin/bash
echo "launch $*" >> "$FAKE_DIR/calls.log"
[ "${1:-}" = --snapshot ] && [ $# -eq 2 ] && [ -d "$2" ] || { echo "fake Bellhop: unexpected: $*" >&2; exit 2; }
if [ -n "${FAKE_LAUNCH_FAILS:-}" ]; then
  echo "dyld: Library not loaded: @rpath/Sparkle.framework/Versions/B/Sparkle (different Team IDs)" >&2
  exit 134
fi
STUB
: > "$dir/bin/bellhop-hook"
chmod +x "$dir/bin/Bellhop" "$dir/bin/bellhop-hook"

# swift: only `build -c release [--show-bin-path]` exists here.
cat > "$fakes/swift" <<'STUB'
#!/bin/bash
echo "swift $*" >> "$FAKE_DIR/calls.log"
[ "${1:-}" = build ] && [ "${2:-}" = -c ] && [ "${3:-}" = release ] || { echo "fake swift: unexpected: $*" >&2; exit 2; }
[ "${4:-}" = --show-bin-path ] && echo "$FAKE_DIR/bin"
exit 0
STUB

# xcrun: only `otool -l BINARY` (the real LC_RPATH listing format) and `install_name_tool -delete_rpath`.
cat > "$fakes/xcrun" <<'STUB'
#!/bin/bash
echo "xcrun $*" >> "$FAKE_DIR/calls.log"
case "${1:-}" in
  otool)
    [ "${2:-}" = -l ] && [ $# -eq 3 ] || { echo "fake xcrun: unexpected: $*" >&2; exit 2; }
    for rp in @executable_path/../Frameworks /Library/Developer/CommandLineTools/usr/lib/swift-5.5/macosx /usr/lib/swift; do
      printf 'Load command 1\n          cmd LC_RPATH\n      cmdsize 40\n         path %s (offset 12)\n' "$rp"
    done ;;
  install_name_tool)
    [ "${2:-}" = -delete_rpath ] && [ $# -eq 4 ] || { echo "fake xcrun: unexpected: $*" >&2; exit 2; } ;;
  *) echo "fake xcrun: unexpected tool: ${1:-}" >&2; exit 2 ;;
esac
STUB

# security: find-identity prints the real listing format, with the identity only if FAKE_IDENTITY is set.
cat > "$fakes/security" <<'STUB'
#!/bin/bash
case "${1:-}" in
  find-identity)
    echo "security $*" >> "$FAKE_DIR/calls.log"
    [ "${2:-}" = -v ] && [ "${3:-}" = -p ] && [ "${4:-}" = codesigning ] || { echo "fake security: unexpected: $*" >&2; exit 2; }
    if [ -n "${FAKE_IDENTITY:-}" ]; then
      echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Bellhop Local Signing"'
      echo '     1 valid identities found'
    else
      echo '     0 valid identities found'
    fi ;;
  unlock-keychain)
    # `unlock-keychain -p PASSWORD KEYCHAIN`; the password is never logged.
    [ "${2:-}" = -p ] && [ $# -eq 4 ] || { echo "fake security: unexpected: unlock-keychain args" >&2; exit 2; }
    echo "security unlock-keychain ${!#}" >> "$FAKE_DIR/calls.log"
    exit 0 ;;
  *) echo "fake security: unexpected subcommand: ${1:-}" >&2; exit 2 ;;
esac
STUB

# codesign: parses the real option syntax and logs one line per call. FAKE_CODESIGN_FAILS=hook|app
# makes the call for that identifier fail.
cat > "$fakes/codesign" <<'STUB'
#!/bin/bash
sign="" id="" opts="" ent="" keep="" target=""
while [ $# -gt 0 ]; do
  case "$1" in
    --force|-f) shift ;;
    --sign|-s) sign="$2"; shift 2 ;;
    --identifier|-i) id="$2"; shift 2 ;;
    --options|-o) opts="$2"; shift 2 ;;
    --entitlements) ent="$2"; shift 2 ;;
    --preserve-metadata=*) keep="${1#*=}"; shift ;;
    -*) echo "fake codesign: unknown option $1" >&2; exit 2 ;;
    *) target="$1"; shift ;;
  esac
done
[ -n "$sign" ] && [ -n "$target" ] || { echo "fake codesign: missing --sign or path" >&2; exit 2; }
[ -e "$target" ] || { echo "fake codesign: $target: No such file or directory" >&2; exit 1; }
if [ -n "$ent" ]; then
  grep -q 'com.apple.security.automation.apple-events' "$ent" 2>/dev/null ||
    { echo "fake codesign: bad entitlements $ent" >&2; exit 1; }
fi
[ -z "$ent" ] || cp "$ent" "$FAKE_DIR/signed-with-${id#dev.bellhop.}.entitlements"
echo "codesign sign=$sign id=$id options=$opts entitlements=$ent${keep:+ preserve=$keep} target=$target" >> "$FAKE_DIR/calls.log"
[ -z "${FAKE_CODESIGN_FAILS:-}" ] || [ "${FAKE_CODESIGN_FAILS}" != "${id#dev.bellhop.}" ] || { echo "fake codesign: signing failed" >&2; exit 1; }
STUB

# ditto: SRC DST copy only.
cat > "$fakes/ditto" <<'STUB'
#!/bin/bash
echo "ditto $*" >> "$FAKE_DIR/calls.log"
[ $# -eq 2 ] || { echo "fake ditto: unexpected: $*" >&2; exit 2; }
cp -R "$1" "$2"
STUB
chmod +x "$fakes"/*

cat > "$proj/scripts/relaunch.sh" <<'STUB'
#!/bin/bash
echo "relaunch $*" >> "$FAKE_DIR/calls.log"
STUB
chmod +x "$proj/scripts/relaunch.sh"

export FAKE_DIR="$dir"
# A temp HOME and keychain path keep the owner's ~/Applications and signing keychain out of reach.
export HOME="$dir/home"
# The launch check's snapshot directory must be created here (the build's TMPDIR) and removed
# again, so the tests can tell a leak from a clean-up.
mkdir -p "$dir/tmp"
export TMPDIR="$dir/tmp"
export BELLHOP_SIGN_KEYCHAIN="$dir/no-such.keychain-db"
unset FAKE_IDENTITY FAKE_CODESIGN_FAILS FAKE_LAUNCH_FAILS

fail=0
out=""
code=0

# build ARGS... : fresh state, runs the copied build.sh in the throwaway project with fakes first on PATH.
build() {
  rm -rf "$dir/calls.log" "$proj/build" "$dir/home/Applications" "$dir"/signed-with-*.entitlements
  : > "$dir/calls.log"
  code=0
  out="$(cd "$proj" && PATH="$fakes:$PATH" scripts/build.sh "$@" 2>&1)" || code=$?
}
check() { # NAME CONDITION...
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name (exit $code): $out"; fail=1; fi
}
# shellcheck disable=SC2329  # invoked through check
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
# shellcheck disable=SC2329
lacks() { ! has "$1"; }
calls_have() { grep -qF -- "$1" "$dir/calls.log"; }
# shellcheck disable=SC2329
calls_lack() { ! calls_have "$1"; }
codesigns() { grep -c '^codesign ' "$dir/calls.log" || true; }
# line_of PATTERN: the line number of the first call matching a fixed string, or 0.
line_of() { grep -nF -- "$1" "$dir/calls.log" | head -1 | cut -d: -f1 | grep . || echo 0; }
# line_of_exact LINE: the line number of the first call that is exactly LINE, or 0.
line_of_exact() { grep -nxF -- "$1" "$dir/calls.log" | head -1 | cut -d: -f1 | grep . || echo 0; }
# ordered FIRST SECOND: both calls happened, FIRST before SECOND.
# shellcheck disable=SC2329
ordered() {
  local a b
  a="$(line_of "$1")"; b="$(line_of "$2")"
  [ "$a" -gt 0 ] && [ "$b" -gt 0 ] && [ "$a" -lt "$b" ]
}

# With the stable identity: every signature carries the hardened runtime, and Sparkle's parts are
# signed with the app's identity first, inside out, as scripts/release.sh does. The app's dev
# entitlements, not the matching identity, are what let it load them.
SP="build/Bellhop.app/Contents/Frameworks/Sparkle.framework"
FAKE_IDENTITY=1 build
check "build with the identity succeeds" test "$code" -eq 0
check "build reports the identity" has "Signing with 'Bellhop Local Signing'"
check "five Sparkle parts, the hook and the app are signed" test "$(codesigns)" -eq 7
check "the framework is embedded in the app" test -d "$proj/build/Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B"
check "the toolchain rpaths are scrubbed from the app binary" calls_have "xcrun install_name_tool -delete_rpath /Library/Developer/CommandLineTools/usr/lib/swift-5.5/macosx"
check "the Swift runtime and Frameworks rpaths are kept" calls_lack "-delete_rpath /usr/lib/swift"
check "Installer.xpc is signed with the identity and the runtime" calls_have "codesign sign=Bellhop Local Signing id= options=runtime entitlements= target=$SP/Versions/B/XPCServices/Installer.xpc"
check "Downloader.xpc is signed with the identity and the runtime, keeping its entitlements" calls_have "codesign sign=Bellhop Local Signing id= options=runtime entitlements= preserve=entitlements target=$SP/Versions/B/XPCServices/Downloader.xpc"
check "only Downloader.xpc preserves metadata" test "$(grep -c ' preserve=' "$dir/calls.log")" -eq 1
check "Autoupdate is signed with the identity and the runtime" calls_have "codesign sign=Bellhop Local Signing id= options=runtime entitlements= target=$SP/Versions/B/Autoupdate"
check "Updater.app is signed with the identity and the runtime" calls_have "codesign sign=Bellhop Local Signing id= options=runtime entitlements= target=$SP/Versions/B/Updater.app"
FW_CALL="codesign sign=Bellhop Local Signing id= options=runtime entitlements= target=$SP"
check "the framework is signed with the identity and the runtime" test "$(line_of_exact "$FW_CALL")" -gt 0
check "no signature uses --deep" calls_lack "deep"
check "Installer.xpc is signed before Downloader.xpc" ordered "target=$SP/Versions/B/XPCServices/Installer.xpc" "target=$SP/Versions/B/XPCServices/Downloader.xpc"
check "the XPC services are signed before Autoupdate" ordered "target=$SP/Versions/B/XPCServices/Downloader.xpc" "target=$SP/Versions/B/Autoupdate"
check "Autoupdate is signed before Updater.app" ordered "target=$SP/Versions/B/Autoupdate" "target=$SP/Versions/B/Updater.app"
check "Updater.app is signed before the framework" test "$(line_of "target=$SP/Versions/B/Updater.app")" -lt "$(line_of_exact "$FW_CALL")"
check "Updater.app is signed before the hook" ordered "target=$SP/Versions/B/Updater.app" 'id=dev.bellhop.hook'
check "the framework is signed before the hook" test "$(line_of_exact "$FW_CALL")" -gt 0 -a "$(line_of_exact "$FW_CALL")" -lt "$(line_of 'id=dev.bellhop.hook')"
check "the framework is signed before the app" test "$(line_of_exact "$FW_CALL")" -lt "$(line_of 'id=dev.bellhop.app')"

check "hook is signed with the identity" calls_have "codesign sign=Bellhop Local Signing id=dev.bellhop.hook "
check "hook carries the hardened runtime" calls_have "id=dev.bellhop.hook options=runtime "
check "hook is signed without entitlements" calls_have "id=dev.bellhop.hook options=runtime entitlements= target=build/Bellhop.app/Contents/MacOS/bellhop-hook"
check "app is signed with the identity" calls_have "codesign sign=Bellhop Local Signing id=dev.bellhop.app "
check "app carries the hardened runtime" calls_have "id=dev.bellhop.app options=runtime "
check "app carries the dev entitlements" calls_have "id=dev.bellhop.app options=runtime entitlements=build/Bellhop.dev.entitlements target=build/Bellhop.app"
APP_ENT="$dir/signed-with-app.entitlements"
ent_bool() { plutil -extract "$1" raw -expect bool "$APP_ENT" 2>/dev/null; }
check "the app entitlements keep Apple Events" test "$(ent_bool 'com\.apple\.security\.automation\.apple-events')" = true
check "the app entitlements disable library validation" test "$(ent_bool 'com\.apple\.security\.cs\.disable-library-validation')" = true
check "the app entitlements hold exactly those two keys" test "$(plutil -convert json -o - "$APP_ENT" | python3 -c 'import json,sys; print(",".join(sorted(json.load(sys.stdin))))')" = "com.apple.security.automation.apple-events,com.apple.security.cs.disable-library-validation"
check "only the app is signed with entitlements" test "$(grep -c ' entitlements=[^ ]' "$dir/calls.log")" -eq 1
check "the source release entitlements are untouched" test "$(plutil -convert json -o - "$SRC/Resources/Release.entitlements")" = '{"com.apple.security.automation.apple-events":true}'
check "the source release entitlements do not disable library validation" test "$(grep -c disable-library-validation "$SRC/Resources/Release.entitlements")" -eq 0
check "the hook is signed before the app" ordered 'id=dev.bellhop.hook' 'id=dev.bellhop.app'
check "the app is assembled before signing" test -x "$proj/build/Bellhop.app/Contents/MacOS/bellhop-hook"
check "a plain build does not relaunch" calls_lack "relaunch"
check "a plain build does not install" test ! -e "$dir/home/Applications"
check "a plain build does not sign without the runtime" calls_lack "options= "

# Without the identity: ad hoc, with the same hardened-runtime flags.
build
check "build without the identity succeeds" test "$code" -eq 0
check "build says it is signing ad hoc" has "Signing ad-hoc"
check "no identity name is used" calls_lack "Bellhop Local Signing"
check "hook is signed ad hoc" calls_have "codesign sign=- id=dev.bellhop.hook options=runtime entitlements= target=build/Bellhop.app/Contents/MacOS/bellhop-hook"
check "app is signed ad hoc with the runtime and the dev entitlements" calls_have "codesign sign=- id=dev.bellhop.app options=runtime entitlements=build/Bellhop.dev.entitlements target=build/Bellhop.app"
check "the ad hoc app disables library validation" test "$(ent_bool 'com\.apple\.security\.cs\.disable-library-validation')" = true
check "ad hoc signs the hook before the app" ordered 'id=dev.bellhop.hook' 'id=dev.bellhop.app'
check "ad hoc signs Sparkle's parts ad hoc too" calls_have "codesign sign=- id= options=runtime entitlements= target=$SP/Versions/B/Autoupdate"
check "ad hoc build signs five Sparkle parts, the hook and the app" test "$(codesigns)" -eq 7

# The launch check runs only for install: the signed bundle's own binary as --snapshot into a temp
# dir under TMPDIR, after every signature and before the running app is stopped. A plain build never
# launches. A bundle that dyld rejects fails the install before anything is stopped or replaced.
# launched_dir: the --snapshot directory the fake app was given, or nothing.
launched_dir() { sed -n 's/^launch --snapshot //p' "$dir/calls.log" | head -1; }
FAKE_IDENTITY=1 build
check "a plain build succeeds" test "$code" -eq 0
check "a plain build does not launch the app" calls_lack "launch "
check "a plain build creates no launch-check dir" test -z "$(ls -A "$dir/tmp")"
FAKE_IDENTITY=1 FAKE_LAUNCH_FAILS=1 build
check "a plain build is not failed by a launch it never makes" test "$code" -eq 0
FAKE_IDENTITY=1 build install
check "install succeeds with a passing launch check" test "$code" -eq 0
check "install runs the built binary in snapshot mode" calls_have "launch --snapshot "
check "the launch check runs once" test "$(grep -c '^launch ' "$dir/calls.log")" -eq 1
check "the launch check runs after the app is signed" ordered 'id=dev.bellhop.app' 'launch --snapshot'
check "the launch check runs before the running app is stopped" ordered 'launch --snapshot' 'relaunch stop'
check "the launch check runs before the bundle is copied" ordered 'launch --snapshot' 'ditto build/Bellhop.app'
check "the launch check renders into a dir under the build's TMPDIR" test "$(dirname "$(launched_dir)")" = "$dir/tmp"
check "the launch check dir is removed after the build" test -n "$(launched_dir)" -a ! -e "$(launched_dir)"
check "no launch-check dir is left in TMPDIR" test -z "$(ls -A "$dir/tmp")"
FAKE_IDENTITY=1 FAKE_LAUNCH_FAILS=1 build install
check "a failing launch fails the install" test "$code" -ne 0
check "a failing launch shows the loader error" has "different Team IDs"
check "a failing launch says the bundle does not launch" has "does not launch"
check "a failing launch is not reported as built" lacks "Built "
check "a failing launch does not stop the running app" calls_lack "relaunch"
check "a failing launch does not copy the bundle" calls_lack "ditto build/Bellhop.app"
check "a failing launch does not install" test ! -e "$dir/home/Applications"
check "a failing launch still signed everything first" test "$(codesigns)" -eq 7
check "a failing launch removes its dir" test -n "$(launched_dir)" -a ! -e "$(launched_dir)"
check "a failing launch leaves nothing in TMPDIR" test -z "$(ls -A "$dir/tmp")"

# A failing codesign fails the build, and nothing is reported as built or installed.
FAKE_IDENTITY=1 FAKE_CODESIGN_FAILS=app build install
check "a failing app signature fails the build" test "$code" -ne 0
check "a failing app signature is not reported as built" lacks "Built "
check "a failing app signature does not relaunch" calls_lack "relaunch"
check "a failing app signature does not install" test ! -e "$dir/home/Applications"
check "a failing app signature skips the launch check" calls_lack "launch "
FAKE_CODESIGN_FAILS=hook build
check "a failing hook signature fails the build" test "$code" -ne 0
check "a failing hook signature stops before the app is signed" test "$(codesigns)" -eq 6
check "a failing hook signature is not reported as built" lacks "Built "

# install: stops the app, copies the signed bundle into the temp home, starts it.
FAKE_IDENTITY=1 build install
check "install succeeds" test "$code" -eq 0
check "install copies into the home Applications folder" test -x "$dir/home/Applications/Bellhop.app/Contents/MacOS/bellhop-hook"
check "install stops the running app" calls_have "relaunch stop"
check "install copies the built bundle" calls_have "ditto build/Bellhop.app $dir/home/Applications/Bellhop.app"
check "install stops before it copies" ordered 'relaunch stop' 'ditto build/Bellhop.app'
check "install copies before it starts" ordered 'ditto build/Bellhop.app' 'relaunch start'
check "install starts the copied app" calls_have "relaunch start $dir/home/Applications/Bellhop.app"
check "install signs before it stops the running app" ordered 'id=dev.bellhop.app' 'relaunch stop'

# The signing keychain is unlocked only when its file exists, and only that keychain.
: > "$dir/present.keychain-db"
BELLHOP_SIGN_KEYCHAIN="$dir/present.keychain-db" FAKE_IDENTITY=1 build
check "a present keychain file is unlocked" calls_have "security unlock-keychain $dir/present.keychain-db"
check "unlocking comes before the identity lookup" ordered 'security unlock-keychain' 'security find-identity'
check "a present keychain does not stop the build" test "$code" -eq 0
FAKE_IDENTITY=1 build
check "an absent keychain file is not unlocked" calls_lack "unlock-keychain"
check "an absent keychain file still builds" test "$code" -eq 0

[ "$fail" -eq 0 ] && echo "build tests passed"
exit "$fail"
