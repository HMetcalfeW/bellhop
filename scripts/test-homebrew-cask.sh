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
sparkle = "Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
members = {"Bellhop.app/Contents/Info.plist": data,
           "Bellhop.app/Contents/MacOS/Bellhop": b"app",
           "Bellhop.app/Contents/MacOS/bellhop-hook": b"fixture-hook-payload",
           sparkle: b"fixture-sparkle-payload",
           "__MACOSX/Bellhop.app/._Info.plist": b"metadata"}
missing = {"missing-plist": "Bellhop.app/Contents/Info.plist",
           "missing-app": "Bellhop.app/Contents/MacOS/Bellhop",
           "missing-hook": "Bellhop.app/Contents/MacOS/bellhop-hook",
           "missing-sparkle": sparkle}
duplicate = {"duplicate-plist": "Bellhop.app/Contents/Info.plist",
             "duplicate-app": "Bellhop.app/Contents/MacOS/Bellhop",
             "duplicate-hook": "Bellhop.app/Contents/MacOS/bellhop-hook",
             "duplicate-sparkle": sparkle}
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
# The script the cask's uninstall stanza runs, read from the generator (its behaviour is tested below).
script="$(python3 -I - <<'PY'
import importlib.util
import sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("update_homebrew_cask", "scripts/update-homebrew-cask.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print(module.UNINSTALL_SCRIPT)
PY
)"
python3 - "$tmp/expected" "$digest" "$script" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_text('''cask "bellhop" do
  version "1.2.3,45"
  sha256 "{}"

  url "https://github.com/HMetcalfeW/bellhop/releases/download/v#{{version.csv.first}}/Bellhop-#{{version.csv.first}}-#{{version.csv.second}}.zip"
  name "Bellhop"
  desc "Home for coding agents in the MacBook notch"
  homepage "https://github.com/HMetcalfeW/bellhop"

  auto_updates true
  depends_on macos: :sonoma

  app "Bellhop.app"

  uninstall quit:   "dev.bellhop.app",
            script: {{
              executable:   "/bin/sh",
              args:         ["-c", '{}', "bellhop-uninstall",
                             "#{{appdir}}/Bellhop.app/Contents/MacOS/bellhop-hook"],
              must_succeed: false,
            }}

  zap trash: [
    "~/Library/Application Support/Bellhop",
    "~/Library/Caches/dev.bellhop.app",
    "~/Library/HTTPStorages/dev.bellhop.app",
    "~/Library/Preferences/dev.bellhop.app.plist",
  ]

  caveats <<~EOS
    Open Bellhop (open -a Bellhop), then click Connect in the island at the
    top of your screen.
  EOS
end
'''.format(sys.argv[2], sys.argv[3]))
PY
diff -u "$tmp/expected" "$tap/Casks/bellhop.rb"
[ "$(stat -f %Lp "$tap/Casks/bellhop.rb")" = 644 ]
generate "$archive" "$tap"
cmp "$tmp/expected" "$tap/Casks/bellhop.rb"
cask="$tap/Casks/bellhop.rb"
# The diff above covers the stanzas. These tie the cask to the app it installs: the quit and
# zap names must be the bundle identifier the shipped Info.plist declares, where UserDefaults live.
bundle_id="$(plutil -extract CFBundleIdentifier raw Resources/Info.plist)"
[ -n "$bundle_id" ]
grep -qxF "  uninstall quit:   \"$bundle_id\"," "$cask"
grep -qxF "    \"~/Library/Preferences/$bundle_id.plist\"," "$cask"
# Valid Ruby (the system ruby only parses it; the cask DSL is Homebrew's).
if command -v ruby >/dev/null 2>&1; then ruby -c "$cask" >/dev/null; fi

# The uninstall script. A fake hook records its calls; a stand-in parent process is named like
# Homebrew's `brew.rb <command>` so the script's walk up the process tree sees it.
calls="$tmp/hook-calls"
fakehook="$tmp/Fake App/bellhop-hook"
mkdir -p "$(dirname "$fakehook")"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$calls" > "$fakehook"
chmod +x "$fakehook"
cat > "$tmp/parent.sh" <<'SH'
#!/bin/bash
sh -c "$SCRIPT" bellhop-uninstall "$HOOK"
SH
under() {  # under "brew.rb args": runs the script as a child of a process with those arguments
  SCRIPT="$script" HOOK="$2" bash -c 'exec -a "$1" /bin/bash "$0"' "$tmp/parent.sh" "$1"
}
: > "$calls"
out="$(under "/opt/homebrew/Library/Homebrew/brew.rb uninstall --cask bellhop" "$fakehook" 2>&1)"
[ -z "$out" ] && [ "$(cat "$calls")" = "uninstall-all" ] || { echo "uninstall must run uninstall-all" >&2; exit 1; }
for command in "upgrade --cask bellhop" "reinstall --cask bellhop" "install --cask bellhop" "uninstalled" "uninstall-all"; do
  : > "$calls"
  out="$(under "/opt/homebrew/Library/Homebrew/brew.rb $command" "$fakehook" 2>&1)"
  [ -z "$out" ] && [ ! -s "$calls" ] || { echo "brew $command must leave the hooks alone" >&2; exit 1; }
done
: > "$calls"
out="$(under "/usr/local/Homebrew/Library/Homebrew/brew.rb uninstall bellhop" "$tmp/no such hook" 2>&1)" ||
  { echo "a missing program must not fail the uninstall" >&2; exit 1; }
[ -z "$out" ] && [ ! -s "$calls" ] || { echo "a missing program must run nothing" >&2; exit 1; }
out="$(sh -c "$script" bellhop-uninstall "$fakehook" 2>&1)" || { echo "no brew parent must still exit 0" >&2; exit 1; }
[ -z "$out" ] && [ ! -s "$calls" ] || { echo "no brew parent must run nothing" >&2; exit 1; }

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
for case in missing-sparkle duplicate-sparkle; do
  fixture "$case"
  assert_failure "$archive" "$tap"
  grep -qxF 'Cannot generate Bellhop cask: archive must contain exactly one Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle' "$tmp/stderr"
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
import re
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert 'version "1.2.3,46"' in text
assert 'sha256 "' + sys.argv[2] + '"' in text
match = re.search(r'^  url "(.*)"$', text, re.M)
assert match, text
assert '#{version.csv.first}' in match.group(1) and '#{version.csv.second}' in match.group(1), match.group(1)
resolved = match.group(1).replace('#{version.csv.first}', '1.2.3').replace('#{version.csv.second}', '46')
assert resolved == 'https://github.com/HMetcalfeW/bellhop/releases/download/v1.2.3/Bellhop-1.2.3-46.zip', resolved
PY
printf 'Homebrew cask tests passed.\n'
