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
python3 -I - "$tmp/expected" "$digest" "$tmp/uninstall-script" <<'PY'
import importlib.util
import sys
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("update_homebrew_cask", "scripts/update-homebrew-cask.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
Path(sys.argv[3]).write_text(module.UNINSTALL_SCRIPT)
Path(sys.argv[1]).write_text('''cask "bellhop" do
  version "1.2.3,45"
  sha256 "{}"

  url "https://github.com/HMetcalfeW/bellhop/releases/download/v#{{version.csv.first}}/Bellhop-#{{version.csv.first}}-#{{version.csv.second}}.zip"
  name "Bellhop"
  desc "Home for coding agents in the MacBook notch"
  homepage "https://github.com/HMetcalfeW/bellhop"

  depends_on macos: :sonoma

  app "Bellhop.app"

{}
  uninstall quit:   "dev.bellhop.app",
            script: {{
              executable:   "/bin/sh",
              args:         ["-c", '{}', "bellhop-uninstall",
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
'''.format(sys.argv[2], module.FIRST_INSTALL, module.UNINSTALL_SCRIPT))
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
ruby -c "$cask" >/dev/null

# Run the generated flight blocks with a temporary Caskroom and a fake desktop.
HOME="$tmp" ruby - "$cask" "$tmp" <<'RUBY'
require "fileutils"
require "pathname"
require "stringio"

module Homebrew
  module EnvConfig
    class << self
      attr_accessor :developer
      alias developer? developer
    end
  end

  class << self
    attr_accessor :running_command, :raise_deprecation_exceptions
    alias raise_deprecation_exceptions? raise_deprecation_exceptions
  end
end

class Terminal < StringIO
  attr_accessor :attended

  def tty?
    attended
  end
end

class << File
  alias real_stat stat
  alias real_lstat lstat
  attr_accessor :console_uid, :applications

  def stat(name)
    return Struct.new(:uid).new(console_uid) if name == "/dev/console"

    real_stat(name)
  end

  def lstat(name)
    name = File.join(applications, "Bellhop.app") if name == "/Applications/Bellhop.app"
    real_lstat(name)
  end
end

class FixtureCask
  Result = Struct.new(:success?, :stdout)

  attr_reader :caskroom_path, :staged_path, :appdir, :target, :opens, :probes, :caveats
  attr_accessor :desktop, :foreground, :open_ok

  def initialize(source, root, app_subdir)
    @caskroom_path = root/"Caskroom"/"bellhop"
    @staged_path = caskroom_path/"1.2.3,45"
    @appdir = root/app_subdir
    @target = appdir/"Bellhop.app"
    @desktop = "clear"
    @foreground = "S+"
    @open_ok = true
    @opens = []
    @probes = 0
    File.applications = root/"Applications"
    FileUtils.mkdir_p(staged_path/"Bellhop.app")
    dsl = Object.new
    [:sha256, :url, :name, :desc, :homepage, :depends_on, :app, :uninstall, :zap].each do |name|
      dsl.define_singleton_method(name) { |*| }
    end
    dsl.define_singleton_method(:version) { |*| Struct.new(:csv).new(Struct.new(:first, :second).new("1.2.3", "45")) }
    appdir = @appdir
    dsl.define_singleton_method(:appdir) { appdir }
    dsl.define_singleton_method(:caveats) { |text| @caveats = text }
    [:preflight, :postflight].each do |stanza|
      dsl.define_singleton_method(stanza) do |&block|
        raise "Deprecated stanza: #{stanza}" if Homebrew::EnvConfig.developer? || Homebrew.raise_deprecation_exceptions?

        instance_variable_set(:"@#{stanza}", block)
      end
    end
    dsl.define_singleton_method(:cask) { |_, &block| instance_eval(&block) }
    dsl.instance_eval(File.read(source), source)
    @preflight = dsl.instance_variable_get(:@preflight)
    @postflight = dsl.instance_variable_get(:@postflight)
    @caveats = dsl.instance_variable_get(:@caveats)

    definition = metadata/"20261219000000.000"/"Casks"/"bellhop.json"
    FileUtils.mkdir_p(definition.parent)
    definition.write("{}")
  end

  def metadata
    caskroom_path/".metadata"/staged_path.basename
  end

  def preflight
    instance_eval(&@preflight) if @preflight
  end

  def postflight
    instance_eval(&@postflight) if @postflight
  end

  def install
    preflight
    FileUtils.mkdir_p(target) unless target.exist?
    yield if block_given?
    postflight
  end

  def system_command(program, args:, timeout:, must_succeed:, print_stderr:)
    abort "unbounded command: #{program}" unless timeout > 0 && !must_succeed && !print_stderr

    case program
    when "/bin/ps"
      abort "wrong ps arguments: #{args.inspect}" unless args == ["-o", "stat=", "-p", Process.pid]

      Result.new(true, foreground)
    when "/usr/bin/osascript"
      abort "wrong script arguments: #{args.inspect}" unless args.first(3) == ["-l", "JavaScript", "-e"] &&
        args[3].include?("runningApplicationsWithBundleIdentifier")
      @probes += 1
      expected = @probes == 1 ? [] : [target.realpath.to_s]
      abort "wrong workspace check path" unless args.drop(4) == expected

      Result.new(desktop != "probe failure", desktop)
    when "/usr/bin/env"
      @opens << args
      Result.new(open_ok, "")
    else
      abort "unexpected executable: #{program}"
    end
  end
end

source, tmp = ARGV.dup
tmp = Pathname.new(File.expand_path(tmp))
old_stdin, old_stdout, old_stderr = $stdin, $stdout, $stderr

def check(condition, message)
  raise message unless condition
end

[
  "fresh", "custom appdir", "open failure", "developer", "strict deprecations", "failed probe",
  "implicit upgrade", "same version backup",
  "receipt only", "old staged version", "unknown layout", "uncertain version metadata", "reinstall",
  "upgrade", "uninstall", "bundle", "unrecognized command", "dependency", "force", "adopt",
  "wrong cask", "unattended", "no stderr tty", "noninteractive", "background", "ssh", "different console",
  "existing target", "broken target link", "system copy", "user copy", "used before",
  "registered copy", "running copy", "copy appeared", "missing target", "symlink at target", "no preflight",
].each do |scenario|
  File.console_uid = Process.uid
  Homebrew.running_command = "install"
  Homebrew::EnvConfig.developer = scenario == "developer"
  Homebrew.raise_deprecation_exceptions = scenario == "strict deprecations"
  ARGV.replace(%w[--cask hmetcalfew/bellhop/bellhop])
  unattended = %w[CI HOMEBREW_NONINTERACTIVE SSH_CLIENT SSH_CONNECTION SSH_TTY]
  saved = unattended.to_h { |key| [key, ENV.delete(key)] }
  $stdin, $stdout, $stderr = Array.new(3) { Terminal.new.tap { |tty| tty.attended = true } }
  root = tmp/scenario
  ENV["HOME"] = (root/"home").to_s
  FileUtils.mkdir_p(ENV["HOME"])
  custom = ["custom appdir", "system copy"].include?(scenario)
  fixture = FixtureCask.new(source, root, custom ? "My Mac Apps" : "Applications")
  case scenario
  when "custom appdir" then ARGV << "--appdir=#{fixture.appdir}"
  when "open failure" then fixture.open_ok = false
  when "failed probe" then fixture.desktop = "probe failure"
  when "implicit upgrade"
    FileUtils.mkdir_p(fixture.caskroom_path/".metadata"/"0.2.0,2.upgrading"/"20261201000000.000"/"Casks")
    FileUtils.mkdir_p(fixture.caskroom_path/"0.2.0,2.upgrading")
  when "same version backup" then FileUtils.mkdir_p(fixture.caskroom_path/".metadata"/"1.2.3,45.upgrading")
  when "receipt only" then (fixture.caskroom_path/".metadata"/"INSTALL_RECEIPT.json").write("{}")
  when "old staged version" then FileUtils.mkdir_p(fixture.caskroom_path/"0.2.0,2")
  when "unknown layout" then (fixture.caskroom_path/".metadata"/"future format").write("{}")
  when "uncertain version metadata" then FileUtils.mkdir_p(fixture.metadata/"unknown")
  when "reinstall", "upgrade", "uninstall", "bundle" then Homebrew.running_command = scenario
  when "unrecognized command" then Homebrew.running_command = nil
  when "dependency" then ARGV << "--as-dependency"
  when "force", "adopt" then ARGV << "--#{scenario}"
  when "wrong cask" then ARGV.replace(%w[--cask another/tap/other])
  when "unattended" then ENV["CI"] = "true"
  when "no stderr tty" then $stderr.attended = false
  when "noninteractive" then ENV["HOMEBREW_NONINTERACTIVE"] = "1"
  when "background" then fixture.foreground = "S"
  when "ssh" then ENV["SSH_TTY"] = "/dev/ttys002"
  when "different console" then File.console_uid += 1
  when "existing target" then FileUtils.mkdir_p(fixture.target)
  when "broken target link"
    FileUtils.mkdir_p(fixture.appdir)
    fixture.target.make_symlink(root/"missing")
  when "system copy" then FileUtils.mkdir_p(Pathname.new(File.applications)/"Bellhop.app")
  when "user copy" then FileUtils.mkdir_p(File.join(Dir.home, "Applications", "Bellhop.app"))
  when "used before" then FileUtils.mkdir_p(File.join(Dir.home, "Library", "Application Support", "Bellhop"))
  when "registered copy", "running copy" then fixture.desktop = "skip"
  end

  if scenario == "no preflight"
    FileUtils.mkdir_p(fixture.target)
    fixture.postflight
  elsif scenario == "broken target link"
    # Homebrew refuses to move the app onto an occupied symlink.
    fixture.preflight
    check(fixture.probes == 0, "broken symlink reached desktop probe")
  else
    fixture.install do
      fixture.desktop = "skip" if scenario == "copy appeared"
      fixture.target.rmdir if ["missing target", "symlink at target"].include?(scenario)
      fixture.target.make_symlink(fixture.staged_path/"Bellhop.app") if scenario == "symlink at target"
    end
    fixture.postflight
  end

  expected_calls = if ["fresh", "custom appdir", "open failure"].include?(scenario)
    [["-i", "/usr/bin/open", fixture.target.to_s]]
  else
    []
  end
  check(fixture.opens == expected_calls, "#{scenario}: expected #{expected_calls.inspect}, got #{fixture.opens.inspect}")
  if ["developer", "strict deprecations"].include?(scenario)
    check(fixture.target.directory?, "#{scenario}: did not install")
    check(fixture.probes == 0, "#{scenario}: reached desktop probe")
    check(fixture.caveats.include?("open Bellhop.app in Finder from #{fixture.appdir}"),
          "#{scenario}: missing Finder recovery instructions")
  end
  check($stderr.string.include?("Open #{fixture.target} in Finder") == (scenario == "open failure"),
        "#{scenario}: unexpected Finder recovery output")
ensure
  $stdin, $stdout, $stderr = old_stdin, old_stdout, old_stderr
  saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
end
RUBY

script="$(<"$tmp/uninstall-script")"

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
