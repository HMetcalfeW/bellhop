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
# Whether the install lock was held while the build ran.
[ ! -d "$HOME/Applications/.bellhop-install.lock" ] || echo held >> "$FAKE_DIR/lock-at-swift.log"
[ "${1:-}" = build ] && [ "${2:-}" = -c ] && [ "${3:-}" = release ] || { echo "fake swift: unexpected: $*" >&2; exit 2; }
[ "${4:-}" = --show-bin-path ] && echo "$FAKE_DIR/bin"
exit 0
STUB

# xcrun: `lipo -archs BINARY`, `otool -l BINARY` (the real LC_RPATH listing format) and `install_name_tool -delete_rpath`.
cat > "$fakes/xcrun" <<'STUB'
#!/bin/bash
echo "xcrun $*" >> "$FAKE_DIR/calls.log"
case "${1:-}" in
  lipo)
    [ "${2:-}" = -archs ] && [ $# -eq 3 ] && [ -f "$3" ] || { echo "fake xcrun: unexpected: $*" >&2; exit 2; }
    echo "arm64" ;;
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
# signing calls. FAKE_VERIFY_FAILS=1 makes it fail as a damaged copy would. It never looks at the
# bundle, so the build's own Info.plist check is what the missing-plist test exercises.
if [ "${1:-}" = --verify ]; then
  [ "$*" = "--verify --deep --strict ${!#}" ] || { echo "fake codesign: unexpected: $*" >&2; exit 2; }
  echo "codesign-verify target=${!#}" >> "$FAKE_DIR/calls.log"
  [ -z "${FAKE_VERIFY_FAILS:-}" ] || { echo "${!#}: a sealed resource is missing or invalid" >&2; exit 1; }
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

# ditto: SRC DST copy only. FAKE_DITTO_FAILS=1 makes a copy anywhere under ~/Applications die half
# way with "Operation not permitted", leaving a partial bundle behind. FAKE_DITTO_DROPS_PLIST=1 makes
# it exit 0 but leave out Contents/Info.plist, a silent partial copy.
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
[ -z "${FAKE_DITTO_DROPS_PLIST:-}" ] || [[ "$2" != "$HOME/Applications/"* ]] || rm -f "$2/Contents/Info.plist"
exit 0
STUB

# mv and rm run the real tool and log the calls that touch the install siblings. FAKE_MV_FAILS is a
# comma list: swap fails moving the staged copy into place, aside fails moving the installed app
# out of the way of the previous one, restore fails moving the previous app back. FAKE_RM_FAILS=old
# fails removing the old bundle; dest removes part of the installed app and then fails.
cat > "$fakes/mv" <<'STUB'
#!/bin/bash
echo "mv $*" >> "$FAKE_DIR/calls.log"
# FAKE_LOCK_RACE=lost|swapped|fresh: another install gets to the stale install lock around the
# takeover. lost: the rename fails because the other run renamed it first. swapped: the rename works
# but the lock now holds the pid FAKE_LOCK_PID. fresh: the rename works but the lock is brand new.
if [ -n "${FAKE_LOCK_RACE:-}" ] && [ "$1" = "$HOME/Applications/.bellhop-install.lock" ] && [[ "$2" == *".bellhop-install.lock.stale."* ]]; then
  if [ "$FAKE_LOCK_RACE" = lost ]; then
    echo "mv: rename $1 to $2: No such file or directory" >&2
    exit 1
  fi
  /bin/mv "$@" || exit 1
  if [ "$FAKE_LOCK_RACE" = swapped ]; then echo "$FAKE_LOCK_PID" > "$2/pid"; else touch "$2"; fi
  exit 0
fi
fails=",${FAKE_MV_FAILS:-},"
if { [[ "$fails" == *,swap,* ]] && [[ "$1" == *"/.Bellhop.app.install."*"/Bellhop.app" ]]; } ||
   { [[ "$fails" == *,aside,* ]] && [ "$1" = "$HOME/Applications/Bellhop.app" ] && [[ "$2" == */failed.app ]]; } ||
   { [[ "$fails" == *,restore,* ]] && [[ "$1" == *"/.Bellhop.app.old."*"/Bellhop.app" ]]; }; then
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
if [ "${FAKE_RM_FAILS:-}" = dest ] && [ "$*" = "-rf $HOME/Applications/Bellhop.app" ]; then
  /bin/rm -rf "$HOME/Applications/Bellhop.app/Contents/MacOS"
  echo "rm: $HOME/Applications/Bellhop.app/Contents/Info.plist: Operation not permitted" >&2
  exit 1
fi
exec /bin/rm "$@"
STUB
chmod +x "$fakes"/*

cat > "$proj/scripts/relaunch.sh" <<'STUB'
#!/bin/bash
echo "relaunch $*" >> "$FAKE_DIR/calls.log"
# At a stop: the pid in the install lock beside the pid of the build that called this (its parent).
[ "${1:-}" != stop ] || echo "lock=$(cat "$HOME/Applications/.bellhop-install.lock/pid" 2>/dev/null || echo none) build=$PPID" >> "$FAKE_DIR/lock-at-stop.log"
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
unset FAKE_IDENTITY FAKE_CODESIGN_FAILS FAKE_LAUNCH_FAILS FAKE_VERIFY_FAILS FAKE_DITTO_FAILS FAKE_MV_FAILS FAKE_RM_FAILS FAKE_START_FAILS_FIRST FAKE_DITTO_DROPS_PLIST FAKE_LOCK_RACE FAKE_LOCK_PID SEED_OLD SEED_LOCK SEED_STALE_STAGE SEED_KEPT_OLD

# Owners for the install lock: a running build.sh, a running process that is not a build (as a pid
# the system reused would be), and a finished one. The loop ends when the test kills it.
mkdir -p "$dir/holder/scripts"
printf '#!/bin/bash\nwhile :; do sleep 1; done\n' > "$dir/holder/scripts/build.sh"
bash "$dir/holder/scripts/build.sh" & holder_pid=$!
sleep 600 & other_pid=$!
disown "$holder_pid" "$other_pid"
trap 'kill "$holder_pid" "$other_pid" 2>/dev/null || true; rm -rf "$dir"' EXIT
sleep 0 & dead_pid=$!
wait "$dead_pid"

fail=0
out=""
code=0

APPS="$dir/home/Applications"
LOCK="$APPS/.bellhop-install.lock"
# build ARGS... : fresh state, runs the copied build.sh in the throwaway project with fakes first on PATH.
# SEED_OLD=1 first installs a previous app marked "old"; SEED_LOCK=live|stale leaves an install lock held
# by a running build (live), a running non-build (reused), a finished process (stale), or by nobody
# (nopid-old, nopid-fresh by directory age); SEED_KEPT_OLD=1 leaves a previous app kept by a failed
# install; SEED_STALE_STAGE=1 leaves a staging directory from a killed run.
build() {
  rm -rf "$dir/calls.log" "$proj/build" "$APPS" "$dir"/signed-with-*.entitlements "$dir"/lock-at-*.log
  : > "$dir/calls.log"
  if [ -n "${SEED_OLD:-}" ]; then
    mkdir -p "$APPS/Bellhop.app/Contents"
    echo old > "$APPS/Bellhop.app/Contents/Info.plist"
  fi
  if [ -n "${SEED_LOCK:-}" ]; then
    mkdir -p "$LOCK"
    case "$SEED_LOCK" in
      live) echo "$holder_pid" > "$LOCK/pid" ;;
      reused) echo "$other_pid" > "$LOCK/pid" ;;
      stale) echo "$dead_pid" > "$LOCK/pid" ;;
      nopid-old) touch -t 200001010000 "$LOCK" ;;
      nopid-fresh) ;;
    esac
  fi
  [ -z "${SEED_KEPT_OLD:-}" ] || { mkdir -p "$APPS/.Bellhop.app.old.KEPT/Bellhop.app"; echo old > "$APPS/.Bellhop.app.old.KEPT/Bellhop.app/marker"; }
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
check "a failing launch does not install" test ! -e "$dir/home/Applications/Bellhop.app"
check "a failing launch still signed everything first" test "$(codesigns)" -eq 7
check "a failing launch removes its dir" test -n "$(launched_dir)" -a ! -e "$(launched_dir)"
check "a failing launch leaves nothing in TMPDIR" test -z "$(ls -A "$dir/tmp")"
check "a failing launch releases the install lock" test ! -e "$LOCK"

# A failing codesign fails the build, and nothing is reported as built or installed.
FAKE_IDENTITY=1 FAKE_CODESIGN_FAILS=app build install
check "a failing app signature fails the build" test "$code" -ne 0
check "a failing app signature is not reported as built" lacks "Built "
check "a failing app signature does not relaunch" calls_lack "relaunch"
check "a failing app signature does not install" test ! -e "$dir/home/Applications/Bellhop.app"
check "a failing app signature skips the launch check" calls_lack "launch "
check "a failing app signature releases the install lock" test ! -e "$LOCK"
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
check "a first install leaves no install siblings" test -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.Bellhop.app.*')"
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
check "no install siblings are left after success" test -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.Bellhop.app.*')"
check "the lock is released after success" test ! -e "$LOCK"
check "no launch-check dir is left in TMPDIR after an install" test -z "$(ls -A "$dir/tmp")"

# A ditto that dies half way with a permission error: the running app is never stopped, the destination keeps the old
# app, the staging copy is removed, and the build fails with ditto's own error shown.
relaunch_seq() { grep '^relaunch ' "$dir/calls.log" | sed 's/^relaunch //' | tr '\n' '|'; }
old_kept() { [ "$(cat "$APPS/Bellhop.app/Contents/Info.plist")" = old ]; }
no_siblings() { [ -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.Bellhop.app.*')" ]; }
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
check "the restore after a failing swap stops, then starts" test "$(relaunch_seq)" = "stop|stop|start $APPS/Bellhop.app|"
check "a failing swap says it is restoring" has "restoring the previous app"
check "a failing swap leaves no install siblings" no_siblings
check "a failing swap releases the lock" test ! -e "$LOCK"
check "a failing swap is not reported as installed" lacks "Installed and launched"

# The new app will not start: it is moved out, the old bundle comes back and starts.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 build install
check "a failing start fails the install" test "$code" -ne 0
check "a failing start restores the old bundle" old_kept
check "a failing start starts the app a second time" test "$(grep -c '^relaunch start' "$dir/calls.log")" -eq 2
check "the restore stops the half-started copy, then starts the old app" test "$(relaunch_seq)" = "stop|start $APPS/Bellhop.app|stop|start $APPS/Bellhop.app|"
check "a failing start leaves no install siblings" no_siblings
# With nothing to restore (a first install), the failed copy is removed rather than left half-working.
FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 build install
check "a failing first install fails" test "$code" -ne 0
check "a failing first install leaves no app behind" test ! -e "$APPS/Bellhop.app"
check "a failing first install leaves no install siblings" no_siblings

# The previous app cannot be moved back: it stays under its own name, the error says where, nothing
# deletes it, and no second start is attempted.
kept_old() { [ "$(cat "$APPS"/.Bellhop.app.old.*/Bellhop.app/Contents/Info.plist 2>/dev/null)" = old ]; }
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 FAKE_MV_FAILS=restore build install
check "a failing restore fails the install" test "$code" -ne 0
check "a failing restore keeps the previous app under .Bellhop.app.old.*" kept_old
check "a failing restore names where the previous app is kept" has "it is kept at $APPS/.Bellhop.app.old."
check "a failing restore never deletes the kept app" calls_lack "rm -rf $APPS/.Bellhop.app.old."
check "a failing restore starts nothing a second time" test "$(grep -c '^relaunch start' "$dir/calls.log")" -eq 1
check "a failing restore releases the lock" test ! -e "$LOCK"

# The failed copy cannot be cleared from the destination (the move aside fails and the removal only
# half works): the previous app is not moved into it, so it is not nested in the broken bundle.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_START_FAILS_FIRST=1 FAKE_MV_FAILS=aside FAKE_RM_FAILS=dest build install
check "an uncleared destination fails the install" test "$code" -ne 0
check "an uncleared destination keeps the previous app" kept_old
check "an uncleared destination says where the previous app is" has "it is kept at $APPS/.Bellhop.app.old."
check "the previous app is not nested in the broken bundle" test ! -e "$APPS/Bellhop.app/Bellhop.app"
check "the broken bundle is not started as if restored" test "$(grep -c '^relaunch start' "$dir/calls.log")" -eq 1
check "an uncleared destination never deletes the kept app" calls_lack "rm -rf $APPS/.Bellhop.app.old."

# The lock is held through the stop, by the build that stopped the app.
FAKE_IDENTITY=1 build install
check "the lock holds the build's pid while the app is stopped" test -s "$dir/lock-at-stop.log" -a "$(sed -n 's/^lock=\([0-9]*\) build=.*/\1/p' "$dir/lock-at-stop.log")" = "$(sed -n 's/^.* build=//p' "$dir/lock-at-stop.log")"
check "the lock was held through the whole build" test "$(grep -c held "$dir/lock-at-swift.log")" -eq 2
FAKE_IDENTITY=1 build
check "a plain build takes no lock" test ! -e "$dir/lock-at-swift.log"

# A copy that exits cleanly but lacks Info.plist is refused by the build's own check.
SEED_OLD=1 FAKE_IDENTITY=1 FAKE_DITTO_DROPS_PLIST=1 build install
check "a copy without Info.plist fails the install" test "$code" -ne 0
check "a copy without Info.plist is named" has "has no Info.plist"
check "a copy without Info.plist never stops the running app" calls_lack "relaunch"
check "a copy without Info.plist leaves the old app in place" old_kept
check "a copy without Info.plist leaves no install siblings" no_siblings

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
check "an install under a live lock does not even build" calls_lack "swift "
check "an install under a live lock copies nothing" calls_lack "ditto build/Bellhop.app $APPS"
check "an install under a live lock stops nothing" calls_lack "relaunch"
check "an install under a live lock leaves the app alone" old_kept
check "an install under a live lock leaves the other install's lock" test -d "$LOCK"
# A lock left by a run that is gone is taken over.
SEED_OLD=1 SEED_LOCK=stale FAKE_IDENTITY=1 build install
check "an install under a stale lock succeeds" test "$code" -eq 0
check "a stale lock is reported" has "Removing the install lock left by a finished run"
check "the stale lock is released at the end" test ! -e "$LOCK"
# A lock whose pid the system reused for something that is not a build is stale.
SEED_OLD=1 SEED_LOCK=reused FAKE_IDENTITY=1 build install
check "a lock held by a reused pid is taken over" test "$code" -eq 0
check "a lock held by a reused pid is reported" has "Removing the install lock left by a finished run"
check "a taken-over lock leaves no stale lock sibling" test -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.bellhop-install.lock*')"
# Another install gets to the stale lock first. Losing the rename: refuse, delete nothing.
SEED_OLD=1 SEED_LOCK=stale FAKE_LOCK_RACE=lost FAKE_IDENTITY=1 build install
check "losing the stale-lock rename fails the install" test "$code" -ne 0
check "losing the stale-lock rename says another install won" has "took over the stale lock first"
check "losing the stale-lock rename leaves the lock alone" test "$(cat "$LOCK/pid")" = "$dead_pid"
check "losing the stale-lock rename builds nothing" calls_lack "swift "
check "losing the stale-lock rename leaves the app alone" old_kept
# A live run's pid turns up in the lock that was moved: it is handed back and this run refuses.
SEED_OLD=1 SEED_LOCK=stale FAKE_LOCK_RACE=swapped FAKE_LOCK_PID="$holder_pid" FAKE_IDENTITY=1 build install
check "a swapped lock fails the install" test "$code" -ne 0
check "a swapped lock says another install won" has "took over the stale lock first"
check "a swapped lock is handed back with its owner's pid" test "$(cat "$LOCK/pid")" = "$holder_pid"
check "a swapped lock leaves no stale-lock sibling" test -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.bellhop-install.lock.*')"
check "a swapped lock builds nothing" calls_lack "swift "
check "a swapped lock leaves the app alone" old_kept
# A pidless lock that is brand new by the time it is moved is handed back too.
SEED_OLD=1 SEED_LOCK=nopid-old FAKE_LOCK_RACE=fresh FAKE_IDENTITY=1 build install
check "a pidless lock found fresh after the rename fails the install" test "$code" -ne 0
check "a pidless lock found fresh after the rename is handed back" test -d "$LOCK"
check "a pidless lock found fresh leaves no stale-lock sibling" test -z "$(find "$APPS" -mindepth 1 -maxdepth 1 -name '*.bellhop-install.lock.*')"
check "a pidless lock found fresh builds nothing" calls_lack "swift "
# A lock with no pid is stale only once its directory is old enough.
SEED_OLD=1 SEED_LOCK=nopid-old FAKE_IDENTITY=1 build install
check "an old lock without a pid is taken over" test "$code" -eq 0
SEED_OLD=1 SEED_LOCK=nopid-fresh FAKE_IDENTITY=1 build install
check "a fresh lock without a pid is respected" test "$code" -ne 0
check "a fresh lock without a pid is named" has "another install is running"
check "a fresh lock without a pid is left in place" test -d "$LOCK"
# A kept previous app from an earlier failed install is reported, never deleted.
SEED_OLD=1 SEED_KEPT_OLD=1 FAKE_IDENTITY=1 build install
check "an install reports a kept previous app" has "kept by an earlier failed install is at $APPS/.Bellhop.app.old.KEPT"
check "an install leaves the kept previous app alone" test "$(cat "$APPS/.Bellhop.app.old.KEPT/Bellhop.app/marker")" = old
check "an install beside a kept previous app still succeeds" test "$code" -eq 0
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
