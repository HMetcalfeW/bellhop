#!/usr/bin/env bash
# Build Bellhop.app. `scripts/build.sh install` also copies it to ~/Applications and (re)launches it.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)"

APP=build/Bellhop.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Bellhop" "$BIN/bellhop-hook" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Prefer the stable local identity (see scripts/make-signing-identity.sh) so the designated
# requirement, and therefore TCC grants, survive rebuilds. Fall back to ad-hoc.
SIGN_NAME="Bellhop Local Signing"
SIGN_KC="${BELLHOP_SIGN_KEYCHAIN:-$HOME/Library/Keychains/bellhop-signing.keychain-db}"
[ -f "$SIGN_KC" ] && security unlock-keychain -p "${BELLHOP_SIGN_PW:-bellhop}" "$SIGN_KC" 2>/dev/null || true
if security find-identity -v -p codesigning | grep -Fq "\"$SIGN_NAME\""; then
  SIGN="$SIGN_NAME"; echo "Signing with '$SIGN_NAME'"
else
  SIGN="-"; echo "Signing ad-hoc (run scripts/make-signing-identity.sh for a stable identity)"
fi
codesign --force --sign "$SIGN" --identifier dev.bellhop.hook "$APP/Contents/MacOS/bellhop-hook"
codesign --force --sign "$SIGN" --identifier dev.bellhop.app "$APP"
echo "Built $APP"

if [ "${1:-}" = "install" ]; then
  DEST="$HOME/Applications/Bellhop.app"
  pkill -x Bellhop 2>/dev/null || true
  mkdir -p "$HOME/Applications"
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  open "$DEST"
  echo "Installed and launched $DEST"
fi
