#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: scripts/assemble-app.sh BIN_DIR NEW_APP_PATH" >&2
  echo "       scripts/assemble-app.sh --scrub-rpaths BINARY" >&2
  exit 1
}

if [ "$#" -ne 2 ]; then
  usage
fi

partial=""
slice_tmp=""
# shellcheck disable=SC2329  # invoked from the EXIT trap
cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  set +e
  [ -z "$slice_tmp" ] || rm -rf "$slice_tmp"
  [ -z "$partial" ] || rm -rf "$partial"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# SwiftPM leaves absolute toolchain directories in the binary's rpaths, and dyld tries rpaths in
# order, so @rpath/Sparkle.framework would be looked up in the toolchain before the app's own
# Frameworks. Keep /usr/lib/swift (the Swift runtime in the OS) and the relative entries, delete the rest.
list_rpaths() {
  local binary="$1" arch="${2:-}"
  if [ -n "$arch" ]; then
    xcrun otool -arch "$arch" -l "$binary"
  else
    xcrun otool -l "$binary"
  fi | awk '
    $1 == "cmd" { in_rpath = ($2 == "LC_RPATH") }
    in_rpath && $1 == "path" {
      sub(/^ *path /, "")
      sub(/ \(offset [0-9]+\)$/, "")
      if (!seen[$0]++) print
      in_rpath = 0
    }'
}

check_frameworks_rpath() {
  local binary="$1" listing="$2" arch="${3:-}"
  case "
$listing
" in
    *'
@executable_path/../Frameworks
'*) ;;
    *)
      if [ -n "$arch" ]; then
        echo "The binary cannot find Contents/Frameworks (no @executable_path/../Frameworks rpath in $arch slice): $binary" >&2
      else
        echo "The binary cannot find Contents/Frameworks (no @executable_path/../Frameworks rpath): $binary" >&2
      fi
      return 1
      ;;
  esac
}

needs_rpath_scrub() {
  local listing="$1" rpath
  while IFS= read -r rpath; do
    case "$rpath" in
      /usr/lib/swift|/usr/lib/swift/*) ;;
      /*) return 0 ;;
    esac
  done <<LIST
$listing
LIST
  return 1
}

scrub_thin_rpaths() {
  local binary="$1" listing rpath
  listing="$(list_rpaths "$binary")"
  check_frameworks_rpath "$binary" "$listing"
  while IFS= read -r rpath; do
    case "$rpath" in
      /usr/lib/swift|/usr/lib/swift/*) ;;
      /*) xcrun install_name_tool -delete_rpath "$rpath" "$binary" ;;
    esac
  done <<LIST
$listing
LIST
}

# Verify @executable_path/../Frameworks in every slice and strip absolute non-system rpaths.
# Multi-arch binaries are checked slice by slice; if any slice still carries a stray absolute rpath,
# each slice is thinned, scrubbed independently (so slice-specific rpaths do not fail
# install_name_tool on another slice), and recombined with lipo.
scrub_rpaths() {
  local binary="$1" archs_out arch listing needs_scrub=0 slice_work slice
  local -a archs=() slices=()
  archs_out="$(xcrun lipo -archs "$binary")"
  read -r -a archs <<< "$archs_out" || true
  if [ "${#archs[@]}" -eq 0 ]; then
    echo "Could not determine architectures for binary: $binary" >&2
    return 1
  fi
  if [ "${#archs[@]}" -eq 1 ]; then
    scrub_thin_rpaths "$binary"
    return 0
  fi
  for arch in "${archs[@]}"; do
    listing="$(list_rpaths "$binary" "$arch")"
    check_frameworks_rpath "$binary" "$listing" "$arch"
    if needs_rpath_scrub "$listing"; then
      needs_scrub=1
    fi
  done
  [ "$needs_scrub" -eq 1 ] || return 0
  slice_work="$(mktemp -d "$(dirname "$binary")/.bellhop-slices.XXXXXXXX")"
  slice_tmp="$slice_work"
  for arch in "${archs[@]}"; do
    slice="$slice_work/$arch"
    xcrun lipo "$binary" -thin "$arch" -output "$slice"
    scrub_thin_rpaths "$slice"
    slices+=("$slice")
  done
  xcrun lipo -create "${slices[@]}" -output "$slice_work/universal"
  chmod +x "$slice_work/universal"
  mv -f "$slice_work/universal" "$binary"
  rm -rf "$slice_work"
  slice_tmp=""
}

if [ "$1" = --scrub-rpaths ]; then
  [ -f "$2" ] || { echo "Binary not found: $2" >&2; exit 1; }
  scrub_rpaths "$2"
  exit 0
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$1"
APP="$2"

# Strip trailing slashes so existence checks, dirname, and sibling staging ($APP.partial) operate
# on the bundle path itself rather than a path inside it.
while [ "${#APP}" -gt 1 ] && [ "${APP%/}" != "$APP" ]; do
  APP="${APP%/}"
done
case "$APP" in
  ''|/|.|..|*/.|*/..)
    echo "Invalid app path: $2" >&2
    exit 1
    ;;
esac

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
partial=""
