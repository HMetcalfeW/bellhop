#!/usr/bin/env python3
"""Generate the Bellhop cask from a selected release archive."""

import hashlib
import os
import plistlib
import re
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path
from xml.parsers.expat import ExpatError


NAME = re.compile(r"Bellhop-((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))-([1-9][0-9]*)\.zip\Z")
PLIST = "Bellhop.app/Contents/Info.plist"
REQUIRED = (
    PLIST,
    "Bellhop.app/Contents/MacOS/Bellhop",
    "Bellhop.app/Contents/MacOS/bellhop-hook",
    "Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle",
)

# The cask's `uninstall script:` runs this with `sh -c`, the hook program's path as $1. Homebrew runs
# the same stanza when it replaces the old version on `brew upgrade` or `brew reinstall`, and gives
# the script no way to tell, so it looks at its parent and grandparent (Homebrew's ruby, which runs
# it directly) and acts only when one of them is `brew.rb uninstall`. Anything else (an upgrade, a reinstall, a Homebrew that names its processes
# differently) leaves the hooks alone: they guard themselves and do nothing once the program is
# gone, and disconnecting every user on every upgrade is the worse mistake. No single quotes or
# backslashes: it sits inside a single-quoted Ruby string.
UNINSTALL_SCRIPT = (
    'hook="$1"; [ -x "$hook" ] || exit 0; pid=$$; n=0; '
    'while [ "$n" -lt 2 ]; do '
    'pid=$(ps -o ppid= -p "$pid" | tr -d " "); '
    '[ -n "$pid" ] && [ "$pid" -gt 1 ] || exit 0; '
    'case " $(ps -o args= -p "$pid") " in *"/brew.rb uninstall "*) exec "$hook" uninstall-all;; esac; '
    'n=$((n+1)); '
    'done; exit 0'
)
assert "'" not in UNINSTALL_SCRIPT and "\\" not in UNINSTALL_SCRIPT


def generate(archive, tap):
    match = NAME.fullmatch(archive.name)
    if not match:
        raise ValueError("archive name must be Bellhop-VERSION-BUILD.zip")
    version, build = match.groups()
    if not tap.is_dir():
        raise ValueError("tap directory must already exist")

    with archive.open("rb") as source:
        with zipfile.ZipFile(source) as contents:
            names = contents.namelist()
            for name in REQUIRED:
                if names.count(name) != 1:
                    raise ValueError("archive must contain exactly one " + name)
            corrupt = contents.testzip()
            if corrupt is not None:
                raise ValueError("archive contains a corrupt member: " + corrupt)
            plist = plistlib.loads(contents.read(PLIST))
            expected = {"CFBundleIdentifier": "dev.bellhop.app",
                        "CFBundleShortVersionString": version,
                        "CFBundleVersion": build}
            if not isinstance(plist, dict) or any(plist.get(k) != v for k, v in expected.items()):
                raise ValueError("archive Info.plist does not match its name or bundle identifier")
        source.seek(0)
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)

    cask = f'''cask "bellhop" do
  version "{version},{build}"
  sha256 "{digest.hexdigest()}"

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
              args:         ["-c", '{UNINSTALL_SCRIPT}', "bellhop-uninstall",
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
'''
    directory = tap / "Casks"
    directory.mkdir(exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n",
                                         dir=directory, delete=False) as output:
            temporary = output.name
            output.write(cask)
        os.chmod(temporary, 0o644)
        os.replace(temporary, directory / "bellhop.rb")
    finally:
        if temporary is not None and os.path.exists(temporary):
            os.unlink(temporary)


def main():
    if len(sys.argv) != 3:
        print("Usage: python3 scripts/update-homebrew-cask.py ARCHIVE TAP_DIR", file=sys.stderr)
        return 1
    try:
        generate(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException,
            EOFError, RuntimeError, ExpatError, OverflowError, zlib.error) as error:
        print("Cannot generate Bellhop cask: " + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
