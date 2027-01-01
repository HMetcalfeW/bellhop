#!/usr/bin/env bash
# Fails when tracked files hold content AGENTS.md bans.
#   scripts/check-banned.sh [repo-root]
# (a) Permission-skipping flags in the app's sources or scripts (tests and this script are exempt).
# (b) AI-attribution strings in any tracked file but AGENTS.md, this check and its test.
# (c) Vendor icons.
# (d) Code that signals a process (a tripwire, see below).
# (e) `auth.json`, in any case, anywhere under Sources/: Bellhop never reads Codex's credentials file.
#
# Reads tracked files only. Every git grep is `--text`, or a `-diff` or `binary` line in .gitattributes
# could hide a banned flag.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
if ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "check-banned: $ROOT is not a git work tree" >&2
  exit 2
fi

# git grep -E. A flag that contains a long name trips too (`--allow-dangerously-skip-permissions`). `-a never`
# matches with spaces, tabs, `=` or nothing between, but not inside a longer word ("-ra never", "never-ending").
FLAG_RE='dangerously-skip-permissions|dangerously-bypass-approvals-and-sandbox|--permission-mode'
APPROVAL_RE='(^|[^[:alnum:]_-])-a([[:space:]]+|=)?never([^[:alnum:]_-]|$)'
ASK_RE='--ask-for-approval([[:space:]]+|=)never([^[:alnum:]_-]|$)'
# The config spelling of the same policy: `-c approval_policy=never`, `approval_policy = "never"`, or
# the single array element "approval_policy=never" (quotes may be escaped).
POLICY_RE='approval_policy[[:space:]]*=[[:space:]]*[\\"'"'"']*never([^[:alnum:]_-]|$)'
SINGLE_LINE_RE="$FLAG_RE|$APPROVAL_RE|$ASK_RE|$POLICY_RE"

# Argv as separate array elements, in any quotes and whitespace (Perl reads whole files, so newlines too).
# Not caught: anything else between the two, or a list built by concatenation or from variables.
ARGV_RE='["'"'"'`](-a|--ask-for-approval)["'"'"'`]\s*,\s*["'"'"'`]never["'"'"'`]'

failed=0
allowed=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# THE ALLOWLIST. A flag line is exempt only if it ends in `// check-banned: allow <reason>` (or `#`) after
# the banned text, and its file and trimmed text are pinned here. A marked line that is not pinned fails.
# Adding an entry needs the owner, named in a comment on it with the date and reason. Entry: path, TAB, text.
ALLOWLIST=(
  # Approved by the owner on 2026-12-10: the snapshot fixture that fills the custom-model field with
  # a value the app refuses, so the picture shows the refusal message. Not a command Bellhop builds.
  $'Sources/Bellhop/NewTaskModel.swift\tmodel.customDraft = "--permission-mode"  // check-banned: allow fixture for the refused custom model'
)
# The text after the marker must hold no banned pattern, and the marker must follow the match.
PERL_MARKER_RE='(?://|#) check-banned: allow \S'
MARKER_RE='(//|#) check-banned: allow [^[:space:]]'
not_pinned_hint="exemptions need the owner and an edit to ALLOWLIST in scripts/check-banned.sh"

# Trims only space, tab and CR, named explicitly: [[:space:]] also covers characters such as U+00A0
# in a UTF-8 locale, which would make the answer depend on the locale.
trim() {
  local v="$1" sp=$' \t\r'
  v="${v#"${v%%[!"$sp"]*}"}"
  v="${v%"${v##*[!"$sp"]}"}"
  printf '%s' "$v"
}

# is_pinned <path> <text>: true if the trimmed text is pinned for that path.
is_pinned() {
  local want entry
  want="$(trim "$2")"
  for entry in "${ALLOWLIST[@]}"; do
    if [ "${entry%%$'\t'*}" = "$1" ] && [ "${entry#*$'\t'}" = "$want" ]; then return 0; fi
  done
  return 1
}

kept=""
# judge <path> <line> <text> <needs-match-before-marker: 1|0>: counts the hit as allowed, or adds
# it to $kept with the reason it was refused.
judge() {
  local path="$1" lineno="$2" text="$3" before_needed="$4" before after
  if ! [[ "$text" =~ $MARKER_RE ]]; then
    kept="$kept$path:$lineno:$text"$'\n'
    return
  fi
  before="${text%%check-banned: allow*}"
  after="${text#*check-banned: allow}"
  if [ "$before_needed" = 1 ] && ! grep -Eq -e "$SINGLE_LINE_RE" <<<"$before"; then
    kept="$kept$path:$lineno:$text   <- the banned text must come before the marker"$'\n'
  elif grep -Eq -e "$SINGLE_LINE_RE" <<<"$after"; then
    kept="$kept$path:$lineno:$text   <- a banned pattern follows the marker"$'\n'
  elif ! is_pinned "$path" "$text"; then
    kept="$kept$path:$lineno:$text   <- marked but not in the allowlist: $not_pinned_hint"$'\n'
  else
    allowed=$((allowed + 1))
  fi
}

# Prints the matches and records a failure. git grep exits 1 for "no match" and above 1 for an error.
scan() { # label, then git grep arguments
  local label="$1" out rc=0
  shift
  out="$(git -C "$ROOT" grep -n --text "$@")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "check-banned: $label" >&2
    echo "$out" >&2
    failed=1
  elif [ "$rc" -ne 1 ]; then
    echo "check-banned: git grep failed (exit $rc) while checking: $label" >&2
    exit 2
  fi
}

# The app's sources and the scripts, minus tests and this script. Includes ignore case, as APFS does.
# Excludes are case-sensitive, so a case variant of an exempt name is still scanned.
FLAG_SCOPE=(':(icase)Sources' ':(icase)scripts/*.sh' ':(icase)scripts/*.py' ':(exclude)scripts/test-*' ':(exclude)scripts/check-banned.sh')

# git grep reads a symlink as its target path and skips submodules, so a flag could hide behind either: fail
# on mode 120000 or 160000. The multi-line pass reads the regular files of the same listing.
scope_files=()
while IFS= read -r -d '' entry; do
  mode="${entry%% *}"
  if [ "$mode" = 120000 ] || [ "$mode" = 160000 ]; then
    echo "check-banned: a symlink or submodule in the flag scope cannot be scanned (AGENTS.md: Safety): ${entry#*$'\t'}" >&2
    failed=1
  else
    scope_files+=("${entry#*$'\t'}")
  fi
done < <(git -C "$ROOT" ls-files -s -z -- "${FLAG_SCOPE[@]}")

# The flag check. `git grep -z` prints path NUL line NUL text NEWLINE, so a path may hold colons
# (or newlines) without confusing the split. Every hit goes through judge.
rc=0
git -C "$ROOT" grep -z -n --text -E -e "$SINGLE_LINE_RE" -- "${FLAG_SCOPE[@]}" >"$work/grep.out" || rc=$?
if [ "$rc" -gt 1 ]; then
  echo "check-banned: git grep failed (exit $rc) while checking the flag patterns" >&2
  exit 2
fi
while IFS= read -r -d '' hit_path; do
  IFS= read -r -d '' hit_line
  IFS= read -r hit_text || true
  judge "$hit_path" "$hit_line" "$hit_text" 1
done <"$work/grep.out"

# Multi-line argv pairs.
if ! command -v perl >/dev/null 2>&1; then
  echo "check-banned: perl is required for the multi-line argv check" >&2
  exit 2
fi
if [ "${#scope_files[@]}" -gt 0 ]; then
  rc=0
  # Records on stdout, NUL separated: kind, path, line, text. MARKED means the line where the pair
  # ends carries the marker after the match (judge decides); HIT means no marker.
  (cd "$ROOT" && perl -e '
    my ($re, $marker) = (shift @ARGV, shift @ARGV);
    for my $f (@ARGV) {
      open(my $fh, "<", $f) or die "check-banned: cannot open $f: $!\n";
      local $/; my $text = <$fh>; close $fh;
      next if !defined $text;
      while ($text =~ /$re/g) {
        my ($start, $end) = ($-[0], $+[0]);
        my $line = 1 + (substr($text, 0, $start) =~ tr/\n//);
        my $bol = rindex($text, "\n", $end - 1) + 1;
        my $eol = index($text, "\n", $end); $eol = length($text) if $eol < 0;
        my $tail = substr($text, $end, $eol - $end);
        if ($tail =~ /$marker/) {
          print "MARKED\0$f\0$line\0", substr($text, $bol, $eol - $bol), "\0";
        } else {
          print "HIT\0$f\0$line\0$&\0";
        }
      }
    }
  ' "$ARGV_RE" "$PERL_MARKER_RE" "${scope_files[@]}") >"$work/perl.out" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "check-banned: perl failed (exit $rc) during the multi-line argv check" >&2
    exit 2
  fi
  while IFS= read -r -d '' kind; do
    IFS= read -r -d '' hit_path
    IFS= read -r -d '' hit_line
    IFS= read -r -d '' hit_text
    if [ "$kind" = MARKED ]; then
      judge "$hit_path" "$hit_line" "$hit_text" 0
    else
      kept="$kept$hit_path:$hit_line:$hit_text   <- banned approval argv elements"$'\n'
    fi
  done <"$work/perl.out"
fi

if [ -n "$kept" ]; then
  echo "check-banned: permission-skipping flag or approval argv in Sources/ or a command-building script (AGENTS.md: Safety)" >&2
  printf '%s' "$kept" >&2
  failed=1
fi

# (c) Vendor icons. A --local-icons render looks like any other shot, so it cannot be found. Copied icon files can
# be found: a tracked path holding one of the vendor app or extension names below (from AgentIcon.order) is one, and
# Bellhop's own is the only .icns that belongs.
vendor_hits=""
while IFS= read -r -d '' file; do
  case "$file" in
    Resources/AppIcon.icns) ;;
    *.[Ii][Cc][Nn][Ss]) vendor_hits="$vendor_hits$file (an .icns other than Resources/AppIcon.icns)"$'\n' ;;
    *anthropic.claude-code-* | *openai.chatgpt-* | *com.anthropic.claudefordesktop* | *com.openai.codex* | *com.openai.chat*)
      vendor_hits="$vendor_hits$file (path of a vendor app or extension)"$'\n' ;;
  esac
done < <(git -C "$ROOT" ls-files -z)
if [ -n "$vendor_hits" ]; then
  echo "check-banned: tracked vendor icon file (AGENTS.md: Safety, no third-party logos)" >&2
  printf '%s' "$vendor_hits" >&2
  failed=1
fi

# (d) Signals. A tripwire for review, not a proof: it knows only the spellings below, in tracked files under
# Sources/, so a review still reads every change there for signalling. Tests/ and scripts/ signal their own
# fakes and are not read. Every hit must be pinned in SIGNAL_PINS (path and exact text, once each), a stale
# pin fails, and adding a pin needs the owner.
#
# Apart from those pinned uses, only SessionStop.swift may signal, and only as STOP_BLOCKS pins it: the guard
# refusing pid 0, 1, a negative pid and Bellhop itself, the identity look, the last look, and exactly one
# `kill(pid, Darwin.SIGTERM)` right after it. That file has no block comment (which could wrap a pinned line),
# names no other signal or process-ending API and uses SIGTERM once. Nothing else in Sources/ names
# `signalTerm` or `liveSignal` but one pinned line. A read, git or perl failure, or a missing
# SessionStop.swift, fails the check.
STOP_FILE='Sources/Bellhop/SessionStop.swift'
SIGNAL_PINS=(
  $'Sources/Bellhop/SessionStore.swift\t!(kill(pid, 0) != 0 && errno == ESRCH)'
  $'Sources/Bellhop/StatusNotices.swift\tkill(pid, 0) == 0 || errno == EPERM'
  $'Sources/Bellhop/StatusNotices.swift\twhile kill -0 "$1" 2>/dev/null && [ "$i" -lt "$4" ]; do sleep "$5"; i=$((i + 1)); done'
  $'Sources/Bellhop/Run.swift\tif process.isRunning { kill(process.processIdentifier, SIGKILL) }'
  $'Sources/Bellhop/Run.swift\tprocess.terminate()'
  $'Sources/Bellhop/SmartClassifiers.swift\tkill(-pid, signal)'
  $'Sources/Bellhop/PullRequests.swift\tcancel: { current.handle?.terminate() })'
  $'Sources/Bellhop/LocalApproval.swift\tstatic func symbol(_ name: String) -> UnsafeMutableRawPointer? { dlsym(handle, name) }'
  $'Sources/Bellhop/RestartTypes.swift\tvar signalTerm: @Sendable (StopTarget) -> SignalResult'
  $'Sources/BellhopHook/CodexRPC.swift\tif process.isRunning { kill(process.processIdentifier, SIGKILL) }'
  $'Sources/BellhopHook/CodexRPC.swift\tprocess.terminate()'
  $'Sources/BellhopHook/CodexModels.swift\tkill(process.processIdentifier, SIGKILL)'
  $'Sources/BellhopHook/CodexModels.swift\tprocess.terminate()'
  # A DispatchSource suspend (it holds a socket reader still), not a process: one pin per call.
  $'Sources/Bellhop/EventServer.swift\tsrc.suspend()'
  $'Sources/Bellhop/EventServer.swift\tsrc.suspend()'
  $'Sources/Bellhop/EventServer.swift\tsrc.suspend()'
  $'Sources/Bellhop/ExternalEventServer.swift\tsrc.suspend()'
)
# Blocks of consecutive lines (trimmed) that SessionStop.swift must hold, each exactly once. A blank
# line separates blocks.
STOP_BLOCKS='static func mayTerm(_ pid: Int32, own: Int32 = getpid()) -> Bool { pid > 1 && pid != own }

static func gate(_ target: StopTarget, _ lookup: KernelLookup, uid: uid_t = getuid(),
ttyOf: (dev_t) -> String = SessionStop.deviceName,
pathOf: (Int32) -> String? = SessionStop.processPath) -> Gate {
switch lookup {
case .gone: return .gone
case .failed: return .unsure
case .found(let info):
if info.kp_proc.p_stat == SZOMB { return .gone }
if abs(startTime(info).timeIntervalSince(target.started)) > sameStartTolerance { return .gone }
guard info.kp_eproc.e_ucred.cr_uid == uid, !target.comm.isEmpty, !target.path.isEmpty,
ttyName(target.tty) != nil, ProcessTree.name(of: info) == target.comm,
ttyOf(info.kp_eproc.e_tdev) == target.tty, pathOf(target.pid) == target.path
else { return .unsure }
return .same
}
}

static func decide(_ target: StopTarget, read: (Int32) -> KernelLookup = SessionStop.readKernel,
ttyOf: (dev_t) -> String = SessionStop.deviceName,
pathOf: (Int32) -> String? = SessionStop.processPath,
openFiles: (Int32) -> [String]? = { ProcessTree.checkedOpenFilePaths(of: $0) },
own: Int32 = getpid()) -> SignalDecision {
guard mayTerm(target.pid, own: own) else { return .refuse }
switch gate(target, read(target.pid), ttyOf: ttyOf, pathOf: pathOf) {
case .gone: return .gone
case .unsure: return .refuse
case .same: break
}
switch target.proof {
case .claude: break
case .codex(let thread):
guard let files = openFiles(target.pid), CodexTerminals.holdsOnlyRollout(of: thread, in: files) else { return .refuse }
}
return .send
}

static func result(for decision: SignalDecision) -> SignalResult? {
switch decision {
case .gone: return .gone
case .refuse: return .refused
case .send: return nil
}
}

static func result(ofKill returned: Int32, errno code: Int32) -> SignalResult {
if returned == 0 { return .sent }
return code == ESRCH ? .gone : .denied
}

static func liveSignal(_ target: StopTarget) -> SignalResult {
if let early = result(for: decide(target)) { return early }
let pid = target.pid
let sent = kill(pid, Darwin.SIGTERM)
return result(ofKill: sent, errno: errno)
}'
STOP_KILL_LINE='let sent = kill(pid, Darwin.SIGTERM)'

if ! command -v perl >/dev/null 2>&1; then
  echo "check-banned: perl is required for the signal check" >&2
  exit 2
fi
rc=0
git -C "$ROOT" ls-files -s -z -- ':(icase)Sources' >"$work/signal-ls" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "check-banned: git ls-files failed (exit $rc) while listing Sources/; a check that cannot run does not pass" >&2
  exit 2
fi
signal_files=()
while IFS= read -r -d '' entry; do
  # A symlink or a submodule is refused by the flag check above; there is nothing here to read.
  case "$entry" in 120000\ * | 160000\ *) continue ;; esac
  signal_files+=("${entry#*$'\t'}")
done <"$work/signal-ls"
printf '%s\n' "${SIGNAL_PINS[@]}" >"$work/signal-pins"
printf '%s\n' "$STOP_BLOCKS" >"$work/signal-blocks"
cat >"$work/signals.pl" <<'PERL'
use strict;
use warnings;
my ($pinfile, $blockfile, $stop, $killline, @files) = @ARGV;
my @pins;
open(my $pf, '<', $pinfile) or die "check-banned: cannot open $pinfile\n";
while (my $l = <$pf>) { chomp $l; my ($p, $t) = split /\t/, $l, 2; push @pins, [$p, $t, 0]; }
close $pf;
my @blocks = ([]);
open(my $bf, '<', $blockfile) or die "check-banned: cannot open $blockfile\n";
while (my $l = <$bf>) {
  chomp $l;
  if ($l eq '') { push @blocks, [] if @{$blocks[-1]}; next; }
  push @{$blocks[-1]}, $l;
}
close $bf;
pop @blocks unless @{$blocks[-1]};
sub trim { my $s = shift; $s =~ s/^[ \t\r]+//; $s =~ s/[ \t\r]+$//; return $s; }
sub report { my ($kind, $f, $line, $t) = @_; print "$kind\0$f\0$line\0$t\0"; }
sub take_pin {
  my ($f, $t) = @_;
  for my $p (@pins) { next if $p->[2] || $p->[0] ne $f || $p->[1] ne $t; $p->[2] = 1; return 1; }
  return 0;
}
# Matched over the whole file, so a call split over lines or with a comment inside is seen.
my $gap = qr/(?:\s|\/\*.*?\*\/|\/\/[^\n]*\n)*/s;
my $call = qr/(?<![A-Za-z0-9_])`?kill`?${gap}\(/s;
my $bare = qr/(?<![A-Za-z0-9_])`?kill`?(?![A-Za-z0-9_])(?!${gap}\()/s;
my @spellings = (
  qr/\b(?:Darwin|Glibc)\s*\.\s*kill\b/, qr/\bsyscall\b/, qr/SYS_kill/, qr/\bdlsym\b/,
  qr/_silgen_name/, qr/pthread_kill/, qr/\bproc_signal_with_audittoken\b/, qr/\bproc_terminate\b/, qr/\btask_terminate\b/,
  qr/\bptrace\b/, qr/\bsigqueue\b/, qr/\bpkill\b/, qr/\bkillall\b/, qr/\bkillpg\b/, qr{/(?:usr/)?bin/kill\b},
  qr/["']kill["']/, qr/\bforceTerminate\b/, qr/\.interrupt\b/, qr/\.suspend\b/, qr/\.terminate\b(?!\s*\(\s*nil\s*\))/,
  # Any declaration, alias or shadowing of a signal name.
  qr/(?<![A-Za-z0-9_.])`?SIG[A-Z0-9]+`?\s*(?::|=(?!=))/,
  qr/\b(?:let|var|func|typealias|case|static|class|struct|enum)\s+`?SIG[A-Z0-9]+`?\b/,
);
# Refused in the stop file only. Other files may use these.
my @stop_only = (
  qr/(?<![A-Za-z0-9_.])raise\s*\(/, qr/NSRunningApplication/, qr/\bProcess\s*\(/, qr/NSTask/, qr/posix_spawn/,
  qr/\bpopen\b/, qr/(?<![A-Za-z0-9_.])system\s*\(/, qr/\bexec[lv]p?e?\s*\(/, qr/\/\*/,
);
my %seen_files;
my $saw_stop = 0;
for my $f (@files) {
  open(my $fh, '<:raw', $f) or die "check-banned: cannot open $f\n";
  local $/;
  my $text = <$fh>;
  close $fh;
  next unless defined $text;
  $seen_files{$f} = 1;
  my @lines = split /\n/, $text, -1;
  my $is_stop = $f eq $stop;
  my $lower_stop = lc($f) eq lc($stop);
  $saw_stop = 1 if $lower_stop;
  if (!$is_stop && $lower_stop) { report('CASE', $f, 1, 'a case variant of the one file that may signal'); }
  my $info = sub {
    my $pos = shift;
    my $n = 1 + (substr($text, 0, $pos) =~ tr/\n//);
    my $bol = $pos == 0 ? 0 : rindex($text, "\n", $pos - 1) + 1;
    my $eol = index($text, "\n", $pos);
    $eol = length($text) if $eol < 0;
    return ($n, substr($text, $bol, $eol - $bol));
  };
  my $judge = sub {
    my ($kind, $pos) = @_;
    my ($n, $line) = $info->($pos);
    return if !$lower_stop && take_pin($f, trim($line));
    report($kind, $f, $n, $line);
  };
  my @calls;
  while ($text =~ /$call/g) { push @calls, $-[0]; }
  if ($lower_stop) {
    # Exactly one call, on the pinned line.
    if (@calls != 1) { report('STOPCOUNT', $f, 1, scalar(@calls) . ' kill( calls; exactly one is allowed'); }
    for my $pos (@calls) {
      my ($n, $line) = $info->($pos);
      report('STOPCALL', $f, $n, $line) if trim($line) ne $killline;
    }
    # Each pinned block, once, as consecutive lines.
    my @trimmed = map { trim($_) } @lines;
    for my $block (@blocks) {
      my $count = 0;
      for my $i (0 .. $#trimmed - $#{$block}) {
        my $ok = 1;
        for my $j (0 .. $#{$block}) { if ($trimmed[$i + $j] ne $block->[$j]) { $ok = 0; last; } }
        $count++ if $ok;
      }
      report('STOPBLOCK', $f, 1, "must hold exactly once, as consecutive lines (holds $count): $block->[0] ...") if $count != 1;
    }
    # SIGTERM in code appears once (the signal); any other signal name is refused, comments included.
    my $code_term = 0;
    for my $i (0 .. $#lines) {
      my $l = $lines[$i];
      my $is_comment = $l =~ m{^\s*//};
      $code_term++ while !$is_comment && $l =~ /(?<![A-Za-z0-9_])SIGTERM(?![A-Za-z0-9_])/g;
      while ($l =~ /(?<![A-Za-z0-9_])(SIG[A-Z0-9]+)(?![A-Za-z0-9_])/g) {
        report('STOPSIGNAL', $f, $i + 1, $l) if $1 ne 'SIGTERM';
      }
    }
    report('STOPSIGTERM', $f, 1, "SIGTERM appears in code $code_term times; it must be used once, by the signal") if $code_term != 1;
    for my $re (@stop_only) {
      while ($text =~ /$re/g) { my ($n, $l) = $info->($-[0]); report('STOPBANNED', $f, $n, $l); }
    }
    for my $re (@spellings, $bare) {
      while ($text =~ /$re/g) { my ($n, $l) = $info->($-[0]); report('SPELLING', $f, $n, $l); }
    }
    next;
  }
  $judge->('CALL', $_) for @calls;
  for my $re (@spellings, $bare) {
    while ($text =~ /$re/g) { $judge->('SPELLING', $-[0]); }
  }
  while ($text =~ /\b(?:signalTerm|liveSignal)\b/g) { $judge->('SIGNALTERM', $-[0]); }
}
report('NOSTOPFILE', $stop, 1, 'the one file that may signal is missing, so nothing can be checked') unless $saw_stop;
# A pin whose line is gone, or whose file is gone, would stay allowed for the next person.
for my $p (@pins) {
  report('STALEPIN', $p->[0], 1, $p->[1]) unless $p->[2];
}
PERL
rc=0
(cd "$ROOT" && perl "$work/signals.pl" "$work/signal-pins" "$work/signal-blocks" "$STOP_FILE" "$STOP_KILL_LINE" \
  ${signal_files[@]+"${signal_files[@]}"}) >"$work/signals.out" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "check-banned: the signal check failed (exit $rc); a check that cannot run does not pass" >&2
  exit 2
fi
signal_hits=""
while IFS= read -r -d '' kind; do
  IFS= read -r -d '' hit_path
  IFS= read -r -d '' hit_line
  IFS= read -r -d '' hit_text
  case "$kind" in
    STALEPIN) signal_hits="$signal_hits$hit_path: stale pin (the line or the file is gone; remove the pin): $hit_text"$'\n' ;;
    *) signal_hits="$signal_hits$hit_path:$hit_line: [$kind] $hit_text"$'\n' ;;
  esac
done <"$work/signals.out"
if [ -n "$signal_hits" ]; then
  echo "check-banned: a signalling call outside the one allowed place, or a stop file that breaks its rules (AGENTS.md: Safety): only $STOP_FILE may signal a process, and only as its pinned lines say" >&2
  printf '%s' "$signal_hits" >&2
  failed=1
fi

# (e) Here as well as in test-hook.sh, because this check runs on every pull request and that stage does not.
scan "auth.json named under Sources/ (AGENTS.md: Safety, credentials)" -iF -e 'auth.json' -- ':(icase)Sources'

EXEMPT=(':(exclude)AGENTS.md' ':(exclude)scripts/check-banned.sh' ':(exclude)scripts/test-check-banned.sh')

# A trailer is the token, a colon and any value, in any case. The bare token is prose naming the rule, and so is
# includeCoAuthoredBy. "Generated with" is matched as a case-sensitive phrase, since attribution takes many
# forms. Lower-case "generated with" is ordinary prose.
scan "Co-Authored-By trailer (AGENTS.md: Git and PRs)" \
  -i -E -e 'Co-Authored-By[[:space:]]*:[[:space:]]*[^[:space:]]' -- . "${EXEMPT[@]}"
scan "'Generated with' attribution (AGENTS.md: Git and PRs)" \
  -F -e 'Generated with' -- . "${EXEMPT[@]}"

if [ "$failed" -ne 0 ]; then
  echo "check-banned: FAILED" >&2
  exit 1
fi
if [ "$allowed" -eq 0 ]; then
  echo "check-banned: ok"
elif [ "$allowed" -eq 1 ]; then
  echo "check-banned: ok (1 line allowed by marker)"
else
  echo "check-banned: ok ($allowed lines allowed by marker)"
fi
