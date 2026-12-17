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

# Build in a sibling directory and rename it into place, so a failure never leaves a half-built
# app at APP (scripts/build.sh and the release both treat an existing APP as finished).
if [ -e "$APP" ] || [ -L "$APP" ]; then
  echo "App path already exists: $APP" >&2
  exit 1
fi
mkdir -p "$(dirname "$APP")"
partial="$APP.partial"
rm -rf "$partial"
trap 'rm -rf "$partial"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# SwiftPM leaves absolute toolchain directories in the binary's rpaths, and dyld tries rpaths in
# order, so @rpath/Sparkle.framework would be looked up in the toolchain before the app's own
# Frameworks. Keep /usr/lib/swift (the Swift runtime in the OS) and the relative entries, delete the rest.
scrub_rpaths() {
  local binary="$1" listing rpath
  listing="$(xcrun otool -l "$binary" | awk '
    $1 == "cmd" { in_rpath = ($2 == "LC_RPATH") }
    in_rpath && $1 == "path" { sub(/^ *path /, ""); sub(/ \(offset [0-9]+\)$/, ""); if (!seen[$0]++) print; in_rpath = 0 }')"
  case "
$listing
" in
    *'
@executable_path/../Frameworks
'*) ;;
    *) echo "The binary cannot find Contents/Frameworks (no @executable_path/../Frameworks rpath): $binary" >&2; return 1 ;;
  esac
  while IFS= read -r rpath; do
    case "$rpath" in
      /usr/lib/swift|/usr/lib/swift/*) ;;
      /*) xcrun install_name_tool -delete_rpath "$rpath" "$binary" ;;
    esac
  done <<LIST
$listing
LIST
}

mkdir -p "$partial/Contents/MacOS" "$partial/Contents/Resources" "$partial/Contents/Frameworks"
cp "$BIN/Bellhop" "$BIN/bellhop-hook" "$partial/Contents/MacOS/"
scrub_rpaths "$partial/Contents/MacOS/Bellhop"
# ditto keeps the framework's Versions/Current and top-level symlinks, which the code signature seals.
ditto "$BIN/Sparkle.framework" "$partial/Contents/Frameworks/Sparkle.framework"
cp "$ROOT/Resources/ThirdPartyLicenses/Sparkle.txt" "$partial/Contents/Resources/Sparkle-LICENSE.txt"
cp "$ROOT/Resources/Info.plist" "$partial/Contents/Info.plist"
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  cp "$ROOT/Resources/AppIcon.icns" "$partial/Contents/Resources/"
fi
mv "$partial" "$APP"
