#!/usr/bin/env bash
# Fails when tracked files contain content AGENTS.md bans.
#   scripts/check-banned.sh [repo-root]
#
# (a) The permission-skipping flags must never appear in the app's sources or in the scripts that
#     build commands, written as a string or as argv array elements. Tests, which assert the flags
#     are rejected, and this script are exempt.
# (b) AI-attribution strings must not appear in any tracked file except the documents that state
#     the rule (AGENTS.md) and this check and its test.
#
# Reads tracked files only (git grep), so build output and untracked scratch never trip it.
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

# A flag match is exempt only when the SAME line ends in a comment of exactly this form, with a
# non-empty reason, after the match: `// check-banned: allow <reason>` (or `#` in shell and Python).
# For an argv pair split over lines, the marker goes on the line where the pair ends. The marker
# covers the flag checks only: attribution strings and vendor-icon paths can never be allowed. Every
# allowed line is counted in the final message, so exemptions stay visible in CI logs.
PERL_MARKER_RE='(?://|#) check-banned: allow \S'
MARKER_RE='(//|#) check-banned: allow [^[:space:]]'

# Prints the matches and records a failure. git grep exits 1 for "no match" and above 1 for an error.
scan() { # label, then git grep arguments
  local label="$1" out rc=0
  shift
  out="$(git -C "$ROOT" grep -n -I "$@")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "check-banned: $label" >&2
    echo "$out" >&2
    failed=1
  elif [ "$rc" -ne 1 ]; then
    echo "check-banned: git grep failed (exit $rc) while checking: $label" >&2
    exit 2
  fi
}

# Like scan, for the flag check: a git grep hit whose line carries a valid marker after the match is
# counted in $allowed instead of failing. Hit lines look like path:line:text.
scan_flags() { # label, then git grep arguments
  local label="$1" out rc=0 line text before kept=""
  shift
  out="$(git -C "$ROOT" grep -n -I "$@")" || rc=$?
  if [ "$rc" -eq 1 ]; then return 0; fi
  if [ "$rc" -ne 0 ]; then
    echo "check-banned: git grep failed (exit $rc) while checking: $label" >&2
    exit 2
  fi
  while IFS= read -r line; do
    text="${line#*:}"
    text="${text#*:}"
    if [[ "$text" =~ $MARKER_RE ]]; then
      before="${text%%check-banned: allow*}"
      if grep -Eq -e "$SINGLE_LINE_RE" <<<"$before"; then
        allowed=$((allowed + 1))
        continue
      fi
    fi
    kept="$kept$line"$'\n'
  done <<<"$out"
  if [ -n "$kept" ]; then
    echo "check-banned: $label" >&2
    printf '%s' "$kept" >&2
    failed=1
  fi
}

# The scope of the flag checks: the app's sources and the scripts, minus tests and this script.
FLAG_SCOPE=(Sources 'scripts/*.sh' 'scripts/*.py' ':(exclude)scripts/test-*' ':(exclude)scripts/check-banned.sh')

scan_flags "permission-skipping flag in Sources/ or a command-building script (AGENTS.md: Safety)" \
  -E -e "$SINGLE_LINE_RE" -- "${FLAG_SCOPE[@]}"

# Multi-line argv pairs.
if ! command -v perl >/dev/null 2>&1; then
  echo "check-banned: perl is required for the multi-line argv check" >&2
  exit 2
fi
scope_files=()
while IFS= read -r -d '' file; do
  scope_files+=("$file")
done < <(git -C "$ROOT" ls-files -z -- "${FLAG_SCOPE[@]}")
if [ "${#scope_files[@]}" -gt 0 ]; then
  rc=0
  hits="$(cd "$ROOT" && perl -e '
    my ($re, $marker) = (shift @ARGV, shift @ARGV); my $found = 0;
    for my $f (@ARGV) {
      open(my $fh, "<", $f) or die "check-banned: cannot open $f: $!\n";
      local $/; my $text = <$fh>; close $fh;
      next if !defined $text || index($text, "\0") >= 0;
      while ($text =~ /$re/g) {
        my ($start, $end) = ($-[0], $+[0]);
        my $line = 1 + (substr($text, 0, $start) =~ tr/\n//);
        # The marker must sit on the line where the match ends, after the match.
        my $eol = index($text, "\n", $end); $eol = length($text) if $eol < 0;
        my $tail = substr($text, $end, $eol - $end);
        if ($tail =~ /$marker/) { print "ALLOW\t$f:$line\n"; next; }
        print "HIT\t$f:$line: $&\n"; $found = 1;
      }
    }
    exit($found ? 1 : 0);
  ' "$ARGV_RE" "$PERL_MARKER_RE" "${scope_files[@]}")" || rc=$?
  allowed=$((allowed + $(grep -c $'^ALLOW\t' <<<"$hits" || true)))
  hits="$(grep -v $'^ALLOW\t' <<<"$hits" | sed $'s/^HIT\t//' || true)"
  if [ "$rc" -eq 1 ]; then
    echo "check-banned: banned approval argv elements in Sources/ or a command-building script (AGENTS.md: Safety)" >&2
    echo "$hits" >&2
    failed=1
  elif [ "$rc" -ne 0 ]; then
    echo "check-banned: perl failed (exit $rc) during the multi-line argv check" >&2
    exit 2
  fi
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

EXEMPT=(':(exclude)AGENTS.md' ':(exclude)scripts/check-banned.sh' ':(exclude)scripts/test-check-banned.sh')

scan "Co-Authored-By trailer (AGENTS.md: Git and PRs)" \
  -i -F -e 'Co-Authored-By' -- . "${EXEMPT[@]}"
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
