#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-cask.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tap with spaces" "$tmp/input with spaces"
tap="$tmp/tap with spaces"
archive="$tmp/input with spaces/Bellhop-1.2.3-45.zip"

fixture() {
  python3 - "$archive" "$1" <<'PY'
import plistlib
import sys
import warnings
import zipfile

path, case = sys.argv[1:]
info = {"CFBundleIdentifier": "dev.bellhop.app", "CFBundleShortVersionString": "1.2.3",
        "CFBundleVersion": "45"}
if case == "identifier": info["CFBundleIdentifier"] = "other"
if case == "version": info["CFBundleShortVersionString"] = "1.2.4"
if case == "build": info["CFBundleVersion"] = "46"
if case == "integer": info["CFBundleVersion"] = 45
data = b"<plist><dict>" if case == "malformed" else plistlib.dumps(info)
members = {"Bellhop.app/Contents/Info.plist": data,
           "Bellhop.app/Contents/MacOS/Bellhop": b"app",
           "Bellhop.app/Contents/MacOS/bellhop-hook": b"fixture-hook-payload",
           "__MACOSX/Bellhop.app/._Info.plist": b"metadata"}
missing = {"missing-plist": "Bellhop.app/Contents/Info.plist",
           "missing-app": "Bellhop.app/Contents/MacOS/Bellhop",
           "missing-hook": "Bellhop.app/Contents/MacOS/bellhop-hook"}
duplicate = {"duplicate-plist": "Bellhop.app/Contents/Info.plist",
             "duplicate-app": "Bellhop.app/Contents/MacOS/Bellhop",
             "duplicate-hook": "Bellhop.app/Contents/MacOS/bellhop-hook"}
if case in missing: del members[missing[case]]
with warnings.catch_warnings():
    warnings.simplefilter("ignore", UserWarning)
    with zipfile.ZipFile(path, "w") as output:
        for name, value in members.items(): output.writestr(name, value)
        if case in duplicate: output.writestr(duplicate[case], members[duplicate[case]])
PY
}

generate() { python3 scripts/update-homebrew-cask.py "$@"; }
fixture valid
generate "$archive" "$tap"
digest="$(shasum -a 256 "$archive" | awk '{print $1}')"
python3 - "$tmp/expected" "$digest" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_text('''cask "bellhop" do
  version "1.2.3,45"
  sha256 "{}"

  url "https://github.com/HMetcalfeW/bellhop/releases/download/v#{{version.csv.first}}/Bellhop-#{{version.csv.first}}-#{{version.csv.second}}.zip"
  name "Bellhop"
  desc "Home for coding agents in the MacBook notch"
  homepage "https://github.com/HMetcalfeW/bellhop"

  depends_on macos: :sonoma

  app "Bellhop.app"

  uninstall quit: "dev.bellhop.app"

  caveats <<~EOS
    Before uninstalling, turn off Bellhop's Claude and Codex hooks in Bellhop's
    settings (Hooks), so they don't point at a removed helper.
  EOS
end
'''.format(sys.argv[2]))
PY
diff -u "$tmp/expected" "$tap/Casks/bellhop.rb"
[ "$(stat -f %Lp "$tap/Casks/bellhop.rb")" = 644 ]
generate "$archive" "$tap"
cmp "$tmp/expected" "$tap/Casks/bellhop.rb"

assert_failure() {
  if generate "$@" > "$tmp/stdout" 2> "$tmp/stderr"; then
    printf 'Expected failure: %s\n' "$*" >&2
    exit 1
  fi
  [ -s "$tmp/stderr" ]
  cmp "$tmp/expected" "$tap/Casks/bellhop.rb"
}

for case in identifier version build integer malformed missing-plist missing-app missing-hook \
            duplicate-plist duplicate-app duplicate-hook; do
  fixture "$case"
  assert_failure "$archive" "$tap"
done
fixture valid
python3 - "$archive" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
data = path.read_bytes()
assert data.count(b"fixture-hook-payload") == 1
path.write_bytes(data.replace(b"fixture-hook-payload", b"Fixture-hook-payload"))
PY
assert_failure "$archive" "$tap"
printf 'not a zip' > "$archive"
assert_failure "$archive" "$tap"
fixture valid
for name in Bellhop-01.2.3-45.zip Bellhop-1.2.3-0.zip Bellhop-1.2.3-045.zip \
            Bellhop-1.2-45.zip Bellhop-1.2.3-45.zip.extra; do
  cp "$archive" "$tmp/$name"
  assert_failure "$tmp/$name" "$tap"
  printf '%s\n' 'Cannot generate Bellhop cask: archive name must be Bellhop-VERSION-BUILD.zip' > "$tmp/expected-error"
  cmp "$tmp/expected-error" "$tmp/stderr"
done
assert_failure "$archive" "$tmp/missing tap"
assert_failure "$archive"
assert_failure "$archive" "$tap" extra

archive="$tmp/input with spaces/Bellhop-1.2.3-46.zip"
fixture build
generate "$archive" "$tap"
digest2="$(shasum -a 256 "$archive" | awk '{print $1}')"
[ "$digest" != "$digest2" ]
python3 - "$tap/Casks/bellhop.rb" "$digest2" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert 'version "1.2.3,46"' in text
assert 'sha256 "' + sys.argv[2] + '"' in text
url = 'https://github.com/HMetcalfeW/bellhop/releases/download/v#{version.csv.first}/Bellhop-#{version.csv.first}-#{version.csv.second}.zip'
assert url.replace('#{version.csv.first}', '1.2.3').replace('#{version.csv.second}', '46') == \
    'https://github.com/HMetcalfeW/bellhop/releases/download/v1.2.3/Bellhop-1.2.3-46.zip'
assert url in text
PY
printf 'Homebrew cask tests passed.\n'
