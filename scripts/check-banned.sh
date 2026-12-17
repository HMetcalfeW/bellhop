#!/usr/bin/env bash
# Fails when tracked files contain content AGENTS.md bans.
#   scripts/check-banned.sh [repo-root]
#
# (a) The permission-skipping flags must never appear in the app's sources or in the scripts that
#     build commands, written as a string or as argv array elements. Tests, which assert the flags
#     are rejected, and this script are exempt. A line may carry an exemption only if it is also
#     pinned in ALLOWLIST below, which takes an edit to this file and so the owner's review.
# (b) AI-attribution strings must not appear in any tracked file except the documents that state
#     the rule (AGENTS.md) and this check and its test.
# (c) Vendor icons.
# (d) Signals. The one place Bellhop may signal another process is Sources/Bellhop/SessionStop.swift:
#     exactly one `kill(`, sending SIGTERM, and no other signal, process group or process-ending API
#     in that file. Every other `kill(` in Sources is a pinned, existing one (KILL_PINS below), so a
#     new signalling call anywhere fails until the owner edits this file.
#
# Reads tracked files only (git grep), so build output and untracked scratch never trip it. Every
# search is `--text`: a `-diff` or `binary` line in .gitattributes would otherwise make git grep skip
# the file as binary, and a banned flag could be hidden that way.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
if ! git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "check-banned: $ROOT is not a git work tree" >&2
  exit 2
fi

# Single-line patterns (git grep -E). Any flag that merely contains one of the long names is banned,
# so `--allow-dangerously-skip-permissions` trips too. `-a never` is matched as its own words, with
# any run of spaces or tabs, or `=`, or none, between them; it must not sit inside a longer word or
# option ("-ra never", "--a never") and `never` must not be the start of a longer word ("never-ending").
FLAG_RE='dangerously-skip-permissions|dangerously-bypass-approvals-and-sandbox|--permission-mode'
APPROVAL_RE='(^|[^[:alnum:]_-])-a([[:space:]]+|=)?never([^[:alnum:]_-]|$)'
ASK_RE='--ask-for-approval([[:space:]]+|=)never([^[:alnum:]_-]|$)'
# The config spelling of the same policy: `-c approval_policy=never`, `approval_policy = "never"`, or
# the single array element "approval_policy=never" (quotes may be escaped).
POLICY_RE='approval_policy[[:space:]]*=[[:space:]]*[\\"'"'"']*never([^[:alnum:]_-]|$)'
SINGLE_LINE_RE="$FLAG_RE|$APPROVAL_RE|$ASK_RE|$POLICY_RE"

# Argv built as separate array elements, in any quote style, with any whitespace (newlines too)
# between them: "-a", "never" and "--ask-for-approval", "never". Perl reads each file whole, so the
# elements may sit on different lines. Not caught: a comment, or any other token, between the two
# elements, and an argument list assembled by concatenation or from variables.
ARGV_RE='["'"'"'`](-a|--ask-for-approval)["'"'"'`]\s*,\s*["'"'"'`]never["'"'"'`]'

failed=0
allowed=0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# THE ALLOWLIST. A flag line is exempt only if BOTH hold: the line itself ends in the comment
#   // check-banned: allow <reason>     (or `#` in shell and Python), after the banned text, so the
#                                        exemption is visible where it is used, and
# its file and exact text (leading and trailing whitespace trimmed, marker comment included) are
# pinned here. A marked line that is not pinned fails. Adding an entry is a change to this control
# file: it needs the owner, who is named in a comment on the entry with the date and the reason.
# Entry format: path, a TAB, the exact line text.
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

# The scope of the flag checks: the app's sources and the scripts, minus tests and this script.
# The includes are case-insensitive, because APFS is: `sources/App/Run.swift` is the same file there.
# The excludes stay case-sensitive, so a case variant of an exempt name is scanned, not skipped.
FLAG_SCOPE=(':(icase)Sources' ':(icase)scripts/*.sh' ':(icase)scripts/*.py' ':(exclude)scripts/test-*' ':(exclude)scripts/check-banned.sh')

# git grep reads a symlink as its target path and does not enter a submodule, so a flag could sit
# behind either. Neither belongs in the scope: fail on any entry of mode 120000 or 160000.
# The files the multi-line pass reads are the regular ones from the same listing.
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

# (c) Vendor icons. AGENTS.md: "No third-party logos ... Never commit a `--local-icons` render or a
# vendor icon file." A local-icons render is a PNG named like any other shot, so it cannot be found
# from tracked files. What can be found: the app reads vendor icons only from the extension folders
# and app bundles below (Sources/Bellhop/Marks.swift, AgentIcon.order), so a tracked path carrying
# one of those ids is a copied vendor icon, and Bellhop's own icon is the only .icns that belongs.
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

# (d) Signals. Only Sources is read, and only tracked files, like the checks above.
# A signalling call is `kill(` (also `Darwin.kill (`) and anything spelled `killpg`. The pins are the
# calls that existed before this check: two liveness probes (signal 0 sends nothing), the
# escalating stop of a child Bellhop started itself in Run.swift and the two hook helpers, and the
# group signal of the Smart Titles command's own process group. Each is pinned by path and exact
# text, once: a second copy of a pinned line is a new call. Adding a pin is a change to this
# control file and needs the owner.
KILL_RE='(^|[^[:alnum:]_])kill[[:space:]]*\('
STOP_FILE='Sources/Bellhop/SessionStop.swift'
KILL_PINS=(
  $'Sources/Bellhop/SessionStore.swift\t!(kill(pid, 0) != 0 && errno == ESRCH)'
  $'Sources/Bellhop/StatusNotices.swift\tkill(pid, 0) == 0 || errno == EPERM'
  $'Sources/Bellhop/Run.swift\tif process.isRunning { kill(process.processIdentifier, SIGKILL) }'
  $'Sources/Bellhop/SmartClassifiers.swift\tkill(-pid, signal)'
  $'Sources/BellhopHook/CodexRPC.swift\tif process.isRunning { kill(process.processIdentifier, SIGKILL) }'
  $'Sources/BellhopHook/CodexModels.swift\tkill(process.processIdentifier, SIGKILL)'
)
KILL_USED=" "

# take_pin <path> <text>: true, and marks the pin used, if an unused pin names this path and text.
take_pin() {
  local i=0 want entry
  want="$(trim "$2")"
  for entry in "${KILL_PINS[@]}"; do
    case "$KILL_USED" in
      *" $i "*) ;;
      *)
        if [ "${entry%%$'\t'*}" = "$1" ] && [ "${entry#*$'\t'}" = "$want" ]; then
          KILL_USED="$KILL_USED$i "
          return 0
        fi
        ;;
    esac
    i=$((i + 1))
  done
  return 1
}

signal_hits=""
rc=0
git -C "$ROOT" grep -z -n --text -E -e "$KILL_RE" -e 'killpg' -- ':(icase)Sources' >"$work/kill.out" || rc=$?
if [ "$rc" -gt 1 ]; then
  echo "check-banned: git grep failed (exit $rc) while checking for signals" >&2
  exit 2
fi
while IFS= read -r -d '' hit_path; do
  IFS= read -r -d '' hit_line
  IFS= read -r hit_text || true
  [ "$hit_path" = "$STOP_FILE" ] && continue
  if grep -Eq 'killpg' <<<"$hit_text" || ! take_pin "$hit_path" "$hit_text"; then
    signal_hits="$signal_hits$hit_path:$hit_line:$hit_text"$'\n'
  fi
done <"$work/kill.out"
if [ -n "$signal_hits" ]; then
  echo "check-banned: a signalling call outside the one allowed place (AGENTS.md: Safety): only $STOP_FILE may signal a process" >&2
  printf '%s' "$signal_hits" >&2
  failed=1
fi

# The one allowed place. Every spelling of the path that git tracks is checked, so a case variant is
# not a way around it; only the exact path may hold the call (the loop above skipped only that).
STOP_SIGNAL_RE='kill[[:space:]]*\([^,()]+,[[:space:]]*SIGTERM[[:space:]]*\)'
# Any other signal name, a process group, a negative pid, and the other ways to end a process.
STOP_BANNED_RE='(^|[^[:alnum:]_])SIG(KILL|INT|HUP|STOP|QUIT|USR1|USR2|CONT|TSTP|ABRT|ALRM)([^[:alnum:]_]|$)|killpg|kill[[:space:]]*\([[:space:]]*-|pthread_kill|pkill|killall|/bin/kill|\.terminate\(|\.forceTerminate\(|\.interrupt\(|\.suspend\(|raise\('
while IFS= read -r -d '' file; do
  lower="$(printf '%s' "$file" | tr '[:upper:]' '[:lower:]')"
  [ "$lower" = "$(printf '%s' "$STOP_FILE" | tr '[:upper:]' '[:lower:]')" ] || continue
  if [ "$file" != "$STOP_FILE" ]; then
    echo "check-banned: $file is a case variant of $STOP_FILE; the one signalling file has exactly that name" >&2
    failed=1
  fi
  rc=0
  calls="$(git -C "$ROOT" grep -o -h --text -E -e "$KILL_RE" -- "$file")" || rc=$?
  if [ "$rc" -gt 1 ]; then
    echo "check-banned: git grep failed (exit $rc) while counting signals in $file" >&2
    exit 2
  fi
  count=0
  [ -z "$calls" ] || count="$(printf '%s\n' "$calls" | wc -l | tr -d ' ')"
  if [ "$count" -ne 1 ]; then
    echo "check-banned: $file holds $count kill( calls; it must hold exactly one (AGENTS.md: Safety)" >&2
    failed=1
  fi
  rc=0
  lines="$(git -C "$ROOT" grep -n --text -E -e "$KILL_RE" -- "$file")" || rc=$?
  if [ "$rc" -eq 0 ] && grep -Eqv -e "$STOP_SIGNAL_RE" <<<"$lines"; then
    echo "check-banned: the kill( call in $file must send SIGTERM and nothing else, as kill(<pid>, SIGTERM):" >&2
    echo "$lines" >&2
    failed=1
  fi
  rc=0
  banned="$(git -C "$ROOT" grep -n --text -E -e "$STOP_BANNED_RE" -- "$file")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "check-banned: $file names a signal or call it must never use (AGENTS.md: Safety):" >&2
    echo "$banned" >&2
    failed=1
  fi
  # A signal name other than SIGTERM, whatever it is (SIGPIPE, SIGUSR3, ...).
  others="$(git -C "$ROOT" grep -o -h --text -E -e '(^|[^[:alnum:]_])SIG[A-Z0-9]+' -- "$file" | grep -Ev 'SIGTERM$' || true)"
  if [ -n "$others" ]; then
    echo "check-banned: $file names a signal other than SIGTERM:" >&2
    echo "$others" >&2
    failed=1
  fi
done < <(git -C "$ROOT" ls-files -z -- ':(icase)Sources')

EXEMPT=(':(exclude)AGENTS.md' ':(exclude)scripts/check-banned.sh' ':(exclude)scripts/test-check-banned.sh')

# A trailer is the token, a colon and anything after it ("Co-Authored-By: Name <a@b>"), in any case
# and with any value: a name, a quoted name, "[bot]", an emoji. The bare token without a colon is
# prose that names the rule, as is a settings key such as includeCoAuthoredBy. "Generated with" is
# matched as the plain phrase, case-sensitively: attribution takes many forms ("Generated with
# [Tool](url)", "...with Claude Code", "...with the help of ..."), so a narrower pattern would miss
# some. The lower-case "generated with" is ordinary prose and is left alone.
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
