#!/usr/bin/env bash
# Tests of the GitHub workflows' logic and shape. No network: the re-run workflow's script is
# extracted from the workflow file and run against fixture API responses through a fake `gh`.
#   scripts/test-ci-workflows.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WF="$ROOT/.github/workflows"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Needs only tools every Mac and the hosted runner have (bash, awk, sed, grep, tee, seq). jq is on
# macOS 15 and later and on the runner image; shellcheck is optional. A tool that is missing turns
# the checks that need it into counted SKIP lines, never into a silent pass. It reads no HOME and
# uses no network.
PASS=0
FAIL=0
SKIPPED=0
ok()  { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
skip() { SKIPPED=$((SKIPPED + 1)); echo "SKIP - $1"; }
HAVE_JQ=0
command -v jq >/dev/null 2>&1 && HAVE_JQ=1
check() { # description, then a command that must succeed
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}
check_not() { # description, then a command that must fail
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then bad "$desc"; else ok "$desc"; fi
}

# extract_run <workflow file> <step name>: the step's multi-line `run: |` body, de-indented.
extract_run() {
  awk -v want="- name: $2" '
    !found && index($0, want) { found = 1; next }
    found == 1 && /^ +run: \|[ ]*$/ { match($0, /^ */); base = RLENGTH; found = 2; next }
    found == 2 {
      if ($0 ~ /^[ ]*$/) { print ""; next }
      match($0, /^ */)
      if (RLENGTH <= base) exit
      print substr($0, base + 3)
    }
  ' "$1"
}

# step_block <workflow file> <step name>: the step's own lines, up to the next step.
step_block() {
  awk -v want="- name: $2" '
    index($0, want) { found = 1; print; next }
    found && /^ +- (name|uses):/ { exit }
    found { print }
  ' "$1"
}

RERUN="$WF/rerun-runner-loss.yml"
MACOS="$WF/macos-tests.yml"
LINT="$WF/lint.yml"
RERUN_STEP="Detect runner loss and re-run"

# ---------------------------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------------------------
FIX="$TMP/fix"
mkdir -p "$FIX"

# Real API responses, captured from the public repo (runs 48102795418 and 48094183612).
fixture_rl_jobs()  { cat <<'JSON'
{"total_count":1,"jobs":[{"id":147606342895,"run_id":48102795418,"workflow_name":"macOS tests","head_branch":"main","run_url":"https://api.github.com/repos/HMetcalfeW/bellhop/actions/runs/48102795418","run_attempt":1,"node_id":"CR_kwDOWIHh2M8AAAAiXgYM7w","head_sha":"688b4f15d3440dfecb9d3b83865bc4521040ce47","url":"https://api.github.com/repos/HMetcalfeW/bellhop/actions/jobs/147606342895","html_url":"https://github.com/HMetcalfeW/bellhop/actions/runs/48102795418/job/147606342895","status":"completed","conclusion":"cancelled","created_at":"2026-12-08T16:11:23Z","started_at":"2026-12-08T16:11:23Z","completed_at":"2026-12-08T16:26:26Z","name":"Swift and hook tests","steps":[],"check_run_url":"https://api.github.com/repos/HMetcalfeW/bellhop/check-runs/147606342895","labels":["macos-26"],"runner_id":0,"runner_name":"","runner_group_id":0,"runner_group_name":""}]}
JSON
}
fixture_rl_notes() { cat <<'JSON'
[{"path":".github","blob_href":"https://github.com/HMetcalfeW/bellhop/blob/688b4f15d3440dfecb9d3b83865bc4521040ce47/.github","start_line":1,"start_column":null,"end_line":1,"end_column":null,"annotation_level":"failure","title":"","message":"The job was not acquired by Runner of type hosted even after multiple attempts","raw_details":""},{"path":".github","blob_href":"https://github.com/HMetcalfeW/bellhop/blob/688b4f15d3440dfecb9d3b83865bc4521040ce47/.github","start_line":1,"start_column":null,"end_line":1,"end_column":null,"annotation_level":"notice","title":"","message":"Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.","raw_details":""}]
JSON
}
fixture_fail_jobs()  { cat <<'JSON'
{"total_count":1,"jobs":[{"id":147580661591,"run_id":48094183612,"workflow_name":"macOS tests","head_branch":"feat/smart-titles-wp2","run_url":"https://api.github.com/repos/HMetcalfeW/bellhop/actions/runs/48094183612","run_attempt":2,"node_id":"CR_kwDOWIHh2M8AAAAiXH4vVw","head_sha":"6307e3df64fc02b9450dede90a629f8a16d84d37","url":"https://api.github.com/repos/HMetcalfeW/bellhop/actions/jobs/147580661591","html_url":"https://github.com/HMetcalfeW/bellhop/actions/runs/48094183612/job/147580661591","status":"completed","conclusion":"failure","created_at":"2026-12-08T15:36:14Z","started_at":"2026-12-08T15:36:17Z","completed_at":"2026-12-08T15:42:31Z","name":"Swift and hook tests","steps":[{"name":"Set up job","status":"completed","conclusion":"success","number":1,"started_at":"2026-12-08T15:36:17Z","completed_at":"2026-12-08T15:36:18Z"},{"name":"Run actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1","status":"completed","conclusion":"success","number":2,"started_at":"2026-12-08T15:36:18Z","completed_at":"2026-12-08T15:36:23Z"},{"name":"Run tests","status":"completed","conclusion":"failure","number":3,"started_at":"2026-12-08T15:36:23Z","completed_at":"2026-12-08T15:42:25Z"},{"name":"Release build has no warnings","status":"completed","conclusion":"skipped","number":4,"started_at":"2026-12-08T15:42:25Z","completed_at":"2026-12-08T15:42:25Z"},{"name":"Post Run actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1","status":"completed","conclusion":"success","number":8,"started_at":"2026-12-08T15:42:25Z","completed_at":"2026-12-08T15:42:27Z"},{"name":"Complete job","status":"completed","conclusion":"success","number":9,"started_at":"2026-12-08T15:42:27Z","completed_at":"2026-12-08T15:42:29Z"}],"check_run_url":"https://api.github.com/repos/HMetcalfeW/bellhop/check-runs/147580661591","labels":["macos-26"],"runner_id":1000002902,"runner_name":"GitHub Actions 1000002902","runner_group_id":0,"runner_group_name":"GitHub Actions"}]}
JSON
}
fixture_fail_notes() { cat <<'JSON'
[{"path":".github","blob_href":"https://github.com/HMetcalfeW/bellhop/blob/6307e3df64fc02b9450dede90a629f8a16d84d37/.github","start_line":15498,"start_column":null,"end_line":15498,"end_column":null,"annotation_level":"failure","title":"","message":"Process completed with exit code 1.","raw_details":""},{"path":".github","blob_href":"https://github.com/HMetcalfeW/bellhop/blob/6307e3df64fc02b9450dede90a629f8a16d84d37/.github","start_line":1,"start_column":null,"end_line":1,"end_column":null,"annotation_level":"notice","title":"","message":"Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.","raw_details":""}]
JSON
}

fixture_rl_jobs > "$FIX/jobs-48102795418.json"      # runner never acquired: zero steps
fixture_rl_notes > "$FIX/ann-147606342895.json"
fixture_fail_jobs > "$FIX/jobs-48094183612.json"    # a real test failure: six steps ran
fixture_fail_notes > "$FIX/ann-147580661591.json"

# Synthetic, in the same shape. 300: no steps but also no runner-loss note (for instance cancelled
# by a person). 400: steps ran, yet a note carries the phrase. 600: a skipped job with the phrase.
cat > "$FIX/jobs-300.json" <<'JSON'
{"total_count":1,"jobs":[{"id":3001,"run_id":300,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests","steps":[]}]}
JSON
echo '[{"annotation_level":"notice","message":"Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."}]' > "$FIX/ann-3001.json"
cat > "$FIX/jobs-400.json" <<'JSON'
{"total_count":1,"jobs":[{"id":4001,"run_id":400,"status":"completed","conclusion":"failure","name":"Swift and hook tests","steps":[{"name":"Set up job","status":"completed","conclusion":"success","number":1}]}]}
JSON
echo '[{"annotation_level":"failure","message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]' > "$FIX/ann-4001.json"
cat > "$FIX/jobs-600.json" <<'JSON'
{"total_count":1,"jobs":[{"id":6001,"run_id":600,"status":"completed","conclusion":"skipped","name":"Swift and hook tests","steps":[]}]}
JSON
cp "$FIX/ann-4001.json" "$FIX/ann-6001.json"
# The mixed case, over two pages as `gh api --paginate` prints them: a job that ran and failed, then a lost one.
{
  echo '{"total_count":2,"jobs":[{"id":7001,"run_id":700,"status":"completed","conclusion":"failure","name":"other","steps":[{"name":"Set up job","number":1}]}]}'
  echo '{"total_count":2,"jobs":[{"id":7002,"run_id":700,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests","steps":[]}]}'
} > "$FIX/jobs-700.json"
echo '[]' > "$FIX/ann-7001.json"
cp "$FIX/ann-4001.json" "$FIX/ann-7002.json"
# Same shape, but the job on the first page succeeded: only the lost job is a problem.
{
  echo '{"total_count":2,"jobs":[{"id":7011,"run_id":701,"status":"completed","conclusion":"success","name":"other","steps":[{"name":"Set up job","number":1}]}]}'
  echo '{"total_count":2,"jobs":[{"id":7012,"run_id":701,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests","steps":[]}]}'
} > "$FIX/jobs-701.json"
echo '[]' > "$FIX/ann-7011.json"
cp "$FIX/ann-4001.json" "$FIX/ann-7012.json"
# A job that timed out without a step is lost too (710). A job that ran steps and then timed out
# is a real failure, so a lost job beside it must not trigger a whole-run re-run (720).
cat > "$FIX/jobs-710.json" <<'JSON'
{"total_count":1,"jobs":[{"id":7101,"run_id":710,"status":"completed","conclusion":"timed_out","name":"Swift and hook tests","steps":[]}]}
JSON
cp "$FIX/ann-4001.json" "$FIX/ann-7101.json"
cat > "$FIX/jobs-720.json" <<'JSON'
{"total_count":2,"jobs":[{"id":7201,"run_id":720,"status":"completed","conclusion":"timed_out","name":"other","steps":[{"name":"Set up job","status":"completed","conclusion":"success","number":1},{"name":"Run tests","status":"completed","conclusion":"cancelled","number":2}]},{"id":7202,"run_id":720,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests","steps":[]}]}
JSON
echo '[]' > "$FIX/ann-7201.json"
cp "$FIX/ann-4001.json" "$FIX/ann-7202.json"
# Paginated annotations: the phrase is only on the second page.
cat > "$FIX/jobs-800.json" <<'JSON'
{"total_count":1,"jobs":[{"id":8001,"run_id":800,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests","steps":[]}]}
JSON
{
  echo '[{"annotation_level":"notice","message":"Due to capacity constraints"}]'
  echo '[{"annotation_level":"failure","message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'
} > "$FIX/ann-8001.json"
# A job object with no `steps` key at all counts as zero steps.
cat > "$FIX/jobs-900.json" <<'JSON'
{"total_count":1,"jobs":[{"id":9001,"run_id":900,"status":"completed","conclusion":"cancelled","name":"Swift and hook tests"}]}
JSON
cp "$FIX/ann-4001.json" "$FIX/ann-9001.json"

# Pull requests: 53 is at HEAD_A, 54 at HEAD_B, and 55 does not exist (a failed lookup).
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
echo "{\"number\":53,\"head\":{\"sha\":\"$HEAD_A\",\"ref\":\"feat/x\"}}" > "$FIX/pull-53.json"
echo "{\"number\":54,\"head\":{\"sha\":\"$HEAD_B\",\"ref\":\"feat/y\"}}" > "$FIX/pull-54.json"

# A fake gh that serves the fixtures and records every call.
BIN="$TMP/bin"
mkdir -p "$BIN"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
  "api --paginate")
    endpoint="$3"
    case "$endpoint" in
      repos/*/actions/runs/*/attempts/*/jobs\?per_page=100)
        id="${endpoint#*/runs/}"; id="${id%%/*}"
        [ -f "$FAKE_GH_FIX/jobs-$id.json" ] || { echo "gh: HTTP 404" >&2; exit 1; }
        cat "$FAKE_GH_FIX/jobs-$id.json" ;;
      repos/*/check-runs/*/annotations\?per_page=100)
        id="${endpoint#*/check-runs/}"; id="${id%%/*}"
        [ -f "$FAKE_GH_FIX/ann-$id.json" ] || { echo "gh: HTTP 404" >&2; exit 1; }
        cat "$FAKE_GH_FIX/ann-$id.json" ;;
      *) echo "fake gh: unexpected endpoint $endpoint" >&2; exit 99 ;;
    esac ;;
  "api repos/"*)
    # A single pull request: repos/<owner>/<repo>/pulls/<n>
    n="${2##*/pulls/}"
    if [ ! -f "$FAKE_GH_FIX/pull-$n.json" ]; then
      # Real `gh api` prints the error body on stdout and the summary on stderr, and exits 1.
      # PR 56 models the other form: a failure with nothing on stdout (a network error).
      [ "$n" = 56 ] || echo '{"message":"Not Found","documentation_url":"https://docs.github.com/rest/pulls/pulls#get-a-pull-request","status":"404"}'
      echo "gh: Not Found (HTTP 404)" >&2
      exit 1
    fi
    cat "$FAKE_GH_FIX/pull-$n.json" ;;
  "run rerun") echo "re-run requested" ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 99 ;;
esac
SH
chmod +x "$BIN/gh"

# ---------------------------------------------------------------------------------------------
# The re-run script: behaviour
# ---------------------------------------------------------------------------------------------
extract_run "$RERUN" "$RERUN_STEP" > "$TMP/rerun.sh"
check "re-run script was extracted" test -s "$TMP/rerun.sh"
check "re-run script has valid bash syntax" bash -n "$TMP/rerun.sh"

if [ "$HAVE_JQ" = 1 ]; then
CANARY="$TMP/canary"
# The triggering run's commit and its PR numbers (a JSON array, as toJSON prints it).
SHA="$HEAD_A"
PRS='[]'
REPO_ID=1234567
FOREIGN_ID=7654321
# The base repository ids of PRS, by index. "auto" means every PR targets this repository.
BASES=auto
# Every run goes through each interpreter and locale below, and must behave identically. macOS's
# /bin/bash is 3.2, where a bracket range like [0-9a-f] is collated by the locale and can accept
# uppercase letters under en_US.UTF-8; the hosted macOS runner has exactly that combination.
# Interpreters and locales for the matrix: /bin/bash, the bash on PATH, and Homebrew's bash if it is
# installed. Shells are de-duplicated by $BASH_VERSION, not by path, so
# the matrix is only as wide as the distinct bash versions that exist (macOS: 3.2 plus a newer one).
# The UTF-8 locale is looked up with `locale -a` and used under whatever spelling exists. When a leg
# is missing, a counted SKIP line says which one; the run still passes on the legs it has.
RERUN_SHELLS=()
seen_versions=" "
for candidate in /bin/bash "$(command -v bash)" /opt/homebrew/bin/bash /usr/local/bin/bash; do
  [ -x "$candidate" ] || continue
  version="$("$candidate" -c 'echo "$BASH_VERSION"' 2>/dev/null)" || continue
  case "$seen_versions" in *" $version "*) continue ;; esac
  seen_versions="$seen_versions$version "
  RERUN_SHELLS+=("$candidate")
done
utf8_locale="$(locale -a 2>/dev/null | grep -iE '^en_US\.utf-?8$' | head -n 1 || true)"
RERUN_LOCALES=(C)
[ -z "$utf8_locale" ] || RERUN_LOCALES+=("$utf8_locale")
versions_seen="${seen_versions# }"
versions_seen="${versions_seen% }"
if [ "${#RERUN_SHELLS[@]}" -lt 2 ]; then
  skip "only one distinct bash version ($versions_seen): the bash 3.2 versus 5 leg of the re-run matrix did not run"
fi
if [ -z "$utf8_locale" ]; then
  skip "no en_US UTF-8 locale in \`locale -a\`: the UTF-8 leg of the re-run matrix did not run"
fi
# run_rerun <run id> <attempt> <conclusion>: sets RC and CALLS (the recorded gh calls) from the
# first interpreter and locale, and fails a check if any other combination behaves differently.
run_rerun() {
  local bases="$BASES" sh loc rc calls first="" sig
  if [ "$bases" = auto ]; then bases="$(jq -c --argjson r "$REPO_ID" 'map($r)' <<<"$PRS" 2>/dev/null || echo '[]')"; fi
  for sh in "${RERUN_SHELLS[@]}"; do
    for loc in "${RERUN_LOCALES[@]}"; do
      : > "$TMP/gh.log"
      rc=0
      PATH="$BIN:$PATH" LC_ALL="$loc" FAKE_GH_LOG="$TMP/gh.log" FAKE_GH_FIX="$FIX" \
        GH_TOKEN=unused GH_REPO=HMetcalfeW/bellhop \
        RUN_ID="$1" RUN_ATTEMPT="$2" RUN_CONCLUSION="$3" HEAD_SHA="$SHA" PR_NUMBERS="$PRS" PR_BASE_REPO_IDS="$bases" REPO_ID="$REPO_ID" \
        "$sh" "$TMP/rerun.sh" >"$TMP/rerun.out.next" 2>&1 || rc=$?
      calls="$(cat "$TMP/gh.log")"
      sig="$rc|$calls"
      if [ -z "$first" ]; then
        first="$sig"; RC="$rc"; CALLS="$calls"; cp "$TMP/rerun.out.next" "$TMP/rerun.out"
      elif [ "$sig" != "$first" ]; then
        bad "run $1 attempt $2 sha '$SHA' differs under $sh with LC_ALL=$loc (exit $rc, calls: $calls) from the first combination (${first%%|*})"
      fi
    done
  done
}
expect_rerun() { # description, run id, attempt
  run_rerun "$2" "$3" failure
  if [ "$RC" -eq 0 ] && [ "$(grep -c '^run rerun ' <<<"$CALLS" || true)" -eq 1 ] \
     && grep -qx "run rerun $2" <<<"$CALLS"; then
    ok "$1"
  else
    bad "$1 (exit $RC, calls: $CALLS)"
  fi
}
expect_no_rerun() { # description, run id, attempt, conclusion
  run_rerun "$2" "$3" "$4"
  if [ "$RC" -eq 0 ] && ! grep -q '^run rerun' <<<"$CALLS"; then
    ok "$1"
  else
    bad "$1 (exit $RC, calls: $CALLS)"
  fi
}
expect_no_calls() { # description, run id, attempt, conclusion
  expect_no_rerun "$@"
  if [ -z "$CALLS" ]; then ok "$1: makes no API call"; else bad "$1: made API calls: $CALLS"; fi
}

expect_rerun    "runner loss (real fixture) is re-run, once, the whole run" 48102795418 1
expect_rerun    "runner loss on attempt 2 is re-run again" 48102795418 2
expect_no_calls "attempt 3 is never re-run (the bound)" 48102795418 3 failure
expect_no_calls "attempt 7 is never re-run" 48102795418 7 failure
expect_no_rerun "a real test failure (real fixture) is not re-run" 48094183612 1 failure
expect_no_rerun "zero steps without the runner-loss note is not re-run" 300 1 failure
expect_no_rerun "a job that ran steps is not re-run even if a note has the phrase" 400 1 failure
expect_no_rerun "a skipped job with the phrase is not re-run" 600 1 failure
expect_no_rerun "a run with a job that ran and failed is not re-run as a whole (mixed case)" 700 1 failure
if grep -q '::notice::' "$TMP/rerun.out"; then ok "the mixed case is reported with a notice"; else bad "no notice for the mixed case: $(cat "$TMP/rerun.out")"; fi
expect_rerun    "a zero-step job that timed out, with the runner-loss note, is re-run" 710 1
expect_no_rerun "a job that ran steps and timed out blocks the whole-run re-run, even beside a lost job" 720 1 failure
if grep -q '::notice::' "$TMP/rerun.out"; then ok "the timed-out mixed case is reported with a notice"; else bad "no notice for the timed-out mixed case: $(cat "$TMP/rerun.out")"; fi
expect_rerun    "runner loss on the second page of jobs is found" 701 1
expect_rerun    "the phrase on the second page of annotations is found" 800 1
expect_rerun    "a job object without a steps key counts as zero steps" 900 1
expect_no_calls "a successful run is ignored" 48102795418 1 success
expect_no_calls "a cancelled run is ignored" 48102795418 1 cancelled

# Pull request runs: re-run only while the run's commit is still the PR's head.
PRS='[53]'; SHA="$HEAD_A"
expect_rerun    "a PR run whose commit is still the PR head is re-run" 48102795418 1
PRS='[54]'
expect_no_rerun "a PR run superseded by a newer push is not re-run" 48102795418 1 failure
if grep -q '^api repos/HMetcalfeW/bellhop/pulls/54$' <<<"$CALLS" || grep -q 'pulls/54' <<<"$CALLS"; then ok "the superseded check looked up the PR head"; else bad "no PR lookup: $CALLS"; fi
PRS='[54, 53]'; SHA="$HEAD_A"
expect_rerun    "with two PRs, one still at the run's commit is enough to re-run" 48102795418 1
PRS='[55]'
expect_no_rerun "a failed PR lookup (error body on stdout, exit 1) fails closed: no re-run" 48102795418 1 failure
if grep -q 'pulls/55' <<<"$CALLS" && grep -q '::notice::' "$TMP/rerun.out"; then ok "a failed lookup is looked up once and reported with a notice"; else bad "failed lookup: calls=$CALLS out=$(cat "$TMP/rerun.out")"; fi
PRS='[56]'
expect_no_rerun "a failed PR lookup (nothing on stdout, exit 1) fails closed: no re-run" 48102795418 1 failure
PRS='[55, 53]'
expect_rerun    "one failed lookup does not block a PR that is still at the run's commit" 48102795418 1
PRS='[55, 54]'
expect_no_rerun "a failed lookup plus a superseded PR: nothing is known to be current, no re-run" 48102795418 1 failure
# Only PRs that target this repository count.
PRS='[54]'; SHA="$HEAD_A"; BASES="[$FOREIGN_ID]"
expect_rerun    "a PR from another repository is ignored: the run is re-run" 48102795418 1
if ! grep -q 'pulls/' <<<"$CALLS"; then ok "a foreign PR is never looked up"; else bad "foreign PR was looked up: $CALLS"; fi
BASES="[$REPO_ID]"
expect_no_rerun "a same-repository PR is honoured: superseded, so not re-run" 48102795418 1 failure
PRS='[54, 53]'; BASES="[$REPO_ID, $FOREIGN_ID]"
expect_no_rerun "a foreign entry does not rescue a superseded same-repository PR" 48102795418 1 failure
PRS='[54, 53]'; BASES="[$FOREIGN_ID, $REPO_ID]"
expect_rerun    "the same-repository entry that is still at the head is honoured" 48102795418 1
PRS='[54, 53]'; BASES="[$REPO_ID]"
expect_rerun    "arrays of different lengths count as no PR listed: re-run, no lookup" 48102795418 1
if ! grep -q 'pulls/' <<<"$CALLS"; then ok "mismatched arrays trigger no lookup"; else bad "lookup despite mismatch: $CALLS"; fi
BASES=auto
PRS='[]'; SHA="$HEAD_B"
expect_rerun    "a run with no PR (push, schedule, fork) is re-run, with no PR lookup" 48102795418 1
if ! grep -q 'pulls/' <<<"$CALLS"; then ok "no PR lookup when the run has no PR"; else bad "unexpected PR lookup: $CALLS"; fi
PRS='[54]'; SHA="$HEAD_A"
expect_no_rerun "a superseded run with no runner loss is simply left alone" 48094183612 1 failure
for bad_prs in '["53; touch '"$CANARY"'"]' '[$(touch '"$CANARY"')]' 'not json' '[1.5]' '[-1]' '[0]' '{"a":1}' '["53 54"]' '["*"]' '[true]' '["53"]' '[null]' ''; do
  PRS="$bad_prs"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && ! grep -q '^run rerun' <<<"$CALLS" && [ ! -e "$CANARY" ]; then
    ok "bad PR list is rejected: '${bad_prs%%$CANARY*}'"
  else
    bad "bad PR list was not rejected: '$bad_prs' (exit $RC, calls: $CALLS)"
  fi
done
# The base-repository array and the repository id are validated the same way.
PRS='[53]'
for bad_bases in '' 'not json' '[1.5]' '[0]' '[-1]' '["*"]' '[1, "2 3"]' '{"a":1}'; do
  BASES="$bad_bases"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && ! grep -q '^run rerun' <<<"$CALLS"; then ok "bad base repository ids are rejected: '$bad_bases'"; else bad "bad base ids accepted: '$bad_bases' (exit $RC, calls: $CALLS)"; fi
done
BASES=auto
saved_repo_id="$REPO_ID"
for bad_repo_id in '' 'x' '1 2' '-5'; do
  REPO_ID="$bad_repo_id"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ]; then ok "bad repository id is rejected: '$bad_repo_id'"; else bad "bad repository id accepted: '$bad_repo_id' (exit $RC, calls: $CALLS)"; fi
done
REPO_ID="$saved_repo_id"
PRS='[]'
for bad_sha in "" "abc" "${HEAD_A}0" "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "$(printf 'g%.0s' $(seq 40))" "main"; do
  SHA="$bad_sha"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ]; then ok "bad head sha is rejected: '$bad_sha'"; else bad "bad head sha accepted: '$bad_sha' (exit $RC, calls: $CALLS)"; fi
done
SHA="$HEAD_A"

# Hostile or malformed values must fail closed: no API call, nothing executed.
for bad_id in "48102795418; touch $CANARY" "\$(touch $CANARY)" '`touch '"$CANARY"'`' "12 34" "" "abc" "-1" "../x"; do
  run_rerun "$bad_id" 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ] && [ ! -e "$CANARY" ]; then
    ok "bad run id is rejected: '$bad_id'"
  else
    bad "bad run id was not rejected: '$bad_id' (exit $RC, calls: $CALLS)"
  fi
done
for bad_attempt in "1; touch $CANARY" "x" "" "1.5"; do
  run_rerun 48102795418 "$bad_attempt" failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ] && [ ! -e "$CANARY" ]; then
    ok "bad run attempt is rejected: '$bad_attempt'"
  else
    bad "bad run attempt was not rejected: '$bad_attempt' (exit $RC, calls: $CALLS)"
  fi
done

# An API failure must be visible, and must not re-run anything.
run_rerun 999 1 failure
if [ "$RC" -ne 0 ] && ! grep -q '^run rerun' <<<"$CALLS"; then
  ok "an API error fails the step and re-runs nothing"
else
  bad "an API error was swallowed (exit $RC, calls: $CALLS)"
fi

else
  skip "jq is not installed: the re-run script's behaviour tests (about 80 checks) did not run"
fi

# ---------------------------------------------------------------------------------------------
# The re-run workflow: the security model, by shape
# ---------------------------------------------------------------------------------------------
check "re-run workflow triggers on workflow_run of 'macOS tests', completed" \
  bash -c "grep -q '^  workflow_run:' '$RERUN' && grep -q 'workflows: \[\"macOS tests\"\]' '$RERUN' && grep -q 'types: \[completed\]' '$RERUN'"
check "'macOS tests' is the name of the workflow it watches" grep -qx 'name: macOS tests' "$MACOS"
check_not "re-run workflow has no pull_request trigger" grep -Eq '^  pull_request(_target)?:' "$RERUN"
check_not "re-run workflow checks nothing out" grep -Eq 'actions/checkout|git (clone|fetch|checkout)' "$RERUN"
check_not "re-run workflow uses no action at all" grep -Eq '^ *- *uses:|^ *uses:' "$RERUN"
check_not "re-run script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/rerun.sh"
check_not "re-run script has no bracket range (locale-collated in bash 3.2): explicit character lists only" grep -Eq '\[!?\^?[^]]*[0-9A-Za-z]-[0-9A-Za-z]' "$TMP/rerun.sh"
check_not "re-run script never evals or sources" grep -Eq '(^|[^a-z_])(eval|source)[[:space:]]|^\. ' "$TMP/rerun.sh"
perms="$(awk '/^permissions:/ { p = 1; next } p && /^  [a-z-]+:/ { print; next } p { exit }' "$RERUN" | sed 's/^ *//' | sort | tr '\n' ' ')"
if [ "$perms" = "actions: write checks: read pull-requests: read " ]; then ok "re-run permissions are exactly actions: write, checks: read, pull-requests: read"; else bad "re-run permissions are: $perms"; fi
check_not "re-run job sets no wider permissions of its own" bash -c "sed -n '/^jobs:/,\$p' '$RERUN' | grep -q 'permissions:'"
# The only event data in the workflow are the fields below, passed through env (never branch names or titles).
fields="$(grep -o 'github\.event\.[A-Za-z_.]*' "$RERUN" | sed 's/\.$//' | sort -u | tr '\n' ' ')"
if [ "$fields" = "github.event.workflow_run.conclusion github.event.workflow_run.head_sha github.event.workflow_run.id github.event.workflow_run.pull_requests github.event.workflow_run.run_attempt " ]; then
  ok "re-run workflow reads only workflow_run id, run_attempt, conclusion, head_sha and PR numbers"
else
  bad "re-run workflow reads other event fields: $fields"
fi
check "the PR numbers are taken as numbers only, not as names" grep -Fq 'pull_requests.*.number' "$RERUN"
check "only PRs that target this repository are counted" bash -c "grep -Fq 'pull_requests.*.base.repo.id' '$RERUN' && grep -Fq 'github.repository_id' '$RERUN'"
check_not "re-run uses no --failed flag" grep -Fq -e '--failed' "$TMP/rerun.sh"
check_not "no event field is interpolated into a run block" bash -c "
  awk '/^ +run:/ { r = 1 } r && /\\\$\\{\\{/ { print; bad = 1 } END { exit !bad }' '$RERUN'"

# ---------------------------------------------------------------------------------------------
# macos-tests.yml
# ---------------------------------------------------------------------------------------------
check "job name is still 'Swift and hook tests'" grep -qx '    name: Swift and hook tests' "$MACOS"
check "job id is still 'test'" grep -qx '  test:' "$MACOS"
check "job runs on macos-26" grep -qx '    runs-on: macos-26' "$MACOS"
check "job timeout is still 45 minutes" grep -qx '    timeout-minutes: 45' "$MACOS"
check "workflow permissions are still contents: read only" bash -c "awk '/^permissions:/ { p = 1; next } p && /^  / { print; next } p { exit }' '$MACOS' | grep -qx '  contents: read'"
check "triggers: pull_request and push on main, and a nightly schedule" \
  bash -c "grep -q '^  pull_request:' '$MACOS' && grep -q '^  push:' '$MACOS' && grep -q '^  schedule:' '$MACOS' && grep -Eq 'cron: \"[0-9*/, -]+ [0-9*/, -]+ [*] [*] [*]\"' '$MACOS'"
check "scheduled runs get their own concurrency group" grep -Fq "github.event_name == 'schedule' && 'nightly'" "$MACOS"
check "first step prints swift and Xcode versions" bash -c "
  step_first=\$(awk '/^  test:/ { t = 1 } t && /^    steps:/ { s = 1; next } s && /^      - / { print NR; exit }' '$MACOS')
  checkout=\$(awk '/^  test:/ { t = 1 } t && /actions\/checkout@/ { print NR; exit }' '$MACOS')
  swiftv=\$(awk '/^  test:/ { t = 1 } t && /swift --version/ { print NR; exit }' '$MACOS')
  xcodev=\$(awk '/^  test:/ { t = 1 } t && /xcodebuild -version/ { print NR; exit }' '$MACOS')
  [ -n \"\$swiftv\" ] && [ -n \"\$xcodev\" ] && [ \"\$swiftv\" -lt \"\$checkout\" ] && [ \"\$xcodev\" -lt \"\$checkout\" ] && [ \"\$swiftv\" -gt \"\$step_first\" ]"
check "checkout still does not persist credentials" grep -qx '          persist-credentials: false' "$MACOS"

# The docs-only fast path. The suite job is skipped, never removed, so the required check name still
# reports; it must also run whenever the decision job did not succeed.
check "the suite job needs the 'changes' job" grep -qx '    needs: changes' "$MACOS"
# The evaluator knows only the names the real expression uses, and rejects any other function (for
# example success()) instead of guessing its meaning. A rewrite that uses another status function
# must extend the evaluator and the table together.
# Evaluate the suite job's real `if:` against a table. The expression is translated to Python with a
# fixed set of names, so any name or function it does not know fails the run instead of passing.
if_line="$(sed -n 's/^    if: \${{ \(.*\) }}$/\1/p' "$MACOS")"
check "the suite job has one 'if:' expression" test -n "$if_line"
# cond_runs RESULT CODE EVENT CANCELLED: prints 1 when the suite job would run.
cond_runs() {
  python3 -I -c '
import re, sys
expr, result, code, event, cancelled = sys.argv[1:6]
py = expr.replace("&&", " and ").replace("||", " or ")
py = py.replace("!cancelled()", "(not cancelled)")
py = re.sub(r"!(?!=)", " not ", py)
py = py.replace("github.event_name", "event").replace("needs.changes.result", "result").replace("needs.changes.outputs.code", "code")
left = re.sub(r"\x27[^\x27]*\x27|\b(and|or|not|result|code|event|cancelled)\b|!=|==|[()\s]", "", py)
if left:
    sys.exit("unknown token " + left + " in: " + py)
print(1 if eval(py, {"__builtins__": {}}, {"result": result, "code": code, "event": event, "cancelled": cancelled == "1"}) else 0)
' "$if_line" "$1" "$2" "$3" "$4"
}
# result code event cancelled expected description
while IFS='|' read -r r c e x want desc; do
  got="$(cond_runs "$r" "$c" "$e" "$x" 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "suite job condition: $desc"; else bad "suite job condition: $desc (wanted $want, got: $got)"; fi
done <<'TABLE'
success|true|pull_request|0|1|a PR with code=true runs
success|false|pull_request|0|0|a docs-only PR skips
success||pull_request|0|1|a PR whose 'changes' gave an empty output runs
failure||pull_request|0|1|a PR whose 'changes' failed runs
failure|false|pull_request|0|1|a PR whose 'changes' failed runs even if a stale output says code=false
cancelled||pull_request|0|1|a PR whose 'changes' was cancelled runs
skipped||pull_request|0|1|a PR whose 'changes' was skipped runs
success|false|push|0|1|a push with code=false still runs
success|true|push|0|1|a push with code=true runs
failure||push|0|1|a push whose 'changes' failed runs
success|false|schedule|0|1|the nightly run with code=false still runs
success|true|pull_request|1|0|a cancelled workflow does not start the suite
TABLE
check_not "the trigger has no paths filter (a filtered-out required check stays pending)" \
  grep -Eq '^ +(paths|paths-ignore):' "$MACOS"
check "'changes' runs on Linux, not a macOS runner" bash -c "awk '/^  changes:/ { c = 1 } c && /runs-on:/ { print; exit }' '$MACOS' | grep -qx '    runs-on: ubuntu-latest'"
check "there is no merge_group trigger (the merge queue is not available)" bash -c "! grep -q 'merge_group' '$MACOS'"

# Run the real 'Decide' step as GitHub runs it, in throwaway repos.
extract_run "$MACOS" "Decide" > "$TMP/decide.sh"
check "the 'Decide' step has a script" test -s "$TMP/decide.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
# decide_in DIR EVENT: leaves the step's exit code in decide_rc and its output file in decide_out.
decide_in() {
  decide_rc=0
  : > "$TMP/decide.out"
  (cd "$1" && EVENT_NAME="$2" GITHUB_OUTPUT="$TMP/decide.out" bash --noprofile --norc -eo pipefail "$TMP/decide.sh") >/dev/null 2>&1 || decide_rc=$?
  decide_out="$(cat "$TMP/decide.out")"
}
pr="$TMP/decide-repo"
git init -q -b main "$pr"
mkdir -p "$pr/scripts" "$pr/Sources" "$pr/docs"
cp "$ROOT/scripts/ci-changes.sh" "$pr/scripts/ci-changes.sh"
echo a > "$pr/Sources/a.swift"; echo d > "$pr/docs/TODO.md"; echo r > "$pr/README.md"
git -C "$pr" add -A
git -C "$pr" commit -q -m base
# make_merge FILE: a PR branch that edits FILE, merged into main with a merge commit, as the
# pull_request checkout is.
make_merge() {
  git -C "$pr" checkout -q -B main "$base_sha"
  git -C "$pr" checkout -q -B pr
  echo change >> "$pr/$1"
  git -C "$pr" commit -q -am pr
  git -C "$pr" checkout -q main
  git -C "$pr" commit -q --allow-empty -m "main moved"
  git -C "$pr" merge -q --no-ff -m merge pr
}
base_sha="$(git -C "$pr" rev-parse HEAD)"
make_merge docs/TODO.md
decide_in "$pr" pull_request
check "Decide: a docs-only PR merge commit gives code=false" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=false' ]"
make_merge README.md
decide_in "$pr" pull_request
check "Decide: a README PR merge commit gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
make_merge Sources/a.swift
decide_in "$pr" pull_request
check "Decide: a code PR merge commit gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
for ev in push schedule; do
  make_merge docs/TODO.md
  decide_in "$pr" "$ev"
  check "Decide: a docs-only change on a $ev event still gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
done
git -C "$pr" checkout -q -B main "$base_sha"
echo more >> "$pr/docs/TODO.md"; git -C "$pr" commit -q -am "plain commit"
decide_in "$pr" pull_request
check "Decide: a checkout that is not a merge commit gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
nogit="$TMP/decide-nogit"
mkdir -p "$nogit"
decide_in "$nogit" pull_request
check "Decide: no git checkout gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
broken="$TMP/decide-broken"
make_merge docs/TODO.md
cp -R "$pr" "$broken"
printf '#!/usr/bin/env bash\nexit 1\n' > "$broken/scripts/ci-changes.sh"
decide_in "$broken" pull_request
check "Decide: a failing ci-changes.sh fails the step with no output, so the suite job runs" bash -c "[ '$decide_rc' != 0 ] && [ -z '$decide_out' ]"

run_block="$(step_block "$MACOS" "Run tests")"
check "'Run tests' has its 25 minute limit" grep -qx '        timeout-minutes: 25' <<<"$run_block"
# A late hang must meet the run guard before the step limit, or the guard's report never reaches the
# log: the limit leaves 20 minutes of run plus the guard's default silence limit.
# outlasts_guard STEP_BLOCK GUARD_SCRIPT
outlasts_guard() {
  local step_min guard_s
  step_min="$(sed -n 's/^        timeout-minutes: \([0-9][0-9]*\)$/\1/p' <<<"$1")"
  guard_s="$(sed -n 's/^limit="${BELLHOP_TEST_HANG_SECONDS-\([0-9][0-9]*\)}"$/\1/p' "$2")"
  [ -n "$step_min" ] && [ -n "$guard_s" ] && [ $((step_min * 60)) -ge $((20 * 60 + guard_s)) ]
}
check "'Run tests' outlasts a 20 minute run plus the run guard's silence limit" \
  outlasts_guard "$run_block" "$ROOT/scripts/hang-guard.sh"
check_not "a 15 minute 'Run tests' limit would cut off the run guard's report" \
  outlasts_guard "$(sed 's/^        timeout-minutes: 25$/        timeout-minutes: 15/' <<<"$run_block")" "$ROOT/scripts/hang-guard.sh"
check "'Run tests' runs under bash (pipefail), so tee does not hide a failure" grep -qx '        shell: bash' <<<"$run_block"
check "'Release build has no warnings' keeps its limit and command" bash -c "
  step_block() { awk -v want='- name: Release build has no warnings' 'index(\$0, want) { f = 1; print; next } f && /^ +- (name|uses):/ { exit } f { print }' '$MACOS'; }
  step_block | grep -q 'timeout-minutes: 10' && step_block | grep -q 'swift build -c release'"

# Run the real command line with a fake scripts/test.sh, as GitHub runs a `shell: bash` step.
test_cmd="$(sed -n 's/^        run: \(scripts\/test\.sh .*\)$/\1/p' <<<"$run_block")"
check "'Run tests' invokes scripts/test.sh with no arguments and tees the log" \
  bash -c "[ \"\$1\" = 'scripts/test.sh 2>&1 | tee \"\$RUNNER_TEMP/test.log\"' ]" _ "$test_cmd"
for exit_code in 0 3; do
  work="$TMP/macos-$exit_code"
  mkdir -p "$work/scripts" "$work/rt"
  printf '#!/usr/bin/env bash\necho "Test run with 5 tests passed"\necho "recorded an issue"\nexit %s\n' "$exit_code" > "$work/scripts/test.sh"
  chmod +x "$work/scripts/test.sh"
  rc=0
  (cd "$work" && RUNNER_TEMP="$work/rt" bash --noprofile --norc -eo pipefail -c "$test_cmd") >/dev/null 2>&1 || rc=$?
  if [ "$exit_code" -eq 0 ]; then
    if [ "$rc" -eq 0 ] && grep -q 'Test run with' "$work/rt/test.log"; then ok "passing tests: step passes and the log is written"; else bad "passing tests: exit $rc"; fi
  else
    if [ "$rc" -ne 0 ] && grep -q 'recorded an issue' "$work/rt/test.log"; then ok "failing tests: step fails and the log is written"; else bad "failing tests: exit $rc"; fi
  fi
done
# Why `shell: bash` matters: without pipefail the same line would pass over a failing script.
rc=0
(cd "$TMP/macos-3" && RUNNER_TEMP="$TMP/macos-3/rt" bash --noprofile --norc -e -c "$test_cmd") >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then ok "control: without pipefail the failure would be hidden (hence shell: bash)"; else bad "control: expected a hidden failure without pipefail"; fi

# The failure summary step.
extract_run "$MACOS" "Failure summary" > "$TMP/summary.sh"
check "failure summary step was extracted" test -s "$TMP/summary.sh"
check "failure summary and upload run only on failure" bash -c "
  step_block() { awk -v want=\"- name: \$1\" 'index(\$0, want) { f = 1; print; next } f && /^ +- (name|uses):/ { exit } f { print }' '$MACOS'; }
  step_block 'Failure summary' | grep -qx '        if: failure()' && step_block 'Upload logs' | grep -qx '        if: failure()'"
work="$TMP/summary"
mkdir -p "$work/rt"
printf '%s\n' 'noise line' '✘ Test foo() recorded an issue at A.swift:1' '✘ Test run with 5 tests in 2 suites failed after 1.0 seconds with 1 issue.' 'FAIL - hook stage broke' 'not ok 3 - relaunch' '  indented FAIL is noise' 'more noise' > "$work/rt/test.log"
RUNNER_TEMP="$work/rt" GITHUB_STEP_SUMMARY="$work/summary.md" bash -eo pipefail "$TMP/summary.sh"
if grep -q 'recorded an issue' "$work/summary.md" && grep -q 'Test run with' "$work/summary.md" \
   && grep -q '^FAIL - hook stage broke' "$work/summary.md" && grep -q 'not ok 3' "$work/summary.md" \
   && ! grep -q 'noise line' "$work/summary.md" && ! grep -q 'more noise' "$work/summary.md" && ! grep -q 'indented FAIL' "$work/summary.md"; then
  ok "summary keeps the failure lines (Swift issues, totals, FAIL, not ok) and drops the rest"
else
  bad "summary content is wrong: $(cat "$work/summary.md")"
fi
# The cap: a flood of failure lines is cut to 100.
for i in $(seq 1 250); do echo "FAIL - line $i"; done > "$work/rt/test.log"
RUNNER_TEMP="$work/rt" GITHUB_STEP_SUMMARY="$work/summary-cap.md" bash -eo pipefail "$TMP/summary.sh"
if [ "$(grep -c '^FAIL' "$work/summary-cap.md")" -eq 100 ]; then ok "summary is capped at 100 failure lines"; else bad "summary cap: $(grep -c '^FAIL' "$work/summary-cap.md") lines"; fi
rm -f "$work/rt/test.log" "$work/summary.md"
rc=0
RUNNER_TEMP="$work/rt" GITHUB_STEP_SUMMARY="$work/summary.md" bash -eo pipefail "$TMP/summary.sh" || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$work/summary.md" ]; then ok "summary step copes with a missing log"; else bad "summary step failed without a log (exit $rc)"; fi
printf 'quiet\n' > "$work/rt/test.log"
rc=0
RUNNER_TEMP="$work/rt" GITHUB_STEP_SUMMARY="$work/summary2.md" bash -eo pipefail "$TMP/summary.sh" || rc=$?
if [ "$rc" -eq 0 ]; then ok "summary step copes with a log that has no failure lines (grep exits 1)"; else bad "summary step failed on a log with no matches (exit $rc)"; fi

upload="$(step_block "$MACOS" "Upload logs")"
check "artifact upload is pinned by a full commit SHA with a version comment" grep -Eq 'uses: actions/upload-artifact@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$upload"
check "artifact upload covers the test log and the release-build log" bash -c "
  grep -q 'runner.temp }}/test.log' <<<\"\$1\" && grep -q 'runner.temp }}/release-build.log' <<<\"\$1\"" _ "$upload"
check "artifact name includes the run attempt" grep -Fq 'github.run_attempt' <<<"$upload"

# ---------------------------------------------------------------------------------------------
# Every workflow: pins
# ---------------------------------------------------------------------------------------------
unpinned="$(grep -hE '^ *-? *uses: ' "$WF"/*.yml | grep -vE 'uses: [^@ ]+@[0-9a-f]{40}( |$)' || true)"
if [ -z "$unpinned" ]; then ok "every action in every workflow is pinned by a 40-character SHA"; else bad "unpinned actions: $unpinned"; fi
check_not "no workflow pipes a download into a shell" grep -Eq 'curl[^|]*\|[[:space:]]*(ba)?sh' "$WF"/*.yml

# ---------------------------------------------------------------------------------------------
# lint.yml and dependabot.yml
# ---------------------------------------------------------------------------------------------
check_not "lint job is not named like the required macOS check" grep -Eq '^ *name: Swift and hook tests' "$LINT"
check "lint job runs on ubuntu-latest with read-only contents" bash -c "grep -qx '    runs-on: ubuntu-latest' '$LINT' && awk '/^permissions:/ { p = 1; next } p && /^  / { print; next } p { exit }' '$LINT' | grep -qx '  contents: read'"
check "lint triggers on pull_request and push to main" bash -c "grep -q '^  pull_request:' '$LINT' && grep -q '^  push:' '$LINT'"
mac_sha="$(grep -o 'actions/checkout@[0-9a-f]\{40\}' "$MACOS" | head -1)"
check "lint pins checkout to the same SHA as the macOS workflow" bash -c "[ -n '$mac_sha' ] && grep -q '$mac_sha' '$LINT'"
check "lint checkout does not persist credentials" grep -qx '          persist-credentials: false' "$LINT"
check "lint downloads are verified with sha256sum -c" bash -c "[ \"\$(grep -c 'sha256sum -c' '$LINT')\" -eq 2 ]"
check "lint runs actionlint, check-banned and the new tests" bash -c "grep -qx '        run: actionlint' '$LINT' && grep -q 'scripts/check-banned.sh' '$LINT' && grep -q 'scripts/test-check-banned.sh' '$LINT' && grep -q 'scripts/test-ci-workflows.sh' '$LINT'"
for lint_step in actionlint "Banned content" "Tests of the checks"; do
  check "lint step '$lint_step' runs even if an earlier step failed (so each reports on its own)" bash -c "
    step_block() { awk -v want=\"- name: \$1\" 'index(\$0, want) { f = 1; print; next } f && /^ +- (name|uses):/ { exit } f { print }' '$LINT'; }
    step_block \"\$1\" | grep -qxF '        if: \${{ !cancelled() }}'" _ "$lint_step"
done
check "dependabot watches github-actions weekly" bash -c "grep -q 'package-ecosystem: github-actions' '$ROOT/.github/dependabot.yml' && grep -q 'interval: weekly' '$ROOT/.github/dependabot.yml'"

# The lint job shellchecks every script, with no exemptions, and that step is run for real when the
# installed shellcheck is the version the job pins (another version may report different warnings).
extract_run "$LINT" "shellcheck" > "$TMP/lint-shellcheck.sh"
check "lint shellcheck step checks every scripts/*.sh at severity warning" grep -qx 'shellcheck --severity=warning scripts/\*\.sh' "$TMP/lint-shellcheck.sh"
check_not "lint shellcheck step exempts no script" grep -Eq 'continue|test-hook|exclude|--exclude|disable' "$TMP/lint-shellcheck.sh"
pinned="$(sed -n 's/^ *SHELLCHECK_VERSION: //p' "$LINT")"
have=""
if command -v shellcheck >/dev/null 2>&1; then have="v$(shellcheck --version | sed -n 's/^version: //p')"; fi
if [ -z "$have" ]; then
  skip "shellcheck is not installed: the lint step's own run is the check"
elif [ "$have" != "$pinned" ]; then
  skip "shellcheck is $have but the lint job pins $pinned: the lint step's own run is the check"
else
  rc=0
  mkdir -p "$TMP/home"
  # A throwaway HOME so a personal ~/.shellcheckrc or SHELLCHECK_OPTS cannot change the result.
  (cd "$ROOT" && env -u SHELLCHECK_OPTS HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home" bash -e "$TMP/lint-shellcheck.sh") >"$TMP/shellcheck.out" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then ok "the lint job's shellcheck step passes on this tree"; else bad "the lint job's shellcheck step fails"; sed 's/^/       /' "$TMP/shellcheck.out"; fi
fi

echo "ci workflow tests: $PASS passed, $FAIL failed, $SKIPPED skipped"
[ "$FAIL" -eq 0 ]
