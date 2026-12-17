#!/usr/bin/env bash
# Build Bellhop.app. `scripts/build.sh install` also copies a verified
# copy to ~/Applications and (re)launches it, keeping the old app if anything fails.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)"

APP=build/Bellhop.app
rm -rf "$APP"
scripts/assemble-app.sh "$BIN" "$APP"

# Prefer the stable local identity (see scripts/make-signing-identity.sh) so the designated
# requirement, and therefore TCC grants, survive rebuilds. Fall back to ad-hoc.
SIGN_NAME="Bellhop Local Signing"
SIGN_KC="${BELLHOP_SIGN_KEYCHAIN:-$HOME/Library/Keychains/bellhop-signing.keychain-db}"
[ -f "$SIGN_KC" ] && security unlock-keychain -p "${BELLHOP_SIGN_PW:-bellhop}" "$SIGN_KC" 2>/dev/null || true
ids="$(security find-identity -v -p codesigning || true)"
if grep -Fq "\"$SIGN_NAME\"" <<<"$ids"; then
  SIGN="$SIGN_NAME"; echo "Signing with '$SIGN_NAME'"
else
  SIGN="-"; echo "Signing ad-hoc (run scripts/make-signing-identity.sh for a stable identity)"
fi
# The hardened runtime (as in scripts/release.sh, minus --timestamp, which needs Apple's server)
# stops other processes from injecting code into the app and acting with its permissions. The
# entitlement lets the app drive the terminal with Apple Events (tab focus, resume and launch scripts).
#
# Sparkle.framework came from SwiftPM with its own ad-hoc signature, so it is re-signed here, inside
# out and never with --deep (Sparkle's documented order, as in scripts/release.sh). Each part keeps
# its own identifier; Downloader.xpc keeps the entitlements it ships with.
#
# Library validation, which the hardened runtime turns on, loads a non-system library only if it has
# the same Team ID as the app. A self-signed or ad-hoc signature has no Team ID, so a local build can
# never pass that check, however the framework is signed. The app therefore gets the release
# entitlements plus disable-library-validation, generated here so the two sets cannot drift. Release
# builds sign with a Developer ID that has a Team ID and keep Resources/Release.entitlements alone.
sparkle_dir="$APP/Contents/Frameworks/Sparkle.framework"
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
  codesign --force --sign "$SIGN" --options runtime ${preserve[@]+"${preserve[@]}"} "$part"
done
codesign --force --sign "$SIGN" --identifier dev.bellhop.hook --options runtime \
  "$APP/Contents/MacOS/bellhop-hook"
DEV_ENTITLEMENTS=build/Bellhop.dev.entitlements
cp Resources/Release.entitlements "$DEV_ENTITLEMENTS"
plutil -insert 'com\.apple\.security\.cs\.disable-library-validation' -bool true "$DEV_ENTITLEMENTS"
codesign --force --sign "$SIGN" --identifier dev.bellhop.app --options runtime \
  --entitlements "$DEV_ENTITLEMENTS" "$APP"

# State for the exit trap, which owns every clean-up so no path leaves a stray directory, a held
# lock or a missing app behind (see install_app).
launch_dir="" lock_dir="" stage_root="" old_root="" keep_old="" install_state="" swapped="" had_old=""
APPS_DIR="$HOME/Applications"
DEST="$APPS_DIR/Bellhop.app"

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  set +e
  [ -z "$launch_dir" ] || rm -rf "$launch_dir"
  [ "$install_state" != stopped ] || restore_old_app
  [ -z "$stage_root" ] || rm -rf "$stage_root"
  [ -z "$old_root" ] || [ -n "$keep_old" ] || rm -rf "$old_root"
  [ -z "$lock_dir" ] || rm -rf "$lock_dir"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs from the exit trap when the install failed after the running app was stopped: puts the old
# bundle back and starts it, so the owner is never left without a working Bellhop. A bundle that
# cannot be restored stays in $old_root for recovery, and the error says where.
restore_old_app() {
  echo "error: the install failed after Bellhop was stopped; restoring the previous app" >&2
  if [ -n "$swapped" ]; then
    mv "$DEST" "$stage_root/failed.app" || rm -rf "$DEST" || true
  fi
  if [ -n "$old_root" ] && [ -d "$old_root/Bellhop.app" ]; then
    if ! mv "$old_root/Bellhop.app" "$DEST"; then
      keep_old=1
      echo "error: could not restore the previous app; it is still at $old_root/Bellhop.app" >&2
      return 0
    fi
  fi
  [ -n "$had_old" ] || { echo "error: there was no previous app to restore" >&2; return 0; }
  # A half-started new copy would make the start below a no-op, so stop it first.
  scripts/relaunch.sh stop || true
  scripts/relaunch.sh start "$DEST" || echo "error: the previous app is back at $DEST but did not start" >&2
}

# One install at a time: two runs would stop and swap the same bundle under each other. The lock
# records its owner's pid so a lock left by a killed run is told apart from a live one.
acquire_install_lock() {
  local lock="$APPS_DIR/.bellhop-install.lock" holder
  if ! mkdir "$lock" 2>/dev/null; then
    holder="$(cat "$lock/pid" 2>/dev/null || true)"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      echo "Removing the install lock left by a finished run (pid $holder)" >&2
      rm -rf "$lock"
      mkdir "$lock" || { echo "error: could not take the install lock $lock" >&2; exit 1; }
    else
      echo "error: another install is running (lock $lock, pid ${holder:-unknown}); not installing. If none is, remove that directory." >&2
      exit 1
    fi
  fi
  lock_dir="$lock"
  echo $$ > "$lock/pid"
}

# Copies the built bundle next to the destination, proves the copy is whole and signed, and only
# then stops the app and swaps it in with renames on one volume. Any failure before the stop leaves
# the running app alone; any failure after it restores the old bundle (see restore_old_app).
install_app() {
  mkdir -p "$APPS_DIR"
  acquire_install_lock
  # Under the lock nothing else is staging, so earlier staging directories are leftovers of a killed run.
  rm -rf "$APPS_DIR"/.Bellhop.app.install.*

  stage_root="$(mktemp -d "$APPS_DIR/.Bellhop.app.install.XXXXXX")"
  local staged="$stage_root/Bellhop.app"
  ditto "$APP" "$staged" || {
    echo "error: copying $APP to $staged failed; the running app was not touched" >&2; exit 1; }
  [ -f "$staged/Contents/Info.plist" ] || {
    echo "error: the copy at $staged has no Info.plist; the running app was not touched" >&2; exit 1; }
  codesign --verify --deep --strict "$staged" || {
    echo "error: the copy at $staged does not pass codesign verification; the running app was not touched" >&2; exit 1; }

  [ ! -e "$DEST" ] || had_old=1
  install_state=stopped
  scripts/relaunch.sh stop
  if [ -n "$had_old" ]; then
    old_root="$(mktemp -d "$APPS_DIR/.Bellhop.app.old.XXXXXX")"
    mv "$DEST" "$old_root/Bellhop.app"
  fi
  mv "$staged" "$DEST"
  swapped=1
  scripts/relaunch.sh start "$DEST"
  install_state=done

  if [ -n "$old_root" ]; then
    rm -rf "$old_root" || echo "warning: could not remove the previous app at $old_root; delete it by hand" >&2
    old_root=""
  fi
}

# dyld rejects a bundle whose libraries fail validation, and only at launch. Before an install
# replaces the working app, rendering the snapshots (the one safe way to run the app: it exits and
# starts no island) proves the new bundle loads. A plain build never launches, so sandboxes and
# headless sessions can still build.
if [ "${1:-}" = "install" ]; then
  launch_dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-launch-check.XXXXXXXX")"
  if ! launch_out="$("$APP/Contents/MacOS/Bellhop" --snapshot "$launch_dir" 2>&1)"; then
    echo "$launch_out" >&2
    echo "error: the signed $APP does not launch (see above); not installing it" >&2
    exit 1
  fi
fi
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  install_app
  echo "Installed and launched $DEST"
fi
