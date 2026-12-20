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


FIRST_INSTALL = r'''  # An upgrade can run under `brew install`. Staging creates the current
  # version and its caskfile, but leaves any previous receipt or backup.
  fresh_install = lambda do |room, staged|
    metadata = room/".metadata"
    next false if room.symlink? || staged.symlink? || metadata.symlink?
    next false unless room.children.map { |entry| entry.basename.to_s }.sort == [".metadata", staged.basename.to_s]
    next false unless metadata.children == [metadata/staged.basename]

    version_metadata = metadata/staged.basename
    next false if version_metadata.symlink?

    timestamps = version_metadata.children
    next false unless timestamps.length == 1 && !timestamps.first.symlink?

    casks = timestamps.first/"Casks"
    next false unless timestamps.first.children == [casks] && !casks.symlink?

    definitions = casks.children
    definitions.length == 1 && definitions.first.file? && !definitions.first.symlink? &&
      %w[bellhop.json bellhop.rb].include?(definitions.first.basename.to_s)
  end

  attended_install = lambda do
    next false unless defined?(Homebrew) && Homebrew.respond_to?(:running_command) &&
                      Homebrew.running_command == "install"

    args = ARGV.reject { |arg| arg.match?(/\A--appdir=.+\z/) }
    next false unless args.sort == %w[--cask hmetcalfew/bellhop/bellhop]
    next false if %w[CI HOMEBREW_NONINTERACTIVE SSH_CLIENT SSH_CONNECTION SSH_TTY].any? { |key| ENV.key?(key) }
    $stdin.tty? && $stdout.tty? && $stderr.tty? &&
      Process.uid != 0 && Process.uid == Process.euid && File.stat("/dev/console").uid == Process.uid
  end

  workspace_check = <<~'JXA'
    ObjC.import("AppKit");
    function run(args) {
      const id = "dev.bellhop.app";
      const workspace = $.NSWorkspace.sharedWorkspace;
      const installed = workspace.URLsForApplicationsWithBundleIdentifier(id);
      const running = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(id);
      if (!(Number(workspace.frontmostApplication.processIdentifier) > 0) || Number(running.count) !== 0) {
        return "skip";
      }
      const count = Number(installed.count);
      if (!Number.isInteger(count) || count < 0) {
        return "skip";
      }
      for (let index = 0; index < count; index++) {
        const url = installed.objectAtIndex(index);
        if (ObjC.unwrap(url.URLByResolvingSymlinksInPath.path) !== args[0]) {
          return "skip";
        }
      }
      return "clear";
    }
  JXA

  # Homebrew can raise while registering these stanzas, before either block runs.
  strict_deprecations = (defined?(Homebrew::EnvConfig) && Homebrew::EnvConfig.developer?) ||
                        (defined?(Homebrew) && Homebrew.respond_to?(:raise_deprecation_exceptions?) &&
                         Homebrew.raise_deprecation_exceptions?)
  launch_candidate = nil
  preflight do
    launch_candidate = nil
    next unless attended_install.call && fresh_install.call(caskroom_path, staged_path)

    foreground = system_command "/bin/ps", args: ["-o", "stat=", "-p", Process.pid],
                                           timeout: 2, must_succeed: false, print_stderr: false
    next unless foreground&.success? && foreground.stdout.strip.match?(/\A[A-Z][A-Za-z<>+]*\+\z/)

    target = File.expand_path("Bellhop.app", appdir)
    home = Dir.home
    copies = [target, "/Applications/Bellhop.app", File.join(home, "Applications/Bellhop.app"),
              File.join(home, "Library/Application Support/Bellhop"),
              File.join(home, "Library/Preferences/dev.bellhop.app.plist")]
    # lstat distinguishes an absent path from an unreadable one or a broken link.
    next if copies.uniq.any? do |candidate|
      File.lstat(candidate)
    rescue Errno::ENOENT
      false
    end

    result = system_command "/usr/bin/osascript", args: ["-l", "JavaScript", "-e", workspace_check],
                                                 timeout: 5, must_succeed: false, print_stderr: false
    launch_candidate = target if result&.success? && result.stdout.strip == "clear"
  rescue StandardError
    launch_candidate = nil
  end unless strict_deprecations

  postflight do
    target = launch_candidate
    launch_candidate = nil
    next unless target && attended_install.call && fresh_install.call(caskroom_path, staged_path)
    next unless target == File.expand_path("Bellhop.app", appdir) && File.directory?(target) && !File.symlink?(target)

    resolved = File.realpath(target)
    result = system_command "/usr/bin/osascript", args: ["-l", "JavaScript", "-e", workspace_check, resolved],
                                                 timeout: 5, must_succeed: false, print_stderr: false
    next unless result&.success? && result.stdout.strip == "clear"

    # Only pass the installed bundle path to LaunchServices. A cleared shell
    # environment gives Bellhop the same local session as a Finder launch.
    opened = system_command "/usr/bin/env", args: ["-i", "/usr/bin/open", target],
                                           timeout: 10, must_succeed: false, print_stderr: false
    next if opened&.success?

    warn "Bellhop did not open. Open #{target} in Finder to start setup."
  rescue StandardError
    warn "Bellhop did not open. Open #{target} in Finder to start setup." if target
  end unless strict_deprecations
'''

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

{FIRST_INSTALL}
  uninstall quit:   "dev.bellhop.app",
            script: {{
              executable:   "/bin/sh",
              args:         ["-c", '{UNINSTALL_SCRIPT}', "bellhop-uninstall",
                             "#{{appdir}}/Bellhop.app/Contents/MacOS/bellhop-hook"],
              must_succeed: false,
            }}

  zap trash: [
    "~/Library/Application Support/Bellhop",
    "~/Library/Preferences/dev.bellhop.app.plist",
  ]

  caveats <<~EOS
    On a fresh interactive Mac install, Bellhop can open its setup guide. If it
    stays closed, open Bellhop.app in Finder from #{{appdir}}.
    Click Connect in the island at the top of your screen.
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
