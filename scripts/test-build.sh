#!/usr/bin/env bash
# Tests scripts/build.sh in a throwaway project with fake swift, security, codesign, ditto, mv and rm and a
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
# `codesign --verify --deep --strict PATH` (the only verify form the build uses) is logged apart from
# signing calls. FAKE_VERIFY_FAILS=1 makes it fail as a damaged copy would.
if [ "${1:-}" = --verify ]; then
  [ "$*" = "--verify --deep --strict ${!#}" ] || { echo "fake codesign: unexpected: $*" >&2; exit 2; }
  echo "codesign-verify target=${!#}" >> "$FAKE_DIR/calls.log"
  [ -z "${FAKE_VERIFY_FAILS:-}" ] || { echo "${!#}: a sealed resource is missing or invalid" >&2; exit 1; }
  [ -f "${!#}/Contents/Info.plist" ] || { echo "${!#}: code object is not signed at all" >&2; exit 1; }
  exit 0
fi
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

# ditto: SRC DST copy only. FAKE_DITTO_FAILS=1 makes a copy anywhere under ~/Applications die
# half way, as the real one did with "Operation not permitted", leaving a partial bundle behind.
cat > "$fakes/ditto" <<'STUB'
#!/bin/bash
echo "ditto $*" >> "$FAKE_DIR/calls.log"
[ $# -eq 2 ] || { echo "fake ditto: unexpected: $*" >&2; exit 2; }
if [ -n "${FAKE_DITTO_FAILS:-}" ] && [[ "$2" == "$HOME/Applications/"* ]]; then
  mkdir -p "$2/Contents/Frameworks"
  echo "ditto: $2/Contents/Info.plist: Operation not permitted" >&2
  exit 1
fi
cp -R "$1" "$2"
STUB

# mv and rm run the real tool and log the calls that touch the install siblings. FAKE_MV_FAILS=swap
# fails the move of the staged copy into place; FAKE_RM_FAILS=old fails removing the old bundle.
cat > "$fakes/mv" <<'STUB'
#!/bin/bash
echo "mv $*" >> "$FAKE_DIR/calls.log"
if [ "${FAKE_MV_FAILS:-}" = swap ] && [[ "$1" == *"/.Bellhop.app.install."*"/Bellhop.app" ]]; then
  echo "mv: rename $1 to $2: Operation not permitted" >&2
  exit 1
fi
exec /bin/mv "$@"
STUB
cat > "$fakes/rm" <<'STUB'
#!/bin/bash
case "$*" in *".Bellhop.app."*) echo "rm $*" >> "$FAKE_DIR/calls.log" ;; esac
if [ "${FAKE_RM_FAILS:-}" = old ] && [[ "$*" == *"/.Bellhop.app.old."* ]]; then
  echo "rm: $*: Operation not permitted" >&2
  exit 1
fi
exec /bin/rm "$@"
STUB
chmod +x "$fakes"/*

cat > "$proj/scripts/relaunch.sh" <<'STUB'
#!/bin/bash
echo "relaunch $*" >> "$FAKE_DIR/calls.log"
# FAKE_START_FAILS_FIRST=1: the first start fails, as when the new bundle will not open.
if [ "${1:-}" = start ] && [ -n "${FAKE_START_FAILS_FIRST:-}" ] && [ "$(grep -c '^relaunch start' "$FAKE_DIR/calls.log")" -eq 1 ]; then
  echo "fake relaunch: start failed" >&2
  exit 1
fi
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
unset FAKE_IDENTITY FAKE_CODESIGN_FAILS FAKE_LAUNCH_FAILS FAKE_VERIFY_FAILS FAKE_DITTO_FAILS FAKE_MV_FAILS FAKE_RM_FAILS FAKE_START_FAILS_FIRST SEED_OLD SEED_LOCK SEED_STALE_STAGE

# A live process and a finished one, for the install lock's owner.
sleep 600 & holder_pid=$!
trap 'kill "$holder_pid" 2>/dev/null || true; rm -rf "$dir"' EXIT
sleep 0 & dead_pid=$!
wait "$dead_pid"

fail=0
out=""
code=0

APPS="$dir/home/Applications"
LOCK="$APPS/.bellhop-install.lock"
# build ARGS... : fresh state, runs the copied build.sh in the throwaway project with fakes first on PATH.
# SEED_OLD=1 first installs a previous app marked "old"; SEED_LOCK=live|stale leaves an install lock held
# by a running or a finished process; SEED_STALE_STAGE=1 leaves a staging directory from a killed run.
build() {
  rm -rf "$dir/calls.log" "$proj/build" "$APPS" "$dir"/signed-with-*.entitlements
  : > "$dir/calls.log"
  if [ -n "${SEED_OLD:-}" ]; then
    mkdir -p "$APPS/Bellhop.app/Contents"
    echo old > "$APPS/Bellhop.app/Contents/Info.plist"
  fi
  if [ -n "${SEED_LOCK:-}" ]; then
    mkdir -p "$LOCK"
    if [ "$SEED_LOCK" = live ]; then echo "$holder_pid" > "$LOCK/pid"; else echo "$dead_pid" > "$LOCK/pid"; fi
  fi
  [ -z "${SEED_STALE_STAGE:-}" ] || mkdir -p "$APPS/.Bellhop.app.install.KILLED/Bellhop.app"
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

# install, first install with nothing to replace: stage, verify, stop, move into place, start.
STAGE_RE="$APPS/.Bellhop.app.install."
FAKE_IDENTITY=1 build install
check "install succeeds" test "$code" -eq 0
check "install copies into the home Applications folder" test -x "$APPS/Bellhop.app/Contents/MacOS/bellhop-hook"
check "install copies the built bundle into a staging sibling" calls_have "ditto build/Bellhop.app $STAGE_RE"
check "install verifies the staged copy" calls_have "codesign-verify target=$STAGE_RE"
check "install never copies straight to the destination" calls_lack "ditto build/Bellhop.app $APPS/Bellhop.app"
check "install starts the installed app" calls_have "relaunch start $APPS/Bellhop.app"
check "install reports success" has "Installed and launched $APPS/Bellhop.app"
check "install signs before it stops the running app" ordered 'id=dev.bellhop.app' 'relaunch stop'
check "a first install moves nothing aside" calls_lack "mv $APPS/Bellhop.app"
check "a first install leaves no install siblings" test -z "$(ls -A "$APPS" | grep -F .Bellhop.app. || true)"
check "install releases its lock" test ! -e "$LOCK"

# Replacing an existing app, the order is: stage, verify, stop, move the old aside, move the new in,
# start, remove the old copy. The old bundle is gone and the new one is in place.
SEED_OLD=1 FAKE_IDENTITY=1 build install
check "a replacing install succeeds" test "$code" -eq 0
check "the new bundle is in place" test -x "$APPS/Bellhop.app/Contents/MacOS/bellhop-hook"
check "the old bundle is gone" test ! -e "$APPS/Bellhop.app/Contents/Info.plist" -o "$(cat "$APPS/Bellhop.app/Contents/Info.plist")" != old
check "stage comes before verify" ordered "ditto build/Bellhop.app $STAGE_RE" "codesign-verify target=$STAGE_RE"
check "verify comes before the stop" ordered "codesign-verify target=$STAGE_RE" 'relaunch stop'
check "the stop comes before the old bundle is moved aside" ordered 'relaunch stop' "mv $APPS/Bellhop.app $APPS/.Bellhop.app.old."
check "the old bundle is moved aside before the new one is moved in" ordered "mv $APPS/Bellhop.app $APPS/.Bellhop.app.old." "/Bellhop.app $APPS/Bellhop.app"
check "the new bundle is moved in before the start" ordered "/Bellhop.app $APPS/Bellhop.app" "relaunch start $APPS/Bellhop.app"
check "the start comes before the old copy is removed" ordered "relaunch start $APPS/Bellhop.app" "rm -rf $APPS/.Bellhop.app.old."
check "the app is started exactly once" test "$(grep -c '^relaunch start' "$dir/calls.log")" -eq 1
check "no install siblings are left after success" test -z "$(ls -A "$APPS" | grep -F .Bellhop.app. || true)"
check "the lock is released after success" test ! -e "$LOCK"
check "no launch-check dir is left in TMPDIR after an install" test -z "$(ls -A "$dir/tmp")"

# A failed ditto (the incident): the running app is never stopped, the destination keeps the old
# app, the staging copy is removed, and the build fails with ditto's own error shown.
old_kept() { [ "$(cat "$APPS/Bellhop.app/Contents/Info.plist")" = old ]; }
no_siblings() { [ -z "$(ls -A "$APPS" | grep -F .Bellhop.app. || true)" ]; }
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_DITTO_FAILS=1 build install
check "a failing ditto fails the install" test "$code" -ne 0
check "a failing ditto shows ditto's error" has "Operation not permitted"
check "a failing ditto says the running app was not touched" has "the running app was not touched"
check "a failing ditto never stops the running app" calls_lack "relaunch"
check "a failing ditto never moves anything" calls_lack "mv $APPS"
check "a failing ditto leaves the old app in place" old_kept
check "a failing ditto removes the staging directory" no_siblings
check "a failing ditto releases the lock" test ! -e "$LOCK"
check "a failing ditto is not reported as installed" lacks "Installed and launched"
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_DITTO_FAILS=1 build install
check "a failing ditto never reaches verification" calls_lack "codesign-verify"

# A copy that fails verification is treated the same way.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_VERIFY_FAILS=1 build install
check "a failing verification fails the install" test "$code" -ne 0
check "a failing verification shows codesign's error" has "a sealed resource is missing or invalid"
check "a failing verification never stops the running app" calls_lack "relaunch"
check "a failing verification never moves anything" calls_lack "mv $APPS"
check "a failing verification leaves the old app in place" old_kept
check "a failing verification removes the staging directory" no_siblings
check "a failing verification releases the lock" test ! -e "$LOCK"
check "a failing verification is not reported as installed" lacks "Installed and launched"

# The swap fails after the app was stopped: the old bundle is put back and started again.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_MV_FAILS=swap build install
check "a failing swap fails the install" test "$code" -ne 0
check "a failing swap shows the mv error" has "Operation not permitted"
check "a failing swap stopped the app first" calls_have "relaunch stop"
check "the old bundle is restored after a failing swap" old_kept
check "the restored app is started" calls_have "relaunch start $APPS/Bellhop.app"
check "the restore starts after the stop" ordered 'relaunch stop' "relaunch start $APPS/Bellhop.app"
check "a failing swap says it is restoring" has "restoring the previous app"
check "a failing swap leaves no install siblings" no_siblings
check "a failing swap releases the lock" test ! -e "$LOCK"
check "a failing swap is not reported as installed" lacks "Installed and launched"

# The new app will not start: it is moved out, the old bundle comes back and starts.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 build install
check "a failing start fails the install" test "$code" -ne 0
check "a failing start restores the old bundle" old_kept
check "a failing start starts the app a second time" test "$(grep -c '^relaunch start' "$dir/calls.log")" -eq 2
check "a failing start leaves no install siblings" no_siblings
# With nothing to restore (a first install), the failed copy is removed rather than left half-working.
FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 build install
check "a failing first install fails" test "$code" -ne 0
check "a failing first install leaves no app behind" test ! -e "$APPS/Bellhop.app"
check "a failing first install leaves no install siblings" no_siblings

# The old copy cannot be removed after a good install: the install still succeeds, loudly.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_RM_FAILS=old build install
check "a stuck old-copy removal does not fail a working install" test "$code" -eq 0
check "a stuck old-copy removal is reported in full" has "Operation not permitted"
check "a stuck old-copy removal warns" has "could not remove the previous app"
check "the new bundle is still in place after that warning" test -x "$APPS/Bellhop.app/Contents/MacOS/bellhop-hook"

# One install at a time: a lock held by a running install stops the second one before it does anything.
SEED_OLD=1 SEED_LOCK=live FAKE_IDENTITY=1 build install
check "an install under a live lock fails" test "$code" -ne 0
check "the live lock is named in the error" has "another install is running"
check "an install under a live lock copies nothing" calls_lack "ditto build/Bellhop.app $APPS"
check "an install under a live lock stops nothing" calls_lack "relaunch"
check "an install under a live lock leaves the app alone" old_kept
check "an install under a live lock leaves the other install's lock" test -d "$LOCK"
# A lock left by a run that is gone is taken over.
SEED_OLD=1 SEED_LOCK=stale FAKE_IDENTITY=1 build install
check "an install under a stale lock succeeds" test "$code" -eq 0
check "a stale lock is reported" has "Removing the install lock left by a finished run"
check "the stale lock is released at the end" test ! -e "$LOCK"
# A staging directory left by a killed run is swept, not accumulated.
SEED_STALE_STAGE=1 FAKE_IDENTITY=1 build install
check "an install sweeps a killed run's staging directory" no_siblings
check "an install after a killed run succeeds" test "$code" -eq 0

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
