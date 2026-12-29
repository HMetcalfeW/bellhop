#!/usr/bin/env bash
# Build Bellhop.app. `scripts/build.sh install` also copies a verified
# copy to ~/Applications and (re)launches it, keeping the old app if anything fails.
set -euo pipefail
cd "$(dirname "$0")/.."

# Install state. The exit trap owns every clean-up, so no path leaves a stray directory, a held
# lock or a missing app behind (see install_app).
launch_dir="" lock_dir="" stage_root="" old_root="" keep_old="" install_state="" swapped="" had_old=""
APPS_DIR="$HOME/Applications"
DEST="$APPS_DIR/Bellhop.app"
LOCK="$APPS_DIR/.bellhop-install.lock"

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

# Runs from the exit trap when an install failed after the app was stopped: restores and starts the old
# bundle. If the failed copy cannot be cleared from $DEST, or the move back fails, the old bundle stays in
# $old_root (a surviving $DEST would swallow it) and the error says where.
restore_old_app() {
  echo "error: the install failed after Bellhop was stopped; restoring the previous app" >&2
  if [ -n "$old_root" ] && [ -d "$old_root/Bellhop.app" ]; then
    if [ -e "$DEST" ]; then
      mv "$DEST" "$stage_root/failed.app" || rm -rf "$DEST" || true
    fi
    if [ -e "$DEST" ] || ! mv "$old_root/Bellhop.app" "$DEST"; then
      keep_old=1
      echo "error: could not restore the previous app; it is kept at $old_root/Bellhop.app" >&2
      return 0
    fi
  elif [ -n "$swapped" ]; then
    mv "$DEST" "$stage_root/failed.app" || rm -rf "$DEST" || true
  fi
  [ -n "$had_old" ] || { echo "error: there was no previous app to restore" >&2; return 0; }
  # A half-started new copy would make the start below a no-op, so stop it first.
  scripts/relaunch.sh stop || true
  scripts/relaunch.sh start "$DEST" || echo "error: the previous app is back at $DEST but did not start" >&2
}

# lock_holder_alive PID: true only while PID is a running build.sh. A bare liveness check would
# take a pid that the system reused after a crash or reboot for a live install.
lock_holder_alive() {
  local pid="$1" cmd
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  # If ps itself fails, assume the holder is live: refusing an install is safer than a double one.
  cmd="$(ps -p "$pid" -o command= 2>/dev/null)" || return 0
  case "$cmd" in *scripts/build.sh*) return 0 ;; *) return 1 ;; esac
}

# One install at a time, build to swap: two would share build/ and swap the same bundle. A plain build and
# install-main.sh's checkout are not covered. The lock holds its owner's pid to tell a killed run from a live one.
acquire_install_lock() {
  local holder moved
  if ! mkdir "$LOCK" 2>/dev/null; then
    holder="$(cat "$LOCK/pid" 2>/dev/null || true)"
    if lock_holder_alive "$holder" \
       || { [ -z "$holder" ] && [ -z "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ]; }; then
      echo "error: another install is running (lock $LOCK, pid ${holder:-unknown}); not installing. If none is, remove that directory." >&2
      exit 1
    fi
    echo "Removing the install lock left by a finished run (pid ${holder:-none})" >&2
    # Renaming the stale lock away succeeds for one run only, so two runs cannot both take it over.
    moved="$APPS_DIR/.bellhop-install.lock.stale.$$"
    mv "$LOCK" "$moved" 2>/dev/null || {
      echo "error: another install took over the stale lock first; not installing" >&2; exit 1; }
    # Another run may have replaced the lock between the check above and the rename, so confirm
    # that what was moved is still what was judged stale, and hand it back if not.
    if [ "$(cat "$moved/pid" 2>/dev/null || true)" != "$holder" ] \
       || { [ -z "$holder" ] && [ -z "$(find "$moved" -maxdepth 0 -mmin +5 2>/dev/null)" ]; }; then
      mv "$moved" "$LOCK" 2>/dev/null || true
      echo "error: another install took over the stale lock first; not installing" >&2
      exit 1
    fi
    rm -rf "$moved"
    mkdir "$LOCK" || { echo "error: could not take the install lock $LOCK" >&2; exit 1; }
  fi
  lock_dir="$LOCK"
  echo $$ > "$LOCK/pid"
}

# Takes the lock, then sweeps staging directories, which can only be debris under it. A kept previous app
# (see restore_old_app) is only reported: it may be the sole working copy.
begin_install() {
  mkdir -p "$APPS_DIR"
  acquire_install_lock
  rm -rf "$APPS_DIR"/.Bellhop.app.install.*
  local kept
  for kept in "$APPS_DIR"/.Bellhop.app.old.*; do
    [ -e "$kept" ] || continue
    echo "warning: a previous app kept by an earlier failed install is at $kept; delete it once the installed app works" >&2
  done
}

[ "${1:-}" != install ] || begin_install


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
# The hardened runtime (as in release.sh, without --timestamp, which needs Apple's server) stops other
# processes injecting code to act with the app's permissions. The entitlement lets the app drive the
# terminal with Apple Events.
#
# Sparkle.framework arrives ad-hoc signed, so it is re-signed inside out, in the order Sparkle gives, never
# with --deep. Parts keep their identifiers, and Downloader.xpc keeps its entitlements.
#
# Library validation, which the hardened runtime turns on, loads a non-system library only if it has the app's
# Team ID, which a self-signed or ad-hoc signature lacks. So local builds add disable-library-validation to the
# release entitlements, generated here so the two cannot drift. Release builds use Resources/Release.entitlements
# alone.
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

# Under the lock, copies the bundle next to $DEST, checks the copy is whole and signed, then stops the app
# and swaps by rename. A failure before the stop leaves the app running, one after it restores the old
# bundle. A missing Info.plist is how a partial copy shows.
install_app() {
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
  install_state="done"

  if [ -n "$old_root" ]; then
    rm -rf "$old_root" || echo "warning: could not remove the previous app at $old_root; delete it by hand" >&2
    old_root=""
  fi
}

# A bundle that fails library validation is rejected by dyld only at launch, so an install first renders the
# snapshots (the one safe way to run the app). A plain build never launches, so sandboxes can build.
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
