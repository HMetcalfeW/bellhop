#!/usr/bin/env bash
# Build Bellhop.app. `scripts/build.sh install` also copies it to ~/Applications and (re)launches it.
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

# dyld rejects a bundle whose libraries fail validation, and only at launch. Before an install
# replaces the working app, rendering the snapshots (the one safe way to run the app: it exits and
# starts no island) proves the new bundle loads. A plain build never launches, so sandboxes and
# headless sessions can still build.
if [ "${1:-}" = "install" ]; then
  launch_dir="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-launch-check.XXXXXXXX")"
  trap 'rm -rf "$launch_dir"' EXIT
  if ! launch_out="$("$APP/Contents/MacOS/Bellhop" --snapshot "$launch_dir" 2>&1)"; then
    echo "$launch_out" >&2
    echo "error: the signed $APP does not launch (see above); not installing it" >&2
    exit 1
  fi
fi
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  DEST="$HOME/Applications/Bellhop.app"
  scripts/relaunch.sh stop
  mkdir -p "$HOME/Applications"
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  scripts/relaunch.sh start "$DEST"
  echo "Installed and launched $DEST"
fi
