#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: scripts/assemble-app.sh BIN_DIR NEW_APP_PATH" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$1"
APP="$2"

# The app cannot launch without Sparkle, so a BIN_DIR without it is an error, not a skipped step.
[ -d "$BIN/Sparkle.framework" ] || {
  echo "BIN_DIR has no Sparkle.framework: $BIN" >&2
  exit 1
}

mkdir -p "$(dirname "$APP")"
mkdir "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/Bellhop" "$BIN/bellhop-hook" "$APP/Contents/MacOS/"
# ditto keeps the framework's Versions/Current and top-level symlinks, which the code signature seals.
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp "$ROOT/Resources/ThirdPartyLicenses/Sparkle.txt" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
fi
