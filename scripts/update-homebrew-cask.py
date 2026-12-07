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
REQUIRED = (PLIST, "Bellhop.app/Contents/MacOS/Bellhop", "Bellhop.app/Contents/MacOS/bellhop-hook")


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

  depends_on macos: :sonoma

  app "Bellhop.app"

  uninstall quit: "dev.bellhop.app"

  caveats <<~EOS
    Before uninstalling, turn off Bellhop's Claude and Codex hooks in Bellhop's
    settings (Hooks), so they don't point at a removed helper.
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
