#!/usr/bin/env bash
# Tests of the GitHub workflows. The re-run step uses fixture API responses through a fake gh.
#   scripts/test-ci-workflows.sh
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WF="$ROOT/.github/workflows"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Needs only what every Mac and the hosted runner have; jq and shellcheck are optional. A missing tool
# turns its checks into counted SKIP lines, never a silent pass. No HOME, no network.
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

# job_block <workflow file> <job id>: the job's own lines, up to the next job.
job_block() {
  awk -v want="  $2:" '
    $0 == want { found = 1; print; next }
    found && /^  [A-Za-z0-9_-]+:/ { exit }
    found { print }
  ' "$1"
}

RERUN="$WF/rerun-runner-loss.yml"
MACOS="$WF/macos-tests.yml"
LINT="$WF/lint.yml"
RERUN_STEP="Detect runner loss and re-run"

# ---- Fixtures ----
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
# is a real failure, so a lost job beside it must not trigger a re-run (720).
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

# jobs_file RUN JOB...: a jobs answer holding these job objects.
jobs_file() {
  local run="$1" sep="" j
  shift
  {
    printf '{"total_count":%s,"jobs":[' "$#"
    for j in "$@"; do printf '%s%s' "$sep" "$j"; sep=","; done
    printf ']}\n'
  } > "$FIX/jobs-$run.json"
}
# job ID NAME CONCLUSION STEPS: STEPS is 1 for a job that ran a step and 0 for one that never got a runner.
job() {
  local steps='[]'
  [ "$4" = 0 ] || steps='[{"name":"Set up job","number":1}]'
  printf '{"id":%s,"status":"completed","conclusion":"%s","name":"%s","steps":%s}' "$1" "$3" "$2" "$steps"
}
gate="Swift and hook tests"
# 1000: a part lost. 1100: a part failed. 1200: both. 1300: lost, plus one that ran and timed out.
# 1400: lost, plus a failed job named almost like the gate. 1500: the gate itself lost.
jobs_file 1000 "$(job 10001 'Swift tests' cancelled 0)" "$(job 10002 'Hook, script and release checks' success 1)" "$(job 10003 "$gate" failure 1)"
jobs_file 1100 "$(job 11001 'Swift tests' failure 1)" "$(job 11002 'Hook, script and release checks' success 1)" "$(job 11003 "$gate" failure 1)"
jobs_file 1200 "$(job 12001 'Swift tests' cancelled 0)" "$(job 12002 'Hook, script and release checks' failure 1)" "$(job 12003 "$gate" failure 1)"
jobs_file 1300 "$(job 13001 'Swift tests' cancelled 0)" "$(job 13002 'Hook, script and release checks' timed_out 1)" "$(job 13003 "$gate" failure 1)"
jobs_file 1400 "$(job 14001 'Swift tests' cancelled 0)" "$(job 14002 "$gate (extra)" failure 1)"
jobs_file 1500 "$(job 15001 'Swift tests' success 1)" "$(job 15003 "$gate" cancelled 0)"
for lost_id in 10001 12001 13001 14001 15003; do cp "$FIX/ann-4001.json" "$FIX/ann-$lost_id.json"; done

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
  "api repos/"*"/actions/workflows/"*"/runs?event=push&branch=main&per_page=20")
    id="${2#*/workflows/}"; id="${id%%/*}"
    [ -f "$FAKE_GH_FIX/runs-$id.json" ] || { echo "gh: HTTP 502" >&2; exit 1; }
    cat "$FAKE_GH_FIX/runs-$id.json" ;;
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

# ---- The re-run script: behaviour ----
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
# The triggering run's event and number, and its workflow's id (the run list fixture's name).
RUN_EVENT=pull_request
RUN_NUMBER=100
WORKFLOW_ID=555
# Every bash and locale must behave the same: /bin/bash 3.2 can match uppercase with [0-9a-f] under
# en_US.UTF-8. Skipping 3.2 on Linux is fine, because rerun-runner-loss.yml runs on ubuntu-latest.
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
        RUN_EVENT="$RUN_EVENT" RUN_NUMBER="$RUN_NUMBER" WORKFLOW_ID="$WORKFLOW_ID" \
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
     && grep -qx "run rerun $2 --failed" <<<"$CALLS"; then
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

expect_rerun    "runner loss (real fixture) is re-run, once, only what did not pass" 48102795418 1
expect_rerun    "runner loss on attempt 2 is re-run again" 48102795418 2
expect_no_calls "attempt 3 is never re-run (the bound)" 48102795418 3 failure
expect_no_calls "attempt 7 is never re-run" 48102795418 7 failure
expect_no_rerun "a real test failure (real fixture) is not re-run" 48094183612 1 failure
expect_no_rerun "zero steps without the runner-loss note is not re-run" 300 1 failure
expect_no_rerun "a job that ran steps is not re-run even if a note has the phrase" 400 1 failure
expect_no_rerun "a skipped job with the phrase is not re-run" 600 1 failure
expect_no_rerun "a run with a job that ran and failed is not re-run (mixed case)" 700 1 failure
if grep -q '::notice::' "$TMP/rerun.out"; then ok "the mixed case is reported with a notice"; else bad "no notice for the mixed case: $(cat "$TMP/rerun.out")"; fi
expect_rerun    "a zero-step job that timed out, with the runner-loss note, is re-run" 710 1
expect_no_rerun "a job that ran steps and timed out blocks the re-run, even beside a lost job" 720 1 failure
if grep -q '::notice::' "$TMP/rerun.out"; then ok "the timed-out mixed case is reported with a notice"; else bad "no notice for the timed-out mixed case: $(cat "$TMP/rerun.out")"; fi
expect_rerun    "runner loss on the second page of jobs is found" 701 1
expect_rerun    "the phrase on the second page of annotations is found" 800 1
expect_rerun    "a job object without a steps key counts as zero steps" 900 1
expect_rerun    "a part that lost its runner is re-run, although the gate ran steps and failed" 1000 1
expect_no_rerun "a part that ran and failed, with the failed gate, is not re-run" 1100 1 failure
expect_no_rerun "a really failed part blocks the re-run of a lost one" 1200 1 failure
expect_no_rerun "a part that ran and timed out blocks the re-run of a lost one" 1300 1 failure
expect_no_rerun "only the gate's exact name is left out of the real failures" 1400 1 failure
expect_rerun    "a gate that lost its own runner is re-run" 1500 1
expect_no_calls "a successful run is ignored" 48102795418 1 success
expect_no_calls "a cancelled run is ignored" 48102795418 1 cancelled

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

# Push runs: re-run only the newest, because a re-run of an older one would arrive last in the shared
# concurrency group and cancel a newer commit's pending run.
PRS='[]'; SHA="$HEAD_A"; RUN_EVENT=push
# run_list NUMBER...: the push run list, newest first, as the API returns it.
run_list() {
  local n body=""
  for n in "$@"; do body="$body${body:+,}{\"run_number\":$n,\"event\":\"push\",\"head_branch\":\"main\"}"; done
  echo "{\"total_count\":$#,\"workflow_runs\":[$body]}" > "$FIX/runs-$WORKFLOW_ID.json"
}
run_list 100 99
expect_rerun    "the newest push run that lost its runner is re-run" 48102795418 1
if grep -qx 'api repos/HMetcalfeW/bellhop/actions/workflows/555/runs?event=push&branch=main&per_page=20' <<<"$CALLS"; then
  ok "the push rule lists this workflow's push runs on main"
else
  bad "no push run list: $CALLS"
fi
run_list 101 100 99
expect_no_rerun "an older push run with a newer one is not re-run" 48102795418 1 failure
if grep -q '::notice::A newer push run' "$TMP/rerun.out"; then ok "the older push run is reported with a notice"; else bad "no notice: $(cat "$TMP/rerun.out")"; fi
run_list 99 100 101
expect_no_rerun "a newer push run is found wherever it is in the list" 48102795418 1 failure
# expect_lookup_failure DESCRIPTION: the step fails and nothing is re-run.
expect_lookup_failure() {
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && ! grep -q '^run rerun' <<<"$CALLS" && grep -q '/runs?event=push' <<<"$CALLS" \
     && grep -q '::error::' "$TMP/rerun.out"; then
    ok "$1"
  else
    bad "$1 (exit $RC, calls: $CALLS, output: $(cat "$TMP/rerun.out"))"
  fi
}
rm "$FIX/runs-$WORKFLOW_ID.json"
expect_lookup_failure "a failed push run lookup fails the step and re-runs nothing"
for bad_list in '' 'not json' '[]' '{}' '{"message":"Not Found"}' '{"workflow_runs":null}' '{"workflow_runs":{}}' \
  '{"workflow_runs":[]}' '{"workflow_runs":[1]}' '{"workflow_runs":[{}]}' '{"workflow_runs":[{"run_number":"101"}]}' \
  '{"workflow_runs":[{"run_number":100},{"run_number":null}]}' '{"workflow_runs":[{"run_number":100.5}]}' \
  '{"workflow_runs":[{"run_number":99}]}' '{"workflow_runs":[{"run_number":100}]}{"workflow_runs":[{"run_number":100}]}'; do
  printf '%s' "$bad_list" > "$FIX/runs-$WORKFLOW_ID.json"
  expect_lookup_failure "a malformed or stale push run list fails closed: '$bad_list'"
done
run_list 101 100
for event in pull_request schedule; do
  RUN_EVENT="$event"
  expect_rerun "a $event run is re-run whatever push runs exist" 48102795418 1
  if ! grep -q '/runs?event=push' <<<"$CALLS"; then ok "a $event run lists no push runs"; else bad "$event run listed push runs: $CALLS"; fi
done
RUN_EVENT=push
expect_no_rerun "a superseded push run with no runner loss is left alone" 48094183612 1 failure
if ! grep -q '/runs?event=push' <<<"$CALLS"; then ok "no run list unless the run would be re-run"; else bad "listed runs for a real failure: $CALLS"; fi
for bad_event in '' 'Push' 'push; touch '"$CANARY" '$(touch '"$CANARY"')' 'workflow_dispatch' 'push pull_request' '*'; do
  RUN_EVENT="$bad_event"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ] && [ ! -e "$CANARY" ]; then ok "bad run event is rejected: '${bad_event%%$CANARY*}'"; else bad "bad run event accepted: '$bad_event' (exit $RC, calls: $CALLS)"; fi
done
RUN_EVENT=push
for bad_number in '' 'x' '1 2' '-5' '1.5' "1; touch $CANARY"; do
  RUN_NUMBER="$bad_number"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ] && [ ! -e "$CANARY" ]; then ok "bad run number is rejected: '${bad_number%%$CANARY*}'"; else bad "bad run number accepted: '$bad_number' (exit $RC, calls: $CALLS)"; fi
  RUN_NUMBER=100
  WORKFLOW_ID="$bad_number"
  run_rerun 48102795418 1 failure
  if [ "$RC" -ne 0 ] && [ -z "$CALLS" ] && [ ! -e "$CANARY" ]; then ok "bad workflow id is rejected: '${bad_number%%$CANARY*}'"; else bad "bad workflow id accepted: '$bad_number' (exit $RC, calls: $CALLS)"; fi
  WORKFLOW_ID=555
done
RUN_EVENT=pull_request

run_rerun 999 1 failure
if [ "$RC" -ne 0 ] && ! grep -q '^run rerun' <<<"$CALLS"; then
  ok "an API error fails the step and re-runs nothing"
else
  bad "an API error was swallowed (exit $RC, calls: $CALLS)"
fi

else
  skip "jq is not installed: the re-run script's behaviour tests (about 80 checks) did not run"
fi

# ---- The re-run workflow: the security model, by shape ----
check "re-run workflow triggers on workflow_run of 'macOS tests', completed" \
  bash -c "grep -q '^  workflow_run:' '$RERUN' && grep -q 'workflows: \[\"macOS tests\"\]' '$RERUN' && grep -q 'types: \[completed\]' '$RERUN'"
check "'macOS tests' is the name of the workflow it watches" grep -qx 'name: macOS tests' "$MACOS"
# The re-run script is run here on its own, so only this line shows which runs ever reach it: a failed
# run on attempt 1 or 2. It is pinned as text because gha_if evaluates no ordering comparison.
check "the re-run job starts only for a failed run on attempt 1 or 2" \
  grep -qxF "    if: github.event.workflow_run.conclusion == 'failure' && github.event.workflow_run.run_attempt < 3" \
  <<<"$(job_block "$RERUN" rerun)"
check_not "re-run workflow has no pull_request trigger" grep -Eq '^  pull_request(_target)?:' "$RERUN"
check_not "re-run workflow checks nothing out" grep -Eq 'actions/checkout|git (clone|fetch|checkout)' "$RERUN"
check_not "re-run workflow uses no action at all" grep -Eq '^ *- *uses:|^ *uses:' "$RERUN"
check_not "re-run script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/rerun.sh"
check_not "re-run script has no bracket range (locale-collated in bash 3.2): explicit character lists only" grep -Eq '\[!?\^?[^]]*[0-9A-Za-z]-[0-9A-Za-z]' "$TMP/rerun.sh"
check "the job the re-run script leaves out is the required job of macOS tests, by its exact name" \
  grep -Fq "select(.name != \"$(job_block "$MACOS" test | sed -n 's/^    name: //p')\")" "$TMP/rerun.sh"
check_not "re-run script never evals or sources" grep -Eq '(^|[^a-z_])(eval|source)[[:space:]]|^\. ' "$TMP/rerun.sh"
perms="$(awk '/^permissions:/ { p = 1; next } p && /^  [a-z-]+:/ { print; next } p { exit }' "$RERUN" | sed 's/^ *//' | sort | tr '\n' ' ')"
if [ "$perms" = "actions: write checks: read pull-requests: read " ]; then ok "re-run permissions are exactly actions: write, checks: read, pull-requests: read"; else bad "re-run permissions are: $perms"; fi
check_not "re-run job sets no wider permissions of its own" bash -c "sed -n '/^jobs:/,\$p' '$RERUN' | grep -q 'permissions:'"
# The only event data in the workflow are the fields below, passed through env (never branch names or titles).
fields="$(grep -o 'github\.event\.[A-Za-z_.]*' "$RERUN" | sed 's/\.$//' | sort -u | tr '\n' ' ')"
if [ "$fields" = "github.event.workflow_run.conclusion github.event.workflow_run.event github.event.workflow_run.head_sha github.event.workflow_run.id github.event.workflow_run.pull_requests github.event.workflow_run.run_attempt github.event.workflow_run.run_number github.event.workflow_run.workflow_id " ]; then
  ok "re-run workflow reads only workflow_run ids and numbers, event, conclusion, head_sha and PR numbers"
else
  bad "re-run workflow reads other event fields: $fields"
fi
check "the PR numbers are taken as numbers only, not as names" grep -Fq 'pull_requests.*.number' "$RERUN"
check "only PRs that target this repository are counted" bash -c "grep -Fq 'pull_requests.*.base.repo.id' '$RERUN' && grep -Fq 'github.repository_id' '$RERUN'"
rerun_step="$(step_block "$RERUN" "$RERUN_STEP")"
check "the run event is passed through env" grep -qxF '          RUN_EVENT: ${{ github.event.workflow_run.event }}' <<<"$rerun_step"
check "the run number is passed through env" grep -qxF '          RUN_NUMBER: ${{ github.event.workflow_run.run_number }}' <<<"$rerun_step"
check "the workflow id is passed through env" grep -qxF '          WORKFLOW_ID: ${{ github.event.workflow_run.workflow_id }}' <<<"$rerun_step"
check "the re-run command takes only the jobs that did not pass (--failed)" grep -qx ' *gh run rerun "$RUN_ID" --failed' "$TMP/rerun.sh"
check_not "no event field is interpolated into a run block" bash -c "
  awk '/^ +run:/ { r = 1 } r && /\\\$\\{\\{/ { print; bad = 1 } END { exit !bad }' '$RERUN'"

# ---- Required checks ----
for workflow in "$MACOS" "$LINT"; do
  pr_trigger="$(awk '
    /^on:$/ { events = 1; next }
    events && /^[^ #]/ { exit }
    events && /^  pull_request:/ { pr = 1; print; next }
    pr && /^  [^ #]/ { exit }
    pr && /^ +[^ #]/ { print }
  ' "$workflow")"
  check "${workflow##*/} runs on every pull request to main" \
    test "$pr_trigger" = $'  pull_request:\n    branches: [main]'
  permissions="$(awk '
    /^permissions:$/ { perms = 1; next }
    perms && /^[^ #]/ { exit }
    perms && /^ +[^ #]/ { print }
  ' "$workflow")"
  check "${workflow##*/} grants read-only contents and no other permissions" \
    test "$permissions" = '  contents: read'
  if [ "$workflow" = "$MACOS" ]; then
    job_id='test'
    job_name='Swift and hook tests'
  else
    job_id='lint'
    job_name='Static checks'
  fi
  job_keys="$(awk -v header="  $job_id:" '
    /^jobs:$/ { jobs = 1; next }
    jobs && /^[^ #]/ { exit }
    jobs && $0 == header { required = 1; next }
    required && /^  [^ #]/ { exit }
    required && /^    [^ #]/ { print }
  ' "$workflow")"
  check "${workflow##*/} keeps the required job name '$job_name'" \
    grep -qxF "    name: $job_name" <<<"$job_keys"
  # The one exception: 'Swift and hook tests' alone needs `changes` and the macOS jobs and carries a
  # single-line `if:`, whose behaviour the tables further down pin.
  if [ "$workflow" = "$MACOS" ]; then
    job_keys="$(grep -vxE '    needs: \[changes, parts\]|    if: \$\{\{ .* \}\}' <<<"$job_keys")"
  fi
  check_not "'$job_name' has no job conditions, dependencies, matrix or permission overrides beyond the documented ones" \
    grep -Eq '^    (if|needs|strategy|continue-on-error|permissions):' <<<"$job_keys"
done

if [ "$HAVE_JQ" = 1 ]; then
  check "required status checks are exactly the two GitHub Actions job names" jq -es '
    . == [{checks:[
      {context:"Swift and hook tests", app_id:15368},
      {context:"Static checks", app_id:15368}
    ]}]
  ' "$ROOT/.github/required-status-checks.json"
else
  skip "jq is not installed: required status checks JSON was not validated"
fi

# ---- macos-tests.yml ----
parts_job="$(job_block "$MACOS" parts)"
gate_job="$(job_block "$MACOS" test | grep -v '^ *#')"
check "the parts job takes its runner from the matrix" grep -qxF '    runs-on: ${{ matrix.runner }}' <<<"$parts_job"
check "the parts job timeout is 60 minutes" grep -qx '    timeout-minutes: 60' <<<"$parts_job"
check "only the parts job uses macOS runners" \
  test "$(grep '^    runs-on:' "$MACOS" | grep -vxc '    runs-on: ubuntu-latest')" -eq 1
check "triggers include push and the nightly schedule" \
  bash -c "grep -q '^  push:' '$MACOS' && grep -q '^  schedule:' '$MACOS' && grep -Eq 'cron: \"[0-9*/, -]+ [0-9*/, -]+ [*] [*] [*]\"' '$MACOS'"
check "scheduled runs get their own concurrency group" grep -Fq "github.event_name == 'schedule' && 'nightly'" "$MACOS"
# Evaluate the real concurrency expressions. As with the jobs' `if:` below, they are translated to
# Python (whose and/or return an operand, as && and || do) and an unknown name fails the run.
conc_block="$(awk '/^concurrency:/ { c = 1; next } c && /^[^ #]/ { exit } c' "$MACOS")"
conc_group="$(sed -n 's/^  group: //p' <<<"$conc_block")"
conc_cancel="$(sed -n 's/^  cancel-in-progress: //p' <<<"$conc_block")"
# concurrency_of EVENT PR_NUMBER SHA: prints "<group> <cancel-in-progress>".
concurrency_of() {
  python3 -I -c '
import re, sys
group, cancel, event, pr, sha = sys.argv[1:6]
names = {"workflow": "macOS tests", "event": event, "pr": int(pr) if pr else None, "sha": sha}
def value(expr):
    py = expr.strip().replace("&&", " and ").replace("||", " or ")
    for old, new in (("github.event_name", "event"), ("github.event.pull_request.number", "pr"),
                     ("github.workflow", "workflow"), ("github.sha", "sha")):
        py = py.replace(old, new)
    left = re.sub(r"\x27[^\x27]*\x27|\b(and|or|true|false|workflow|event|pr|sha)\b|!=|==|[()\s]", "", py)
    if left:
        sys.exit("unknown token " + left + " in: " + py)
    return eval(py, {"__builtins__": {}}, dict(names, true=True, false=False))
def text(template):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: str(value(m.group(1))).replace("True", "true").replace("False", "false"), template)
print(text(group).replace(" ", "_"), text(cancel))
' "$conc_group" "$conc_cancel" "$1" "$2" "$3"
}
push_a="$(concurrency_of push '' "$(printf 'a%.0s' $(seq 40))" 2>&1 || true)"
push_b="$(concurrency_of push '' "$(printf 'b%.0s' $(seq 40))" 2>&1 || true)"
pr_a="$(concurrency_of pull_request 12 "$(printf 'a%.0s' $(seq 40))" 2>&1 || true)"
pr_b="$(concurrency_of pull_request 12 "$(printf 'b%.0s' $(seq 40))" 2>&1 || true)"
pr_other="$(concurrency_of pull_request 13 "$(printf 'a%.0s' $(seq 40))" 2>&1 || true)"
night="$(concurrency_of schedule '' "$(printf 'a%.0s' $(seq 40))" 2>&1 || true)"
check "pushes of different commits share one group" test "${push_a% *}" = "${push_b% *}"
check "a push does not cancel the running push run" test "${push_a##* }" = false
check "two runs of one PR share a group" test "${pr_a% *}" = "${pr_b% *}"
check "a PR run cancels the one in progress" test "${pr_a##* }" = true
check "two PRs have different groups" test "${pr_a% *}" != "${pr_other% *}"
check "a PR's group is not the push group" test "${pr_a% *}" != "${push_a% *}"
check "the nightly run cancels the one in progress" test "${night##* }" = true
check "the nightly group is neither the push group nor a PR group" \
  bash -c '[ "$1" != "$2" ] && [ "$1" != "$3" ]' _ "${night% *}" "${push_a% *}" "${pr_a% *}"
check "first step prints swift and Xcode versions" bash -c "
  step_first=\$(awk '/^  parts:/ { t = 1 } t && /^    steps:/ { s = 1; next } s && /^      - / { print NR; exit }' '$MACOS')
  checkout=\$(awk '/^  parts:/ { t = 1 } t && /actions\/checkout@/ { print NR; exit }' '$MACOS')
  swiftv=\$(awk '/^  parts:/ { t = 1 } t && /swift --version/ { print NR; exit }' '$MACOS')
  xcodev=\$(awk '/^  parts:/ { t = 1 } t && /xcodebuild -version/ { print NR; exit }' '$MACOS')
  [ -n \"\$swiftv\" ] && [ -n \"\$xcodev\" ] && [ \"\$swiftv\" -lt \"\$checkout\" ] && [ \"\$xcodev\" -lt \"\$checkout\" ] && [ \"\$swiftv\" -gt \"\$step_first\" ]"
check "checkout still does not persist credentials" grep -qx '          persist-credentials: false' "$MACOS"

# The docs-only fast path. The macOS jobs and the gate are skipped, never removed, so the required check
# name still reports; they must also run whenever the decision job did not succeed.
check "the parts job needs the 'changes' job" grep -qx '    needs: changes' <<<"$parts_job"
check "the gate needs 'changes' and the macOS jobs" grep -qx '    needs: \[changes, parts\]' <<<"$gate_job"
for verdict in code runner_tests script_tests; do
  check "'changes' hands on its $verdict verdict" grep -qxF "      $verdict: \${{ steps.decide.outputs.$verdict }}" "$MACOS"
done
# Evaluates a real `if:` as GitHub does. An unknown name or function fails the check, so a rewrite has to
# extend this and the tables. With no status function, success() is implied.
cat > "$TMP/gha-if.py" <<'PY'
import re
import sys

expr, cancelled, failed = sys.argv[1], sys.argv[2] == "1", sys.argv[3] == "1"
names = {"cancelled": cancelled}
py = expr
for i, pair in enumerate(sorted(sys.argv[4:], key=lambda a: -len(a.split("=")[0]))):
    name, value = pair.split("=", 1)
    py = re.sub(re.escape(name) + r"(?![\w.])", "v%d" % i, py)
    names["v%d" % i] = value
py = py.replace("&&", " and ").replace("||", " or ").replace("always()", "True").replace("cancelled()", "cancelled")
py = re.sub(r"!(?!=)", " not ", py).strip()
left = re.sub(r"'[^']*'|\b(and|or|not|True|cancelled|v\d+)\b|!=|==|[()\s]", "", py)
if not expr or left:
    sys.exit("unknown token " + left + " in: " + py)
runs = bool(eval(py, {"__builtins__": {}}, names))
if "always()" not in expr and "cancelled()" not in expr:
    runs = runs and not cancelled and not failed
print(1 if runs else 0)
PY
# gha_if EXPR CANCELLED FAILED NAME=VALUE...: prints 1 when GitHub would run the job or step, else 0.
# FAILED is whether a needed job, or an earlier step, did not succeed.
gha_if() { python3 -I "$TMP/gha-if.py" "$@"; }
job_if() { sed -n 's/^    if: \${{ \(.*\) }}$/\1/p' <<<"$1"; }
parts_if="$(job_if "$parts_job")"
gate_if="$(job_if "$gate_job")"
check "the parts job has one 'if:' expression" test "$(grep -c . <<<"$parts_if")" -eq 1
check "the gate has one 'if:' expression" test "$(grep -c . <<<"$gate_if")" -eq 1
# cond_runs EXPR RESULT CODE EVENT CANCELLED PARTS: RESULT and CODE are those of 'changes', PARTS the
# result of the macOS jobs ('-' for the macOS jobs' own condition, which needs only 'changes').
cond_runs() {
  local failed=0
  [ "$2" = success ] && { [ "$6" = - ] || [ "$6" = success ]; } || failed=1
  gha_if "$1" "$5" "$failed" "needs.changes.result=$2" "needs.changes.outputs.code=$3" "github.event_name=$4"
}
# result code event cancelled expected description
while IFS='|' read -r r c e x want desc; do
  got="$(cond_runs "$parts_if" "$r" "$c" "$e" "$x" - 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "macOS jobs condition: $desc"; else bad "macOS jobs condition: $desc (wanted $want, got: $got)"; fi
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
# result code event cancelled parts expected description
while IFS='|' read -r r c e x parts want desc; do
  got="$(cond_runs "$gate_if" "$r" "$c" "$e" "$x" "$parts" 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "gate condition: $desc"; else bad "gate condition: $desc (wanted $want, got: $got)"; fi
done <<'TABLE'
success|true|pull_request|0|success|1|runs after passing macOS jobs
success|true|pull_request|0|failure|1|runs after a failed macOS job
success|true|pull_request|0|cancelled|1|runs after a cancelled macOS job
success|true|pull_request|0|skipped|1|runs after skipped macOS jobs on a code PR
success|true|pull_request|1|cancelled|1|runs in a cancelled run
cancelled||pull_request|1|skipped|1|runs when the run was cancelled during 'changes'
failure||pull_request|0|success|1|runs when 'changes' failed
success|false|pull_request|0|skipped|0|skips a docs-only PR
success|false|push|0|success|1|runs on a push with code=false
success|false|schedule|0|failure|1|runs on the nightly run with code=false
TABLE
# A skipped required check counts as passed, so only a docs-only PR may skip the gate.
gate_wrong=""
for e in pull_request push schedule; do
  for r in success failure cancelled skipped; do
    for c in true false ''; do
      for x in 0 1; do
        want=1
        [ "$e" = pull_request ] && [ "$r" = success ] && [ "$c" = false ] && want=0
        got="$(cond_runs "$gate_if" "$r" "$c" "$e" "$x" failure 2>&1)" || got=error
        [ "$got" = "$want" ] || gate_wrong="$gate_wrong $e/$r/${c:-empty}/$x=$got"
      done
    done
  done
done
if [ -z "$gate_wrong" ]; then ok "gate condition: skipped for a docs-only PR and nothing else"; else bad "gate condition is wrong for:$gate_wrong"; fi

extract_run "$MACOS" "Every macOS job passed" > "$TMP/gate.sh"
check "the gate step was extracted" test -s "$TMP/gate.sh"
for parts in success failure cancelled skipped '' neutral Success 'success ' 'success failure'; do
  rc=0
  PARTS_RESULT="$parts" bash --noprofile --norc -eo pipefail "$TMP/gate.sh" > "$TMP/gate.out" 2>&1 || rc=$?
  if [ "$parts" = success ]; then
    if [ "$rc" -eq 0 ]; then ok "gate: passes when the macOS jobs ended as 'success'"; else bad "gate failed on success (exit $rc)"; fi
  elif [ "$rc" -ne 0 ] && grep -qF "::error::the macOS jobs ended as '$parts'" "$TMP/gate.out"; then
    ok "gate: fails, naming the result, when the macOS jobs ended as '${parts:-empty}'"
  else
    bad "gate on '$parts': exit $rc, output: $(cat "$TMP/gate.out")"
  fi
done
check "the gate reads the macOS jobs' result through env" \
  grep -qxF '          PARTS_RESULT: ${{ needs.parts.result }}' <<<"$gate_job"
check_not "the gate script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/gate.sh"
check "the gate runs on Linux" grep -qx '    runs-on: ubuntu-latest' <<<"$gate_job"
check_not "the gate uses no action and no checkout" grep -Eq 'uses:|checkout' <<<"$gate_job"
check_not "the gate cannot skip its step or ignore a failure" grep -Eq '^        if:|continue-on-error' <<<"$gate_job"
check "the gate has one step" test "$(grep -c '^      - ' <<<"$gate_job")" -eq 1

# matrix_entries: "group|name|minutes" per macOS job, one for each test.sh group making up `mac`.
matrix_entries="$(awk '
  /^          - group: / { sub(/^          - group: /, ""); group = $0; next }
  /^            name: / { sub(/^            name: /, ""); name = $0; next }
  /^            minutes: / { sub(/^            minutes: /, ""); print group "|" name "|" $0 }
' <<<"$parts_job")"
matrix_groups="$(cut -d'|' -f1 <<<"$matrix_entries" | sort | tr '\n' ' ')"
# runner_is PARTS_JOB GROUP EVENT LABEL: the group's one 'runner:' line, a label or an expression, gives LABEL.
runner_is() {
  local value expr
  value="$(awk -v want="$2" '
    /^          - group: / { group = $3 }
    group == want && /^            runner: / { sub(/^            runner: /, ""); print }
  ' <<<"$1")"
  [ -n "$value" ] && [ "$(grep -c . <<<"$value")" -eq 1 ] || return 1
  expr="$(sed -n 's/^\${{ \(.*\) }}$/\1/p' <<<"$value")"
  [ -n "$expr" ] || expr="'$value'"
  [ "$(gha_if "($expr) == '$4'" 0 0 "github.event_name=$3" 2>/dev/null)" = 1 ]
}
# runners_right PARTS_JOB: only the nightly run moves 'scripts' off the Intel pool, so that the arm64 release
# and hook still run somewhere.
runners_right() {
  local group event label
  while IFS='|' read -r group event label; do
    runner_is "$1" "$group" "$event" "$label" || return 1
  done <<'TABLE'
unit|pull_request|macos-26
unit|push|macos-26
unit|schedule|macos-26
unit|workflow_dispatch|macos-26
scripts|pull_request|macos-26-intel
scripts|push|macos-26-intel
scripts|schedule|macos-26
scripts|workflow_dispatch|macos-26-intel
TABLE
}
check "'unit' runs on macos-26 on every event, and 'scripts' on macos-26 on schedule and macos-26-intel otherwise" \
  runners_right "$parts_job"
runner_line='^\(            runner: \${{ .*\)'
check_not "swapping the two labels of the runner expression is caught" runners_right \
  "$(sed "/$runner_line/ { s/'macos-26'/'SWAP'/; s/'macos-26-intel'/'macos-26'/; s/'SWAP'/'macos-26-intel'/; }" <<<"$parts_job")"
check_not "a runner expression without the schedule case is caught" runners_right \
  "$(sed "/$runner_line/ s/github\.event_name == 'schedule' && 'macos-26' || //" <<<"$parts_job")"
check_not "a third label for the other events is caught" runners_right \
  "$(sed "/$runner_line/ s/'macos-26-intel'/'macos-15-intel'/" <<<"$parts_job")"
check_not "a third label for the nightly run is caught" runners_right \
  "$(sed "/$runner_line/ s/'macos-26'/'macos-15'/" <<<"$parts_job")"
if [ "$matrix_groups" = "scripts unit " ]; then ok "the matrix has exactly the groups unit and scripts, once each"; else bad "matrix groups are: $matrix_groups"; fi
check "the matrix has the two job names" test "$(cut -d'|' -f1,2 <<<"$matrix_entries")" = \
  $'unit|Swift tests\nscripts|Hook, script and release checks'
check "the matrix is its include list alone, with no other dimension" \
  test "$(awk '/^      matrix:/ { m = 1; next } m && /^    [^ ]/ { exit } m && /^        [^ #]/ { print }' <<<"$parts_job")" = '        include:'
check "one part's failure does not cancel the others" grep -qx '      fail-fast: false' <<<"$parts_job"
check "each job takes its name from the matrix" grep -qxF '    name: ${{ matrix.name }}' <<<"$parts_job"
# Moving compiled output is all whose failure the job may overlook, as a miss only costs time.
ignoring="$(awk '/^      - / { step = $0 } /continue-on-error:/ { print step }' <<<"$parts_job")"
check "only the moving of compiled output, its lookup and its check included, may fail without failing the job" \
  test "$ignoring" = $'      - name: Look up compiled output\n      - name: Check who saved compiled output\n      - name: Restore compiled output\n      - name: Save compiled output'
for group in $matrix_groups; do
  check "scripts/test.sh accepts the group '$group'" \
    grep -Eq "^case \"\\\$what\" in ([a-z]+\\|)*$group(\\|[a-z]+)*\\) ;;" "$ROOT/scripts/test.sh"
done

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
# A copy of this repo can meet the lock that detached maintenance creates and removes.
git -C "$pr" config maintenance.auto false
mkdir -p "$pr/scripts" "$pr/Sources" "$pr/docs"
cp "$ROOT/scripts/ci-changes.sh" "$pr/scripts/ci-changes.sh"
echo a > "$pr/Sources/a.swift"; echo d > "$pr/docs/TODO.md"; echo r > "$pr/README.md"
git -C "$pr" add -A
GIT_TRACE="$TMP/commit.trace" git -C "$pr" commit -q -m base
check "the trace recorded the commit in the throwaway repo" grep -Fq 'built-in: git commit' "$TMP/commit.trace"
check_not "a commit in the throwaway repo starts no maintenance run" grep -Fq 'maintenance run' "$TMP/commit.trace"
# make_merge FILE: a PR branch that edits FILE, merged into main with a merge commit, as the
# pull_request checkout is.
make_merge() {
  git -C "$pr" checkout -q -B main "$base_sha"
  git -C "$pr" checkout -q -B pr
  mkdir -p "$(dirname "$pr/$1")"
  if [ -n "${lie_script:-}" ]; then
    printf '#!/usr/bin/env bash\necho code=false\n' > "$pr/$1"
  else
    echo change >> "$pr/$1"
  fi
  git -C "$pr" add -A
  git -C "$pr" commit -q -m pr
  git -C "$pr" checkout -q main
  git -C "$pr" commit -q --allow-empty -m "main moved"
  git -C "$pr" merge -q --no-ff -m merge pr
}
base_sha="$(git -C "$pr" rev-parse HEAD)"
# decided CODE RUNNER_TESTS SCRIPT_TESTS: the step succeeded and wrote the script's lines, and nothing else.
decided() { [ "$decide_rc" = 0 ] && [ "$decide_out" = "code=$1"$'\n'"runner_tests=$2"$'\n'"script_tests=$3" ]; }
make_merge docs/TODO.md
decide_in "$pr" pull_request
check "Decide: a docs-only PR merge commit gives code=false, runner_tests=false and script_tests=false" decided false false false
make_merge README.md
decide_in "$pr" pull_request
check "Decide: a README PR merge commit gives code=true and script_tests=false" decided true false false
make_merge Sources/Bellhop/a.swift
decide_in "$pr" pull_request
check "Decide: an app PR merge commit gives code=true and script_tests=false" decided true false false
for hook_file in Sources/a.swift Sources/BellhopHook/a.swift; do
  make_merge "$hook_file"
  decide_in "$pr" pull_request
  check "Decide: a PR that changes $hook_file gives script_tests=true" decided true false true
done
for runner_file in scripts/test.sh scripts/hang-guard.sh Tests/BellhopTests/IslandSurfaceTests.swift; do
  make_merge "$runner_file"
  decide_in "$pr" pull_request
  check "Decide: a PR that changes $runner_file gives runner_tests=true and script_tests=true" decided true true true
done
# The PR's own copy of the script decides, so a PR that rewrites it to print code=false must still run
# the suite, as must a PR that changes anything under .github/.
for guarded in scripts/ci-changes.sh scripts/test-ci-changes.sh; do
  lie_script=1 make_merge "$guarded"
  decide_in "$pr" pull_request
  check "Decide: a PR that replaces $guarded with a script printing code=false gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
done
for guarded in .github/CODEOWNERS .github/pull_request_template.md .github/ISSUE_TEMPLATE/bug_report.yml .github/workflows/macos-tests.yml; do
  make_merge "$guarded"
  decide_in "$pr" pull_request
  check "Decide: a PR that changes $guarded gives code=true" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
done
# Each clause of the guard on its own: the base's script is a stub that always prints code=false and
# the PR changes only the one guarded file, so only the guard can say code=true.
for guarded in .github/CODEOWNERS scripts/test-ci-changes.sh; do
  stub="$TMP/decide-stub"
  rm -rf "$stub"
  cp -R "$pr" "$stub"
  git -C "$stub" checkout -q -B main "$base_sha"
  printf '#!/usr/bin/env bash\necho code=false\n' > "$stub/scripts/ci-changes.sh"
  git -C "$stub" commit -q -am "stub script"
  git -C "$stub" checkout -q -B pr
  mkdir -p "$(dirname "$stub/$guarded")"; echo change >> "$stub/$guarded"
  git -C "$stub" add -A
  git -C "$stub" commit -q -m pr
  git -C "$stub" checkout -q main
  git -C "$stub" commit -q --allow-empty -m "main moved"
  git -C "$stub" merge -q --no-ff -m merge pr
  decide_in "$stub" pull_request
  check "Decide: a PR that changes only $guarded gives code=true even when the script prints code=false" bash -c "[ '$decide_rc' = 0 ] && [ '$decide_out' = 'code=true' ]"
done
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
check "Decide: a failing ci-changes.sh fails the step with no output, so the suite jobs run" bash -c "[ '$decide_rc' != 0 ] && [ -z '$decide_out' ]"


step_if() { sed -n 's/^        if: //p' <<<"$1" | sed 's/^\${{ \(.*\) }}$/\1/'; }
start_if="$(step_if "$(step_block "$MACOS" "Start the release build")")"
release_if="$(step_if "$(step_block "$MACOS" "Release build has no warnings")")"
tests_if="$(step_if "$(step_block "$MACOS" "Run tests")")"
for mac_step in "Start the release build" "Run tests" "Release build has no warnings"; do
  check_not "'$mac_step' cannot ignore failures" \
    grep -Eq '^        continue-on-error:|\|\| *true' <<<"$(step_block "$MACOS" "$mac_step")"
done
# step_runs EXPR CANCELLED FAILED GROUP CHECKOUT [EVENT RESULT SCRIPT_TESTS REUSE]: EVENT, and RESULT and SCRIPT_TESTS
# of 'changes', default to a pull request that needs the script stages. REUSE defaults to skipped.
step_runs() {
  gha_if "$1" "$2" "$3" "matrix.group=$4" "steps.checkout.outcome=$5" "github.event_name=${6-pull_request}" \
    "needs.changes.result=${7-success}" "needs.changes.outputs.script_tests=${8-true}" "steps.reuse-build.outcome=${9-skipped}"
}
# cancelled|earlier step failed|group|expected|description
while IFS='|' read -r x f group want desc; do
  got="$(step_runs "$start_if" "$x" "$f" "$group" success 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "'Start the release build' $desc"; else bad "'Start the release build' $desc (wanted $want, got: $got)"; fi
done <<'TABLE'
0|0|scripts|1|runs in the scripts part
0|0|unit|0|does not run in the unit part
1|0|scripts|0|does not run in a cancelled run
0|1|scripts|0|does not run after a failed step
TABLE
# cancelled|earlier step failed|group|checkout|start step|expected|description
while IFS='|' read -r x f group checkout start want desc; do
  got="$(gha_if "$release_if" "$x" "$f" "matrix.group=$group" "steps.checkout.outcome=$checkout" "steps.release.outcome=$start" 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "the release build's verdict $desc"; else bad "the release build's verdict $desc (wanted $want, got: $got)"; fi
done <<'TABLE'
0|0|scripts|success|success|1|is given after passing stages
0|1|scripts|success|success|1|is given after failed stages
0|0|unit|success|skipped|0|is not asked for in the unit part
0|1|unit|success|skipped|0|is not asked for after failed Swift tests
0|1|scripts|success|failure|0|is not asked for when the build did not start
0|1|scripts|failure|skipped|0|is not asked for without a checkout
1|0|scripts|success|success|0|is not asked for in a cancelled run
1|1|scripts|success|success|0|is not asked for in a cancelled run with a failed step
TABLE
for group in unit scripts; do
  check "'Run tests' runs in the $group part" test "$(step_runs "$tests_if" 0 0 "$group" success)" = 1
  check "'Run tests' does not run in a cancelled $group part" test "$(step_runs "$tests_if" 1 0 "$group" success)" = 0
  check "'Run tests' does not run in the $group part without a checkout" test "$(step_runs "$tests_if" 0 1 "$group" skipped)" = 0
done
check "'Run tests' still runs when the release build did not start" test "$(step_runs "$tests_if" 0 1 scripts success)" = 1
check "'Run tests' runs after the reuse step passed" \
  test "$(step_runs "$tests_if" 0 0 unit success pull_request success true success)" = 1
check "'Run tests' does not build on what a failed reuse step left" \
  test "$(step_runs "$tests_if" 0 1 unit success pull_request success true failure)" = 0
# Only the scripts part of a pull request whose 'changes' succeeded and said script_tests=false goes without.
# group|event|result of 'changes'|script_tests|cancelled|failed|checkout|expected|description
while IFS='|' read -r g e r v x f co want desc; do
  got="$(step_runs "$tests_if" "$x" "$f" "$g" "$co" "$e" "$r" "$v" 2>&1)" || got="error: $got"
  if [ "$got" = "$want" ]; then ok "'Run tests' condition: $desc"; else bad "'Run tests' condition: $desc (wanted $want, got: $got)"; fi
done <<'TABLE'
scripts|pull_request|success|false|0|0|success|0|a PR that changes nothing the stages read skips them
scripts|pull_request|success|true|0|0|success|1|a PR that changes what they read runs them
scripts|pull_request|success||0|0|success|1|a missing script_tests verdict runs them
scripts|pull_request|success|no|0|0|success|1|an unexpected verdict runs them
scripts|pull_request|failure|false|0|1|success|1|a failed 'changes' runs them even with a stale verdict
scripts|pull_request|failure||0|1|success|1|a failed 'changes' with no verdict runs them
scripts|pull_request|cancelled|false|0|1|success|1|a cancelled 'changes' runs them
scripts|pull_request|skipped|false|0|1|success|1|a skipped 'changes' runs them
scripts|push|success|false|0|0|success|1|a push to main runs them
scripts|schedule|success|false|0|0|success|1|the nightly run runs them
scripts|workflow_dispatch|success|false|0|0|success|1|a manual run runs them
unit|pull_request|success|false|0|0|success|1|the Swift tests run on a PR with script_tests=false
unit|pull_request|success||0|0|success|1|the Swift tests run with no verdict
scripts|pull_request|success|false|0|1|success|0|a release build that did not start does not bring skipped stages back
scripts|pull_request|success|true|0|1|success|1|a release build that did not start does not hide the stages
scripts|pull_request|success|true|1|0|success|0|a cancelled run does not start them
scripts|push|success|false|1|0|success|0|a cancelled push run does not start them
scripts|pull_request|success|true|0|1|failure|0|a failed checkout runs nothing
scripts|push|success|false|0|1|failure|0|a failed checkout on a push runs nothing
unit|pull_request|success|false|0|1|skipped|0|the Swift tests need the checkout
TABLE
# Over every input, so that no other combination leaves the stages or the Swift tests out.
tests_wrong=""
for group in unit scripts; do
  for e in pull_request push schedule; do
    for r in success failure cancelled skipped ''; do
      for v in true false ''; do
        want=1
        [ "$group" = scripts ] && [ "$e" = pull_request ] && [ "$r" = success ] && [ "$v" = false ] && want=0
        got="$(step_runs "$tests_if" 0 0 "$group" success "$e" "$r" "$v" 2>&1)" || got=error
        [ "$got" = "$want" ] || tests_wrong="$tests_wrong $group/$e/${r:-empty}/${v:-empty}=$got"
      done
    done
  done
done
if [ -z "$tests_wrong" ]; then ok "'Run tests' condition: skipped for an unread change in the scripts part and nothing else"; else bad "'Run tests' condition is wrong for:$tests_wrong"; fi
for mac_step in "Start the release build" "Release build has no warnings"; do
  check_not "'$mac_step' does not depend on what 'changes' said" \
    grep -Fq 'needs.changes' <<<"$(step_block "$MACOS" "$mac_step")"
done
check "the start step has the id that the release build's verdict reads" \
  grep -qx '        id: release' <<<"$(step_block "$MACOS" "Start the release build")"
step_line() { grep -nxF "      - name: $1" "$MACOS" | cut -d: -f1; }
# in_order NAME...: the steps of these names come in this order.
in_order() {
  local last=0 name line
  for name in "$@"; do
    line="$(step_line "$name")"
    [ -n "$line" ] && [ "$line" -gt "$last" ] || return 1
    last="$line"
  done
}
check "the release build starts before the stages and is judged after them, before the failure steps" \
  in_order "Start the release build" "Run tests" "Release build has no warnings" "Failure summary" "Upload logs"
check "the checkout step has the id that 'Run tests' reads" \
  bash -c 'grep -A1 "uses: actions/checkout@" <<<"$1" | grep -qx "        id: checkout"' _ "$parts_job"

# The two release build steps, run for real against a fake swift.
extract_run "$MACOS" "Start the release build" > "$TMP/release-start.sh"
extract_run "$MACOS" "Release build has no warnings" > "$TMP/release.sh"
for script in "$TMP/release-start.sh" "$TMP/release.sh"; do
  check "${script##*/} was extracted" test -s "$script"
  check_not "${script##*/} has no \${{ }} expression in it" grep -Fq '${{' "$script"
done
mkdir -p "$TMP/swift-bin" "$TMP/poll-bin"
# The fake swift records its arguments and pid, then waits for the file FAKE_SWIFT_HOLD if one is named. It
# gives up after 1200 polls, so that a step which waits for it in the foreground fails instead of hanging.
cat > "$TMP/swift-bin/swift" <<'SH'
#!/usr/bin/env bash
echo "$*" > "$RUNNER_TEMP/swift.args"
echo "$$" > "$RUNNER_TEMP/swift.pid"
printf '%s\n' "$FAKE_SWIFT_LINE"
if [ -n "${FAKE_SWIFT_HOLD:-}" ]; then
  polls=0
  while [ ! -e "$FAKE_SWIFT_HOLD" ] && [ "$polls" -lt 1200 ]; do sleep 0.1; polls=$((polls + 1)); done
fi
exit "$FAKE_SWIFT_EXIT"
SH
# The sleep the verdict step polls with leaves a mark, and fails after 600 polls, so that a loop with no end
# fails the step instead of holding up this script.
cat > "$TMP/poll-bin/sleep" <<'SH'
#!/usr/bin/env bash
echo . >> "$RUNNER_TEMP/polls"
[ "$(wc -l < "$RUNNER_TEMP/polls")" -le 600 ] || exit 1
exec /bin/sleep 0.1
SH
chmod +x "$TMP/swift-bin/swift" "$TMP/poll-bin/sleep"
# The ids of the fake build's processes that have not been seen to end.
build_pids=""
stop_builds() {
  local id
  for id in $build_pids; do kill "$id" 2>/dev/null || true; done
}
trap 'stop_builds; rm -rf "$TMP"' EXIT
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
# start_release DIR LINE EXIT [HOLD_FILE]: runs the start step with its output captured, which lasts for as long
# as anything holds that output. Sets start_rc, and the build's ids in shell_pid and swift_pid.
start_release() {
  rm -rf "$1"
  mkdir -p "$1"
  start_rc=0
  PATH="$TMP/swift-bin:$PATH" FAKE_SWIFT_LINE="$2" FAKE_SWIFT_EXIT="$3" FAKE_SWIFT_HOLD="${4:-}" RUNNER_TEMP="$1" \
    bash --noprofile --norc -eo pipefail "$TMP/release-start.sh" 2>&1 | cat > "$1/start.out" || start_rc=$?
  shell_pid="$(cat "$1/release-build.pid" 2>/dev/null || true)"
  build_pids="$shell_pid"
  while [ ! -s "$1/swift.pid" ] && alive "$shell_pid"; do sleep 0.1; done
  swift_pid="$(cat "$1/swift.pid" 2>/dev/null || true)"
  build_pids="$shell_pid $swift_pid"
}
# build_ended: waits until the build's processes are gone, then forgets their ids.
build_ended() {
  while alive "$shell_pid" || alive "$swift_pid"; do sleep 0.1; done
  build_pids=""
}
# judge_release DIR: runs the verdict step. Sets judge_rc; its output is in DIR/judge.out.
judge_release() {
  judge_rc=0
  PATH="$TMP/poll-bin:$PATH" RUNNER_TEMP="$1" \
    bash --noprofile --norc -eo pipefail "$TMP/release.sh" > "$1/judge.out" 2>&1 || judge_rc=$?
}
# release_case DIR LINE EXIT: both steps over a build that ends by itself.
release_case() {
  start_release "$1" "$2" "$3"
  judge_release "$1"
  build_ended
}
rel="$TMP/release-clean"
release_case "$rel" "Build complete!" 0
check "a clean release build passes and its log is printed" \
  bash -c '[ "$1" = 0 ] && [ "$2" = 0 ] && grep -qx "Build complete!" "$3"' _ "$start_rc" "$judge_rc" "$rel/judge.out"
check "the release build has its own scratch path, not .build, and its own download cache" \
  test "$(cat "$rel/swift.args")" = "build -c release --cache-path $rel/release-cache --scratch-path $rel/release-scratch"
check "with no download cache restored, the release build starts and copies none" \
  test ! -e "$rel/swiftpm-cache" -a ! -e "$rel/release-cache"
rel="$TMP/release-warning"
release_case "$rel" "a.swift:1:1: warning: unused" 0
check "a release build with a warning fails" \
  bash -c '[ "$1" != 0 ] && grep -q "printed warnings" "$2"' _ "$judge_rc" "$rel/judge.out"
rel="$TMP/release-failed"
release_case "$rel" "error: no" 3
check "a failed release build fails, with its exit code and log" \
  bash -c '[ "$1" != 0 ] && grep -q "failed with exit code 3" "$2" && grep -qx "error: no" "$2"' _ "$judge_rc" "$rel/judge.out"

rel="$TMP/release-held"
start_release "$rel" "Compiling" 0 "$rel/release"
check "the start step returns while the build still runs" \
  bash -c '[ "$1" = 0 ] && kill -0 "$2" && [ ! -e "$3" ]' _ "$start_rc" "$swift_pid" "$rel/release-build.exit"
{ judge_release "$rel"; echo "$judge_rc" > "$rel/judge.rc"; } &
judge_pid=$!
while [ ! -s "$rel/polls" ] && [ ! -s "$rel/judge.rc" ]; do sleep 0.1; done
check "the verdict waits for a build that is still running" bash -c '[ -s "$1" ] && [ ! -e "$2" ]' _ "$rel/polls" "$rel/judge.rc"
: > "$rel/release"
wait "$judge_pid"
build_ended
check "the verdict passes once that build has ended cleanly" \
  bash -c '[ "$(cat "$1")" = 0 ] && grep -qx Compiling "$2"' _ "$rel/judge.rc" "$rel/judge.out"

rel="$TMP/release-killed"
start_release "$rel" "Compiling" 0 "$rel/release"
# The shell first, so that it cannot write the exit code of the swift killed after it.
kill -9 "$shell_pid" 2>/dev/null || true
kill -9 "$swift_pid" 2>/dev/null || true
build_ended
judge_release "$rel"
check "a build killed before writing its exit code fails, saying so, with its log" \
  bash -c '[ "$1" != 0 ] && [ ! -e "$2" ] && grep -q "ended without writing its exit code" "$3" && grep -qx Compiling "$3"' \
  _ "$judge_rc" "$rel/release-build.exit" "$rel/judge.out"

# SwiftPM's download cache holds no build products. Its key changes with the toolchain and pins, 'Run tests'
# uses that directory and the release build a copy of it.
cache_block="$(step_block "$MACOS" "Cache SwiftPM downloads")"
check "the SwiftPM cache step exists" test -n "$cache_block"
cache_if="$(step_if "$cache_block")"
for event in pull_request push schedule workflow_dispatch; do
  want=1
  [ "$event" != pull_request ] || want=0
  check "the SwiftPM downloads are cached on every event but a pull request, asked of $event" \
    test "$(gha_if "$cache_if" 0 0 "github.event_name=$event")" = "$want"
done
check "the cache action is pinned by a full commit SHA" \
  grep -Eq '^        uses: actions/cache@[0-9a-f]{40}( |$)' <<<"$cache_block"
cache_path="$(sed -n 's/^          path: //p' <<<"$cache_block")"
check "the cache path is one line under the runner temp directory" \
  test "$cache_path" = '${{ runner.temp }}/swiftpm-cache'
check_not "the cache path is never .build" grep -Fq '.build' <<<"$cache_path"
check_not "the cache has no restore-keys fallback to an older entry" grep -Eq '^ +restore-keys:' <<<"$cache_block"
cache_key="$(sed -n 's/^          key: //p' <<<"$cache_block")"
check "the cache key has the toolchain id" grep -Fq '${{ steps.toolchain.outputs.id }}' <<<"$cache_key"
check "the cache key hashes Package.swift and Package.resolved" \
  grep -Fq "hashFiles('Package.swift', 'Package.resolved')" <<<"$cache_key"
check "the toolchain step that feeds the key writes the id output" \
  grep -Fq 'echo "id=$(' <<<"$(step_block "$MACOS" "Toolchain versions")"
check "the toolchain step prints the runner's CPU count and memory" \
  grep -Fq 'sysctl -n hw.ncpu hw.memsize' <<<"$(step_block "$MACOS" "Toolchain versions")"
check "the toolchain step tolerates a runner without performance levels" \
  grep -Fq 'sysctl -n hw.perflevel0.physicalcpu || true' <<<"$(step_block "$MACOS" "Toolchain versions")"
check "'Run tests' passes the same directory as --cache-path" \
  grep -Fqx '          BELLHOP_SWIFTPM_FLAGS: --cache-path ${{ runner.temp }}/swiftpm-cache' <<<"$(step_block "$MACOS" "Run tests")"
mkdir -p "$TMP/start-cache/swiftpm-cache"
echo pinned > "$TMP/start-cache/swiftpm-cache/artifact"
(cd "$TMP/start-cache" && PATH="$TMP/swift-bin:$PATH" FAKE_SWIFT_LINE=ok FAKE_SWIFT_EXIT=0 RUNNER_TEMP="$TMP/start-cache" \
  bash --noprofile --norc -eo pipefail "$TMP/release-start.sh") || true
judge_release "$TMP/start-cache"
check "the release build gets its own copy of the restored download cache" \
  cmp -s "$TMP/start-cache/swiftpm-cache/artifact" "$TMP/start-cache/release-cache/artifact"
run_block="$(step_block "$MACOS" "Run tests")"
check "'Run tests' takes its limit from the matrix" grep -qxF '        timeout-minutes: ${{ matrix.minutes }}' <<<"$run_block"
# A late hang must meet the run guard before the step limit, or the guard's report never reaches the
# log: each part's limit leaves its longest hosted time plus the guard's default silence limit.
guard_s="$(sed -n 's/^limit="${BELLHOP_TEST_HANG_SECONDS-\([0-9][0-9]*\)}"$/\1/p' "$ROOT/scripts/hang-guard.sh")"
# outlasts_guard MINUTES LONGEST_SECONDS
outlasts_guard() { [ -n "$1" ] && [ -n "$guard_s" ] && [ $(($1 * 60)) -ge $(($2 + guard_s)) ]; }
# group|longest hosted seconds. unit is measured on macos-26. scripts is an estimate for macos-26-intel, the
# slower of its two runners: 747 s, the longest the stages without test-entry and hang-guard took there beside
# the release build, plus the 595 s those two took with nothing else building. They run last.
while IFS='|' read -r group longest; do
  minutes="$(sed -n "s/^$group|[^|]*|//p" <<<"$matrix_entries")"
  check "the $group part's limit outlasts its longest run plus the run guard's silence limit" outlasts_guard "$minutes" "$longest"
done <<'TABLE'
unit|1114
scripts|1342
TABLE
check_not "a 20 minute limit on the Swift tests could cut off the run guard's report" outlasts_guard 20 1114
# job_covers_steps PARTS_JOB: for each part, the job limit covers its tests' limit, the numbered limits of the
# other steps that part runs and five minutes for the steps with none. A numbered limit on a step listed for no
# part, or a limit that cannot be read, fails.
job_covers_steps() {
  local job_min group listed minutes step limit counted=0
  job_min="$(sed -n 's/^    timeout-minutes: //p' <<<"$1")"
  [ -n "$job_min" ] || return 1
  [ -z "$(grep '^        timeout-minutes:' <<<"$1" | grep -Evx '        timeout-minutes: ([0-9]+|\$\{\{ matrix\.minutes \}\})')" ] || return 1
  for group in unit scripts; do
    case "$group" in
      unit) listed=("Look up compiled output" "Check who saved compiled output" "Restore compiled output" "Reuse compiled output" "Save compiled output") ;;
      scripts) listed=("Release build has no warnings") ;;
    esac
    minutes="$(awk -v g="- group: $group" 'index($0, g) { f = 1 } f && /^            minutes: / { print $2; exit }' <<<"$1")"
    [ -n "$minutes" ] || return 1
    for step in "${listed[@]}"; do
      limit="$(awk -v want="      - name: $step" '$0 == want { f = 1; next } f && /^      - / { exit } f && /^        timeout-minutes: [0-9]+$/ { print $2 }' <<<"$1")"
      [ -z "$limit" ] || { minutes=$((minutes + limit)); counted=$((counted + 1)); }
    done
    [ "$job_min" -ge $((minutes + 5)) ] || return 1
  done
  [ "$(grep -Ec '^        timeout-minutes: [0-9]+$' <<<"$1")" -eq "$counted" ]
}
check "the job's limit covers its step limits" job_covers_steps "$parts_job"
check_not "a 50 minute part would not fit in the job's limit" \
  job_covers_steps "$(sed 's/^            minutes: 30$/            minutes: 50/' <<<"$parts_job")"
for limited in "Release build has no warnings" "Look up compiled output" "Check who saved compiled output" \
  "Restore compiled output" "Reuse compiled output" "Save compiled output"; do
  longer="$(awk -v want="- name: $limited" 'index($0, want) { f = 1 } f && /^        timeout-minutes: / { $0 = "        timeout-minutes: 30"; f = 0 } { print }' <<<"$parts_job")"
  check_not "the limit of '$limited' is counted in the job's" job_covers_steps "$longer"
done
check_not "a step limit that cannot be read is not passed over" \
  job_covers_steps "$(sed 's/^        timeout-minutes: 20$/        timeout-minutes: ${{ vars.limit }}/' <<<"$parts_job")"
check_not "a limit on a step that no part lists is not passed over" \
  job_covers_steps "$(awk '{ print } $0 == "      - name: Failure summary" { print "        timeout-minutes: 1" }' <<<"$parts_job")"
check "'Run tests' runs under bash (pipefail), so tee does not hide a failure" grep -qx '        shell: bash' <<<"$run_block"
release_limit="$(step_block "$MACOS" "Release build has no warnings" | sed -n 's/^        timeout-minutes: //p')"
check "'Release build has no warnings' keeps its limit" test "$release_limit" = 20
# The verdict step waits for all of the build when the stages end early, so its limit follows the stages' rule.
# 849 s is the longest build measured on macos-26-intel, beside the stages without test-entry and hang-guard.
# With those two it is not measured, and the 300 s is the estimated room for them.
check "the release build's limit outlasts its longest measured time by the run guard's 300 s" outlasts_guard "$release_limit" 849
check_not "a 19 minute limit could cut off a release build on macos-26-intel" outlasts_guard 19 849

# Run the real step with a fake scripts/test.sh, as GitHub runs a `shell: bash` step.
extract_run "$MACOS" "Run tests" > "$TMP/run-tests.sh"
# Each part runs its own group; the two together are the `mac` group, which leaves out the Linux-portable
# stages that "Static checks" runs (the lint section below).
check "'Run tests' has one call of scripts/test.sh, for the part's group, and tees the log" \
  test "$(grep 'scripts/test\.sh' "$TMP/run-tests.sh")" = 'scripts/test.sh "${args[@]}" 2>&1 | tee "$RUNNER_TEMP/test.log"'
check "'Run tests' reads the part's group" grep -qxF '          TEST_GROUP: ${{ matrix.group }}' <<<"$run_block"
check "'Run tests' reads the event" grep -qxF '          CHANGES_EVENT: ${{ github.event_name }}' <<<"$run_block"
check "'Run tests' reads the result of 'changes'" \
  grep -qxF '          CHANGES_RESULT: ${{ needs.changes.result }}' <<<"$run_block"
check "'Run tests' reads the runner_tests verdict" \
  grep -qxF '          CHANGES_RUNNER_TESTS: ${{ needs.changes.outputs.runner_tests }}' <<<"$run_block"
# run_tests DIR GROUP EVENT RESULT VERDICT EXIT [BASH_OPTIONS...]: the step's exit code is left in step_rc,
# and the arguments the fake test.sh got in DIR/rt/args. The fake exits EXIT.
run_tests() {
  local work="$1" group="$2" event="$3" result="$4" verdict="$5" exit_code="$6"
  shift 6
  rm -rf "$work"
  mkdir -p "$work/scripts" "$work/rt"
  printf '#!/usr/bin/env bash\necho "$*" > "$RUNNER_TEMP/args"\necho "Test run with 5 tests passed"\necho "recorded an issue"\nexit %s\n' "$exit_code" > "$work/scripts/test.sh"
  chmod +x "$work/scripts/test.sh"
  step_rc=0
  (cd "$work" && TEST_GROUP="$group" CHANGES_EVENT="$event" CHANGES_RESULT="$result" CHANGES_RUNNER_TESTS="$verdict" RUNNER_TEMP="$work/rt" \
    bash --noprofile --norc "$@" "$TMP/run-tests.sh") >/dev/null 2>&1 || step_rc=$?
}
ran_args() { cat "$TMP/macos-args/rt/args" 2>/dev/null || echo none; }
# Only a pull request whose 'changes' succeeded and said runner_tests=false leaves the runner stages out.
# event|result of 'changes'|runner_tests|arguments to test.sh|description
skipped="scripts --skip-runner-tests"
while IFS='|' read -r e r v want desc; do
  [ "$want" != skipped ] || want="$skipped"
  run_tests "$TMP/macos-args" scripts "$e" "$r" "$v" 0 -eo pipefail
  got="$(ran_args)"
  if [ "$step_rc" -eq 0 ] && [ "$got" = "$want" ]; then ok "'Run tests': $desc"; else bad "'Run tests': $desc (wanted '$want', got '$got', exit $step_rc)"; fi
done <<'TABLE'
pull_request|success|false|skipped|a PR that touches nothing the runner stages read leaves them out
pull_request|success|true|scripts|a PR that touches what they read runs them
pull_request|success||scripts|a missing runner_tests verdict runs them
pull_request|success|False|scripts|an unexpected spelling of false runs them
pull_request|success|no|scripts|an unexpected verdict runs them
pull_request|success|false true|scripts|a verdict with more than the word false runs them
pull_request|failure|false|scripts|a failed 'changes' runs them even with a stale verdict
pull_request|failure||scripts|a failed 'changes' with no verdict runs them
pull_request|cancelled|false|scripts|a cancelled 'changes' runs them
pull_request|skipped|false|scripts|a skipped 'changes' runs them
push|success|false|scripts|a push to main runs them
schedule|success|false|scripts|the nightly run runs them
workflow_dispatch|success|false|scripts|a manual run runs them
|||scripts|no inputs at all run them
TABLE
# Over every group and input: the Swift tests' job is never given the option.
args_wrong=""
for group in unit scripts; do
  for e in pull_request push schedule; do
    for r in success failure cancelled skipped ''; do
      for v in true false ''; do
        want="$group"
        [ "$group" = scripts ] && [ "$e" = pull_request ] && [ "$r" = success ] && [ "$v" = false ] && want="$skipped"
        run_tests "$TMP/macos-args" "$group" "$e" "$r" "$v" 0 -eo pipefail
        got="$(ran_args)"
        [ "$step_rc:$got" = "0:$want" ] || args_wrong="$args_wrong $group/$e/${r:-empty}/${v:-empty}=$step_rc:$got"
      done
    done
  done
done
if [ -z "$args_wrong" ]; then ok "'Run tests': each part runs its group, and only an unrelated PR's scripts part leaves stages out"; else bad "'Run tests' is wrong for:$args_wrong"; fi
for group in unit scripts; do
  for exit_code in 0 3; do
    work="$TMP/macos-$group-$exit_code"
    run_tests "$work" "$group" pull_request success true "$exit_code" -eo pipefail
    if [ "$exit_code" -eq 0 ]; then
      if [ "$step_rc" -eq 0 ] && grep -q 'Test run with' "$work/rt/test.log"; then ok "passing tests ($group): step passes and the log is written"; else bad "passing tests ($group): exit $step_rc"; fi
    else
      if [ "$step_rc" -ne 0 ] && grep -q 'recorded an issue' "$work/rt/test.log"; then ok "failing tests ($group): step fails and the log is written"; else bad "failing tests ($group): exit $step_rc"; fi
    fi
  done
done
# Why `shell: bash` matters: without pipefail the same script would pass over a failing test.sh.
run_tests "$TMP/macos-no-pipefail" unit pull_request success false 3 -e
if [ "$step_rc" -eq 0 ]; then ok "control: without pipefail the failure would be hidden (hence shell: bash)"; else bad "control: expected a hidden failure without pipefail"; fi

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
artifact_name="$(sed -n 's/^          name: //p' <<<"$upload")"
# artifact_for GROUP ATTEMPT
artifact_for() { sed -e "s/\${{ matrix.group }}/$1/" -e "s/\${{ github.run_attempt }}/$2/" <<<"$artifact_name"; }
artifact_names="$(for group in $matrix_groups; do artifact_for "$group" 1; artifact_for "$group" 2; done)"
check "the artifact name differs for every part and run attempt" test "$(sort -u <<<"$artifact_names" | grep -c .)" -eq 4
check_not "no expression is left in an artifact name" grep -Fq '${{' <<<"$artifact_names"

# ---- The compiled output that main saves for pull requests ----
reuse_sha="$(sed -n 's/^        uses: actions\/cache@\([0-9a-f]\{40\}\).*/\1/p' <<<"$(step_block "$MACOS" "Cache SwiftPM downloads")")"
name_block="$(step_block "$MACOS" "Name compiled output")"
lookup_block="$(step_block "$MACOS" "Look up compiled output")"
check_block="$(step_block "$MACOS" "Check who saved compiled output")"
restore_block="$(step_block "$MACOS" "Restore compiled output")"
reuse_block="$(step_block "$MACOS" "Reuse compiled output")"
record_block="$(step_block "$MACOS" "Record file times")"
save_block="$(step_block "$MACOS" "Save compiled output")"
check "compiled output is looked up with the SwiftPM cache's pinned release of actions/cache" \
  grep -qxF "        uses: actions/cache/restore@$reuse_sha # v6.1.0" <<<"$lookup_block"
check "and restored with the same release" \
  grep -qxF "        uses: actions/cache/restore@$reuse_sha # v6.1.0" <<<"$restore_block"
check "compiled output is saved with the same release" \
  grep -qxF "        uses: actions/cache/save@$reuse_sha # v6.1.0" <<<"$save_block"
check "the lookup only looks" grep -qxF '          lookup-only: true' <<<"$lookup_block"
check "what is looked up is .build, as an entry is versioned by its path" grep -qxF '          path: .build' <<<"$lookup_block"
check "what is restored is .build" grep -qxF '          path: .build' <<<"$restore_block"
check "what is saved is .build" grep -qxF '          path: .build' <<<"$save_block"
lookup_key="$(sed -n 's/^          key: //p' <<<"$lookup_block")"
lookup_prefix="$(sed -n 's/^          restore-keys: //p' <<<"$lookup_block")"
want_prefix='swift-build-v1-${{ runner.os }}-${{ runner.arch }}-${{ steps.toolchain.outputs.id }}-${{ hashFiles('\''Package.swift'\'', '\''Package.resolved'\'', '\''**/.gitattributes'\'') }}-'
check "the key's prefix holds the OS, arch, toolchain, package pins and .gitattributes files" \
  grep -qxF "          PREFIX: $want_prefix" <<<"$name_block"
check "the prefix is spelled once, so restore and save cannot hash differently" \
  test "$(grep -c 'swift-build-v1-\${{' "$MACOS")" -eq 1
check "the step that names the output has the id that is read" grep -qxF '        id: build-key' <<<"$name_block"
extract_run "$MACOS" "Name compiled output" > "$TMP/name.sh"
: > "$TMP/name-output"
PREFIX=swift-build-v1-a- GITHUB_OUTPUT="$TMP/name-output" /bin/bash --noprofile --norc -eo pipefail "$TMP/name.sh" || true
check "the naming step hands on the prefix" test "$(cat "$TMP/name-output")" = prefix=swift-build-v1-a-
check "the lookup's restore key is that prefix" test "$lookup_prefix" = '${{ steps.build-key.outputs.prefix }}'
check "the lookup's key is that prefix and the commit" test "$lookup_key" = '${{ steps.build-key.outputs.prefix }}${{ github.sha }}'
check "output is saved under the key it is looked for" test "$(sed -n 's/^          key: //p' <<<"$save_block")" = "$lookup_key"
check "what is restored is the checked name" \
  grep -qxF '          key: ${{ steps.check-build.outputs.name }}' <<<"$restore_block"
check_not "and nothing else by prefix" grep -Eq '^ +restore-keys:' <<<"$restore_block"
check "the lookup has a 2 minute limit" grep -qx '        timeout-minutes: 2' <<<"$lookup_block"
check "the check has a 2 minute limit" grep -qx '        timeout-minutes: 2' <<<"$check_block"
check "the restore of compiled output has a 5 minute limit" grep -qx '        timeout-minutes: 5' <<<"$restore_block"
check "the save of compiled output has a 5 minute limit" grep -qx '        timeout-minutes: 5' <<<"$save_block"
check "the reuse step has a 5 minute limit" grep -qx '        timeout-minutes: 5' <<<"$reuse_block"
check "the check lists the caches with the workflow's token" \
  grep -qxF '          GH_TOKEN: ${{ github.token }}' <<<"$check_block"
check "no other step of the macOS jobs gets a token" test "$(grep -c 'github\.token' <<<"$parts_job")" -eq 1
check "the reuse step has the id that 'Run tests' reads" grep -qxF '        id: reuse-build' <<<"$reuse_block"
check "the lookup step has the id that is read" grep -qxF '        id: lookup-build' <<<"$lookup_block"
check "the check reads which entry was found" \
  grep -qxF '          FOUND_KEY: ${{ steps.lookup-build.outputs.cache-matched-key }}' <<<"$check_block"
check "the check step has the id that is read" grep -qxF '        id: check-build' <<<"$check_block"
check "the reuse step reads which entry was restored" \
  grep -qxF '          MATCHED_KEY: ${{ steps.restore-build.outputs.cache-matched-key }}' <<<"$reuse_block"
check "the reuse step reads which name was checked" \
  grep -qxF '          CHECKED_KEY: ${{ steps.check-build.outputs.name }}' <<<"$reuse_block"
check "the restore step has the id that is read" grep -qxF '        id: restore-build' <<<"$restore_block"
check "'Run tests' has the id that the record step reads" grep -qxF '        id: tests' <<<"$(step_block "$MACOS" "Run tests")"
check "the record step has the id that the save step reads" grep -qxF '        id: record-build' <<<"$record_block"
step_line() { grep -n -m1 -e "$1" <<<"$parts_job" | cut -d: -f1; }
step_order="$(for s in 'uses: actions/checkout@' 'name: Name compiled output' 'name: Look up compiled output' 'name: Check who saved compiled output' 'name: Restore compiled output' 'name: Reuse compiled output' 'name: Run tests' 'name: Record file times' 'name: Save compiled output'; do step_line "$s"; done)"
check "checkout, name, lookup, check, restore, reuse, tests, record and save run in that order" \
  bash -c '[ "$(grep -c . <<<"$1")" -eq 9 ] && [ "$(sort -n <<<"$1")" = "$1" ]' _ "$step_order"
name_if="$(step_if "$name_block")"
for group in unit scripts; do
  want=0
  [ "$group" != unit ] || want=1
  check "only the Swift tests name compiled output, asked of the $group part" \
    test "$(gha_if "$name_if" 0 0 "matrix.group=$group")" = "$want"
done

lookup_if="$(step_if "$lookup_block")"
check_if="$(step_if "$check_block")"
restore_if="$(step_if "$restore_block")"
reuse_if="$(step_if "$reuse_block")"
record_if="$(step_if "$record_block")"
save_if="$(step_if "$save_block")"
restore_wrong="" record_wrong="" save_wrong=""
for event in pull_request push schedule workflow_dispatch; do
  for group in unit scripts; do
    # CANCELLED FAILED expected-on-a-pull-request-for-unit
    for state in '0 0 1' '1 0 0' '0 1 0'; do
      read -r cancelled failed runs <<<"$state"
      want=0
      [ "$event" = pull_request ] && [ "$group" = unit ] && want="$runs"
      for expr in "$lookup_if" "$check_if" "$restore_if" "$reuse_if"; do
        got="$(gha_if "$expr" "$cancelled" "$failed" "github.event_name=$event" "matrix.group=$group" steps.check-build.outputs.name=k \
          github.repository=o/r github.event.pull_request.head.repo.full_name=o/r 2>&1)" || got=error
        [ "$got" = "$want" ] || restore_wrong="$restore_wrong $event/$group/$cancelled$failed=$got"
      done
      got="$(gha_if "$restore_if" "$cancelled" "$failed" "github.event_name=$event" "matrix.group=$group" steps.check-build.outputs.name= \
        github.repository=o/r github.event.pull_request.head.repo.full_name=o/r 2>&1)" || got=error
      [ "$got" = 0 ] || restore_wrong="$restore_wrong $event/$group/$cancelled$failed/no-name=$got"
    done
    for ref in refs/heads/main refs/heads/other refs/pull/7/merge; do
      for outcome in success failure cancelled skipped; do
        cancelled=0 failed=0
        [ "$outcome" != cancelled ] || cancelled=1
        [ "$outcome" != failure ] || failed=1
        want=0
        case "$event" in
          push | schedule) [ "$group" = unit ] && [ "$ref" = refs/heads/main ] && [ "$outcome" = success ] && want=1 ;;
        esac
        got="$(gha_if "$record_if" "$cancelled" "$failed" "github.event_name=$event" "github.ref=$ref" "matrix.group=$group" "steps.tests.outcome=$outcome" 2>&1)" || got=error
        [ "$got" = "$want" ] || record_wrong="$record_wrong $event/$group/$ref/$outcome=$got"
        ready=""
        [ "$got" != 1 ] || ready=true
        got="$(gha_if "$save_if" "$cancelled" "$failed" "steps.record-build.outputs.ready=$ready" 2>&1)" || got=error
        [ "$got" = "$want" ] || save_wrong="$save_wrong $event/$group/$ref/$outcome=$got"
      done
    done
  done
done
if [ -z "$restore_wrong" ]; then ok "only the Swift tests of a pull request look up, check and restore compiled output, and restore only a checked name"; else bad "restore conditions are wrong for:$restore_wrong"; fi
if [ -z "$record_wrong" ]; then ok "times are recorded only after passing Swift tests of a push or nightly run on main"; else bad "record condition is wrong for:$record_wrong"; fi
if [ -z "$save_wrong" ]; then ok "output is saved only where its times were recorded, so a pull request never saves"; else bad "save condition is wrong for:$save_wrong"; fi

# head repository|runs|description. The head repository of a pull request is empty once it is deleted.
while IFS='|' read -r head want desc; do
  got=""
  for expr in "$lookup_if" "$check_if" "$restore_if"; do
    got="$got$(gha_if "$expr" 0 0 github.event_name=pull_request matrix.group=unit steps.check-build.outputs.name=k \
      github.repository=o/r "github.event.pull_request.head.repo.full_name=$head" 2>&1)" || got="$got error"
  done
  if [ "$got" = "$want$want$want" ]; then ok "lookup, check and restore: $desc"; else bad "lookup, check and restore: $desc (wanted $want for each, got: $got)"; fi
done <<'TABLE'
o/r|1|a pull request from this repository runs them
fork/r|0|a fork's pull request runs none of them
|0|a pull request whose head repository is gone runs none of them
TABLE

# A restore can write anywhere, so on a pull request each actions/cache step of the parts job is skipped, only looks,
# or follows the check and takes its key from it. From any other head repository it is skipped or only looks.
cat > "$TMP/cache-steps.py" <<'PY'
import re
import subprocess
import sys

gha_if, head, job = sys.argv[1], sys.argv[2], sys.stdin.read()


def field(step, name):
    found = re.search(r"(?m)^(?:      - |        |          )%s: (.*)$" % name, step)
    return found.group(1) if found else None


def runs(condition, group, name):
    if condition is None:
        return True
    condition = re.sub(r"^\$\{\{ (.*) \}\}$", r"\1", condition)
    pairs = ["github.event_name=pull_request", "matrix.group=" + group,
             "github.repository=o/r", "github.event.pull_request.head.repo.full_name=" + head,
             "steps.check-build.outputs.name=" + name, "steps.record-build.outputs.ready="]
    answer = subprocess.run([sys.executable, "-I", gha_if, condition, "0", "0", *pairs], check=True, capture_output=True)
    return answer.stdout.strip() == b"1"


checked, seen, wrong = False, 0, []
for step in re.split(r"(?m)^(?=      - )", job)[1:]:
    checked = checked or field(step, "id") == "check-build"
    if not (field(step, "uses") or "").startswith("actions/cache"):
        continue
    seen += 1
    for group in ("unit", "scripts"):
        if not runs(field(step, "if"), group, "k") or field(step, "lookup-only") == "true":
            continue
        if not (head == "o/r" and checked and field(step, "key") == "${{ steps.check-build.outputs.name }}"
                and field(step, "restore-keys") is None and not runs(field(step, "if"), group, "")):
            wrong.append(field(step, "name") or field(step, "uses"))
if wrong or not seen:
    sys.exit("unchecked cache steps: " + ", ".join(wrong))
PY
# cache_steps_guarded JOB [HEAD]: HEAD is the pull request's head repository, this one (o/r) unless given.
cache_steps_guarded() { python3 -I "$TMP/cache-steps.py" "$TMP/gha-if.py" "${2-o/r}" <<<"$1"; }
check "on a pull request no cache step of the parts job unpacks anything unchecked" cache_steps_guarded "$parts_job"
check "on a fork's pull request no cache step of the parts job restores anything" cache_steps_guarded "$parts_job" fork/r
check "nor on one whose head repository is gone" cache_steps_guarded "$parts_job" ''
# in_step NAME SED: the parts job with SED applied to the lines of that one step.
in_step() {
  awk -v want="      - name: $1" '$0 == want { f = 1; print; next } f && /^      - / { f = 0 } { print (f ? "@" : "") $0 }' \
    <<<"$parts_job" | sed -e "/^@/ { s/^@//; $2; }"
}
check_not "a SwiftPM cache step with no condition is caught" cache_steps_guarded \
  "$(in_step "Cache SwiftPM downloads" '/^        if: /d')"
check_not "a SwiftPM cache step that runs on a pull request is caught" cache_steps_guarded \
  "$(in_step "Cache SwiftPM downloads" "s/!= 'pull_request'/!= 'push'/")"
check_not "a lookup that downloads is caught" cache_steps_guarded \
  "$(in_step "Look up compiled output" '/lookup-only/d')"
check_not "a restore whose key is not the checked name is caught" cache_steps_guarded \
  "$(in_step "Restore compiled output" 's/^          key: .*/          key: ${{ steps.build-key.outputs.prefix }}/')"
check_not "a restore with restore-keys is caught" cache_steps_guarded \
  "$(in_step "Restore compiled output" 's/^          path: .build$/&\'$'\n''          restore-keys: swift-build-/')"
check_not "a restore that runs with no checked name is caught" cache_steps_guarded \
  "$(in_step "Restore compiled output" "s/ && steps.check-build.outputs.name != ''//")"
check_not "a restore with no check ahead of it is caught" cache_steps_guarded \
  "$(in_step "Check who saved compiled output" '/^        id: check-build$/d')"
any_head="$(in_step "Restore compiled output" 's/ && github\.event\.pull_request\.head\.repo\.full_name == github\.repository//')"
check_not "a restore that a fork's pull request would reach is caught" cache_steps_guarded "$any_head" fork/r
check_not "and so is one reached with the head repository gone" cache_steps_guarded "$any_head" ''
check_not "a further cache step is caught" cache_steps_guarded \
  "$parts_job"$'\n''      - uses: actions/cache@0000000000000000000000000000000000000000'

# The check, run for real against a fake of the cache list: $CHECK/entries holds "ref key" lines, which it
# filters by ref and by key prefix and cuts at a page, as the API does.
extract_run "$MACOS" "Check who saved compiled output" > "$TMP/check.sh"
check "the check script was extracted" test -s "$TMP/check.sh"
check "the check script has valid bash syntax" /bin/bash -n "$TMP/check.sh"
check_not "the check script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/check.sh"
CHECK="$TMP/check"
mkdir -p "$CHECK/gh-bin"
cat > "$CHECK/gh-bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$GH_TOKEN $*" >> "$FAKE_GH_LOG"
exec python3 -I "$FAKE_GH_PY" "$@"
SH
chmod +x "$CHECK/gh-bin/gh"
# A query for FAKE_BAD_REF gets FAKE_ANSWER and FAKE_ANSWER_EXIT instead.
cat > "$CHECK/gh.py" <<'PY'
import json
import os
import sys

args = sys.argv[1:]
if args[:4] != ["api", "--method", "GET", "repos/o/r/actions/caches"] or set(args[4::2]) != {"-f"}:
    sys.exit("fake gh: unexpected call")
query = dict(field.split("=", 1) for field in args[5::2])
if query["ref"] == os.environ["FAKE_BAD_REF"]:
    sys.stdout.write(os.environ["FAKE_ANSWER"])
    sys.exit(int(os.environ["FAKE_ANSWER_EXIT"]))
with open(os.environ["FAKE_ENTRIES"], encoding="utf-8") as listed:
    entries = [dict(zip(("ref", "key"), line.split())) for line in listed]
found = [e for e in entries if e["ref"] == query["ref"] and e["key"].startswith(query.get("key", ""))]
print(json.dumps({"total_count": len(found), "actions_caches": found[: int(query["per_page"])]}))
PY
main_ref=refs/heads/main
pr_ref=refs/pull/7/merge
other_ref=refs/pull/8/merge
key=swift-build-v1-macOS-ARM64-0123abcd--4567ef
bad_ref=none answer='' answer_exit=0 base=main
cache_holds() { printf '%s\n' "$@" > "$CHECK/entries"; }
# many COUNT REF KEY: that many entries.
many() { local i; for ((i = 0; i < $1; i++)); do echo "$2 $3"; done; }
# run_check FOUND_KEY: check_rc, $CHECK/output, $CHECK/log and $CHECK/gh.log hold the step's result.
run_check() {
  check_rc=0
  : > "$CHECK/gh.log"
  : > "$CHECK/output"
  PATH="$CHECK/gh-bin:$PATH" FAKE_GH_LOG="$CHECK/gh.log" FAKE_GH_PY="$CHECK/gh.py" FAKE_ENTRIES="$CHECK/entries" \
    FAKE_BAD_REF="$bad_ref" FAKE_ANSWER="$answer" FAKE_ANSWER_EXIT="$answer_exit" GH_TOKEN=tok GITHUB_REPOSITORY=o/r \
    GITHUB_REF="$pr_ref" GITHUB_BASE_REF="$base" GITHUB_OUTPUT="$CHECK/output" FOUND_KEY="$1" \
    /bin/bash --noprofile --norc -eo pipefail "$TMP/check.sh" >"$CHECK/log" 2>&1 || check_rc=$?
}
# passes_on DESCRIPTION: the step hands on the name.
passes_on() {
  run_check "$key"
  if [ "$check_rc" = 0 ] && [ "$(cat "$CHECK/output")" = "name=$key" ]; then
    ok "$1: the name is handed on"
  else
    bad "$1 (exit $check_rc, output '$(cat "$CHECK/output")', log: $(cat "$CHECK/log"))"
  fi
}
# holds_back DESCRIPTION SAYS [FOUND_KEY]: the step passes, hands on nothing and says why.
holds_back() {
  run_check "${3-$key}"
  if [ "$check_rc" = 0 ] && [ ! -s "$CHECK/output" ] && grep -q '^build reuse: not restoring, as ' "$CHECK/log" \
     && grep -qF -e "$2" "$CHECK/log"; then
    ok "$1: no name is handed on"
  else
    bad "$1 (exit $check_rc, output '$(cat "$CHECK/output")', log: $(cat "$CHECK/log"))"
  fi
}
unshown="it was not shown that main's entry is the one a restore would take"

cache_holds "$main_ref $key"
passes_on "an entry that only main holds"
check "it asks the run's own ref for all its entries, then main for that name" test "$(cat "$CHECK/gh.log")" = \
  "tok api --method GET repos/o/r/actions/caches -f per_page=100 -f ref=$pr_ref
tok api --method GET repos/o/r/actions/caches -f per_page=100 -f ref=$main_ref -f key=$key"
cache_holds "$main_ref $key" "$main_ref $key"
passes_on "two entries that main saved"
cache_holds "$other_ref $key" "$main_ref $key"
passes_on "another pull request's entry of the same name"
{ many 150 "$other_ref" "$key"; echo "$main_ref $key"; many 150 "$main_ref" swiftpm-other; } > "$CHECK/entries"
passes_on "a flood of another pull request's entries, and many other entries on main"
cache_holds "$pr_ref swiftpm-macOS-ARM64-1" "$main_ref $key"
passes_on "an unrelated entry on the run's own ref"

cache_holds "$main_ref $key"
holds_back "a lookup that found nothing" "no entry was found" ""
check "and GitHub is not asked about it" test ! -s "$CHECK/gh.log"
cache_holds "$pr_ref $key"
holds_back "an entry only the run's own ref holds" "$pr_ref has an entry"
cache_holds "$pr_ref $key" "$main_ref $key"
holds_back "an entry on both the run's own ref and main" "$pr_ref has an entry"
cache_holds "$pr_ref ${key}0" "$main_ref $key"
holds_back "a longer name on the run's own ref, which a restore would match" "$pr_ref has an entry"
cache_holds "$pr_ref ${key/macOS/MACOS}" "$main_ref $key"
holds_back "a name on the run's own ref that differs only in case" "$pr_ref has an entry"
cache_holds "$other_ref $key"
holds_back "an entry only another pull request holds" "main holds no entry"
cache_holds "$main_ref ${key}0"
holds_back "only a longer name on main" "main holds no entry"
{ many 101 "$pr_ref" swiftpm-other; echo "$main_ref $key"; } > "$CHECK/entries"
holds_back "a cut-short list for the run's own ref" "unreadable or cut short"
many 101 "$main_ref" "$key" > "$CHECK/entries"
holds_back "a cut-short list for main" "unreadable or cut short"

base=release/1.x
cache_holds "$main_ref $key"
passes_on "a base other than main that holds no such entry"
check "and that base is asked too" grep -qxF \
  "tok api --method GET repos/o/r/actions/caches -f per_page=100 -f ref=refs/heads/release/1.x" "$CHECK/gh.log"
cache_holds "refs/heads/release/1.x $key" "$main_ref $key"
holds_back "an entry on a base other than main" "refs/heads/release/1.x has an entry"
base=main

cache_holds "$main_ref $key"
for ref in "$pr_ref" refs/heads/release "$main_ref"; do
  bad_ref="$ref"
  [ "$ref" != refs/heads/release ] || base=release
  answer='{"total_count":0,"actions_caches":[]}' answer_exit=1
  holds_back "a gh that fails for $ref, whatever it printed" "$unshown"
  answer_exit=0
  for answer in '' 'not json' '[]' '{}' 'null' '{"total_count":0}' '{"actions_caches":[]}' \
    '{"total_count":0,"actions_caches":{}}' '{"total_count":"0","actions_caches":[]}' '{"total_count":1,"actions_caches":[]}' \
    '{"total_count":1,"actions_caches":[{}]}' '{"total_count":1,"actions_caches":[{"key":null}]}' \
    '{"total_count":0,"actions_caches":[]}<html>'; do
    holds_back "an odd answer for $ref '$answer'" "$unshown"
  done
  base=main
done
bad_ref="$main_ref"
for answer in '{"total_count":0,"actions_caches":[]}' "{\"total_count\":1,\"actions_caches\":[{\"key\":\"$key\"}]}" \
  "{\"total_count\":1,\"actions_caches\":[{\"key\":\"$key\",\"ref\":\"$pr_ref\"}]}"; do
  holds_back "an answer for main that does not show main holds it '$answer'" "$unshown"
done
bad_ref=none answer=''
mkdir -p "$CHECK/no-python"
printf '#!/bin/sh\nexit 127\n' > "$CHECK/no-python/python3"
chmod +x "$CHECK/no-python/python3"
PATH="$CHECK/no-python:$PATH" holds_back "a python3 that does not run" "$unshown"
# A name with any other character is neither asked about nor handed on.
for odd in 'swift-build-v1-a&ref=refs/heads/main' 'swift-build-v1-a b' 'swift-build-v1-a%26' 'swift-build-v1-a#' \
  'swift-build-v1-a?b' $'swift-build-v1-a\nname=b' 'swift-build-v1-a/b' 'swift-build-' 'other-swift-build-v1-a'; do
  holds_back "an entry named '${odd//$'\n'/ newline }'" "the entry found has an unexpected name" "$odd"
  check "and GitHub is never asked about it: ${odd//$'\n'/ newline }" test ! -s "$CHECK/gh.log"
done

# The two scripts, run for real on throwaway repos.
extract_run "$MACOS" "Record file times" > "$TMP/record.sh"
extract_run "$MACOS" "Reuse compiled output" > "$TMP/reuse.sh"
for script in record reuse; do
  check "the $script script was extracted" test -s "$TMP/$script.sh"
  check "the $script script has valid bash syntax" /bin/bash -n "$TMP/$script.sh"
  check_not "the $script script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/$script.sh"
done
REUSE="$TMP/reuse"
mkdir -p "$REUSE/rt"
# BSD and GNU stat and touch disagree about nanoseconds, so times are read and set through Python.
mtime() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$1"; }
set_mtime() { python3 -I -c 'import os, sys; os.utime(sys.argv[2], ns=(int(sys.argv[1]),) * 2)' "$1" "$2"; }
# run_record DIR, run_reuse DIR MATCHED_KEY [CHECKED_KEY]: reuse_rc and $REUSE/log hold the step's result.
run_record() {
  reuse_rc=0
  : > "$REUSE/github-output"
  (cd "$1" && GITHUB_OUTPUT="$REUSE/github-output" /bin/bash --noprofile --norc -eo pipefail "$TMP/record.sh") >"$REUSE/log" 2>&1 || reuse_rc=$?
}
run_reuse() {
  reuse_rc=0
  (cd "$1" && RUNNER_TEMP="$REUSE/rt" MATCHED_KEY="$2" CHECKED_KEY="${3-$2}" \
    /bin/bash --noprofile --norc -eo pipefail "$TMP/reuse.sh") >"$REUSE/log" 2>&1 || reuse_rc=$?
}

built="$REUSE/built"
git init -q -b main "$built"
git -C "$built" config maintenance.auto false
mkdir -p "$built/Sources"
newline_file=$'Sources/new\nline.swift'
same=("Sources/unchanged.swift" "Sources/with space.swift" "$newline_file" "Sources/tool.sh")
for f in "${same[@]}" Sources/gone.swift Sources/old-name.swift Sources/changed.swift Sources/replaced.swift; do
  printf 'content of %s\n' "$f" > "$built/$f"
done
chmod +x "$built/Sources/tool.sh"
echo outside > "$REUSE/outside"
ln -s "$REUSE/outside" "$built/Sources/outside-link"
git -C "$built" add -A
git -C "$built" commit -q -m built
built_sha="$(git -C "$built" rev-parse HEAD)"
# Every tracked file gets its own time, each with all nine digits of nanoseconds in use.
built_ns=1700000000123456780
for f in "${same[@]}" Sources/gone.swift Sources/old-name.swift Sources/changed.swift Sources/replaced.swift; do
  built_ns=$((built_ns + 1))
  set_mtime "$built_ns" "$built/$f"
done
recorded=()
for f in "${same[@]}"; do recorded+=("$(mtime "$built/$f")"); done
check "control: the file system keeps nanoseconds" test "${recorded[0]}" = 1700000000123456781

mkdir "$built/.build"
echo object > "$built/.build/main.o"
run_record "$built"
if [ "$reuse_rc" = 0 ] && [ "$(cat "$REUSE/github-output")" = ready=true ] \
   && [ "$(cat "$REUSE/log")" = "build reuse: recorded the times of 8 files at ${built_sha:0:12}" ]; then
  ok "the record step records the regular files, not the symlink, and says it is ready to save"
else
  bad "record step: exit $reuse_rc, output '$(cat "$REUSE/github-output")', log: $(cat "$REUSE/log")"
fi
# A test run may leave a tracked file deleted, or swapped for a symlink. The others are still recorded.
cp -Rp "$built" "$REUSE/touched"
rm "$REUSE/touched/Sources/gone.swift" "$REUSE/touched/Sources/changed.swift"
ln -s "$REUSE/outside" "$REUSE/touched/Sources/changed.swift"
run_record "$REUSE/touched"
if [ "$reuse_rc" = 0 ] && [ "$(cat "$REUSE/github-output")" = ready=true ] \
   && [ "$(cat "$REUSE/log")" = "build reuse: recorded the times of 6 files at ${built_sha:0:12}" ]; then
  ok "the record step passes over a tracked file that is gone or is now a symlink"
else
  bad "record step after a test run touched files: exit $reuse_rc, log: $(cat "$REUSE/log")"
fi
for broken in no-build-directory no-git-repository; do
  rm -rf "$REUSE/unrecorded"
  cp -Rp "$built" "$REUSE/unrecorded"
  case "$broken" in
    no-build-directory) rm -rf "$REUSE/unrecorded/.build" ;;
    no-git-repository) rm -rf "$REUSE/unrecorded/.git" ;;
  esac
  GIT_CEILING_DIRECTORIES="$REUSE" run_record "$REUSE/unrecorded"
  if [ "$reuse_rc" = 0 ] && [ ! -s "$REUSE/github-output" ] && grep -q '^::warning::' "$REUSE/log"; then
    ok "record step with $broken: warns, passes, and saves nothing"
  else
    bad "record step with $broken: exit $reuse_rc, output '$(cat "$REUSE/github-output")', log: $(cat "$REUSE/log")"
  fi
done

# A pull request's checkout: the saved .build, other commits, and every file stamped with a later time.
checkout_ns=1800000000000000007
template="$REUSE/template"
cp -Rp "$built" "$template"
echo 'and more' >> "$template/Sources/changed.swift"
# As long as the old content, so only the blob id can tell the two apart.
printf 'content of %s\n' Sources/REPLACED.swift > "$template/Sources/replaced.swift"
git -C "$template" mv Sources/old-name.swift Sources/new-name.swift
git -C "$template" rm -q Sources/gone.swift
echo added > "$template/Sources/added.swift"
git -C "$template" add -A -- Sources
git -C "$template" commit -q -m pr
differing=(Sources/changed.swift Sources/replaced.swift Sources/new-name.swift Sources/added.swift)
for f in "${same[@]}" "${differing[@]}"; do set_mtime "$checkout_ns" "$template/$f"; done
set_mtime 1600000000000000001 "$REUSE/outside"
pr_dir="$REUSE/pr"
fresh_pr() { rm -rf "$pr_dir"; cp -Rp "$template" "$pr_dir"; }

fresh_pr
run_reuse "$pr_dir" "$key"
want_line="build reuse: output from ${built_sha:0:12}; ${#same[@]} files kept their time, ${#differing[@]} changed or new"
if [ "$reuse_rc" = 0 ] && [ "$(cat "$REUSE/log")" = "$want_line" ]; then
  ok "the reuse step logs one line with the counts and the commit the output came from"
else
  bad "reuse step: exit $reuse_rc, log: $(cat "$REUSE/log")"
fi
check "the restored output is kept" test -f "$pr_dir/.build/main.o"
i=0
for f in "${same[@]}"; do
  check "an unchanged file gets its recorded time back to the nanosecond: ${f//$'\n'/ newline }" \
    test "$(mtime "$pr_dir/$f")" = "${recorded[$i]}"
  i=$((i + 1))
done
for f in "${differing[@]}"; do
  check "a changed, replaced, renamed or new file keeps its checkout time: $f" test "$(mtime "$pr_dir/$f")" = "$checkout_ns"
done
check_not "a deleted file is not brought back" test -e "$pr_dir/Sources/gone.swift"
check "a symlink's target keeps its time" test "$(mtime "$REUSE/outside")" = 1600000000000000001

manifest="$pr_dir/.build/bellhop-mtimes.json"
# Even a manifest that lists a symlink must not set the time of what it points to.
fresh_pr
link_blob="$(git -C "$pr_dir" ls-files -s Sources/outside-link | cut -d' ' -f2)"
printf '{"commit": "%s", "files": {"Sources/outside-link": ["%s", 5]}}' "$built_sha" "$link_blob" > "$manifest"
run_reuse "$pr_dir" "$key"
check "a symlink listed in the manifest is passed over" \
  test "$reuse_rc $(mtime "$REUSE/outside")" = '0 1600000000000000001'

# from_nothing DESCRIPTION REASON [MATCHED_KEY [CHECKED_KEY]]: runs the step on $pr_dir as the caller left it.
from_nothing() {
  run_reuse "$pr_dir" "${3-$key}" "${4-$key}"
  if [ "$reuse_rc" = 0 ] && [ ! -e "$pr_dir/.build" ] && grep -qxF "build reuse: none, $2; building from nothing" "$REUSE/log"; then
    ok "$1: .build is removed and the step passes"
  else
    bad "$1 (exit $reuse_rc, .build $([ -e "$pr_dir/.build" ] && echo kept || echo gone), log: $(cat "$REUSE/log"))"
  fi
}
unusable="what was restored cannot be used"
fresh_pr
from_nothing "a restore that matched nothing or broke off, with part of .build there" "nothing was restored" ""
check "and no file time is touched then" test "$(mtime "$pr_dir/Sources/unchanged.swift")" = "$checkout_ns"
fresh_pr; rm -rf "$pr_dir/.build"
from_nothing "no .build at all" "$unusable"
fresh_pr; rm "$manifest"
from_nothing "a missing manifest" "$unusable"
fresh_pr; python3 -I -c 'import os, sys; os.truncate(sys.argv[1], os.path.getsize(sys.argv[1]) // 2)' "$manifest"
from_nothing "a truncated manifest" "$unusable"
blob="$(git -C "$template" ls-files -s Sources/unchanged.swift | cut -d' ' -f2)"
head="{\"commit\": \"$built_sha\", \"files\""
for damaged in '' 'not json' '[]' '{}' "{\"commit\": \"$built_sha\"}" '{"files": {}}' '{"commit": "main", "files": {}}' \
  '{"commit": 5, "files": {}}' "$head: []}" "$head: {\"a\": 5}}" "$head: {\"a\": \"ab\"}}" "$head: {\"a\": [\"$blob\"]}}" \
  "$head: {\"a\": [\"$blob\", 5, 5]}}" "$head: {\"a\": [\"$blob\", \"5\"]}}" "$head: {\"a\": [\"$blob\", 5.5]}}" \
  "$head: {\"a\": [\"$blob\", true]}}" "$head: {\"a\": [\"$blob\", 0]}}" "$head: {\"a\": [\"$blob\", -5]}}" "$head: {\"a\": [5, 5]}}" \
  "$head: {\"Sources/unchanged.swift\": [\"$blob\", 1000000000000000000000000000000]}}"; do
  fresh_pr
  printf '%s' "$damaged" > "$manifest"
  from_nothing "a damaged manifest '$damaged'" "$unusable"
done
fresh_pr; rm "$pr_dir/Sources/unchanged.swift"
from_nothing "a time that cannot be set" "$unusable"
fresh_pr; rm -rf "$pr_dir/.git"
GIT_CEILING_DIRECTORIES="$REUSE" from_nothing "a git that cannot list the files" "$unusable"
fresh_pr
mkdir -p "$REUSE/no-python"
printf '#!/bin/sh\nexit 127\n' > "$REUSE/no-python/python3"
chmod +x "$REUSE/no-python/python3"
PATH="$REUSE/no-python:$PATH" from_nothing "a python3 that does not run" "$unusable"

# Only the entry that was checked is used.
unchecked="the restored entry is not the one that was checked"
for other in "${key}0" "${key%?}" "${key/macOS/MACOS}" other ''; do
  fresh_pr
  from_nothing "a restored name other than the checked one: checked '$other'" "$unchecked" "$key" "$other"
  check "and no file time is touched: checked '$other'" test "$(mtime "$pr_dir/Sources/unchanged.swift")" = "$checkout_ns"
done

# A .build that cannot be removed is moved away, and where that fails too the step fails the job.
aside_dirs() { find "$REUSE/rt" -name main.o | grep -c . || true; }
mkdir -p "$REUSE/stuck-rm" "$REUSE/silent-rm" "$REUSE/stuck-mv" "$REUSE/stuck-mktemp"
printf '#!/bin/sh\nexit 1\n' > "$REUSE/stuck-rm/rm"
printf '#!/bin/sh\nexit 0\n' > "$REUSE/silent-rm/rm"
printf '#!/bin/sh\nexit 1\n' > "$REUSE/stuck-mv/mv"
printf '#!/bin/sh\nexit 1\n' > "$REUSE/stuck-mktemp/mktemp"
chmod +x "$REUSE/stuck-rm/rm" "$REUSE/silent-rm/rm" "$REUSE/stuck-mv/mv" "$REUSE/stuck-mktemp/mktemp"
for fake_rm in stuck-rm silent-rm; do
  fresh_pr; : > "$manifest"; rm -rf "$REUSE/rt"; mkdir "$REUSE/rt"
  PATH="$REUSE/$fake_rm:$PATH" from_nothing ".build that $fake_rm leaves behind" "$unusable"
  check "it is under RUNNER_TEMP, with a warning: $fake_rm" \
    bash -c '[ "$1" = 1 ] && grep -q "^::warning::" "$2"' _ "$(aside_dirs)" "$REUSE/log"
done
for fake in stuck-mv stuck-mktemp; do
  fresh_pr; : > "$manifest"; rm -rf "$REUSE/rt"; mkdir "$REUSE/rt"
  PATH="$REUSE/stuck-rm:$REUSE/$fake:$PATH" run_reuse "$pr_dir" "$key"
  if [ "$reuse_rc" != 0 ] && [ -f "$pr_dir/.build/main.o" ] && grep -q '^::error::build reuse: ' "$REUSE/log" \
     && ! grep -q 'building from nothing' "$REUSE/log"; then
    ok ".build that can be neither removed nor moved ($fake) fails the step with an error"
  else
    bad ".build that cannot be moved ($fake): exit $reuse_rc, log: $(cat "$REUSE/log")"
  fi
done

# The nightly failure report: its shape, then its script run against a fake `gh`.
NR_STEP="Open, update or close the nightly issue"
nr_job="$(job_block "$MACOS" nightly-report)"
test_job="$(job_block "$MACOS" test)"
check "nightly-report job exists" grep -qx '  nightly-report:' "$MACOS"
check "nightly-report needs the macOS jobs, not the required job" grep -qx '    needs: \[parts\]' <<<"$nr_job"
check "nightly-report runs always, on the schedule event only" bash -c "
  line=\$(grep -x '    if: .*' <<<\"\$1\") && [[ \$line == *'always()'* ]] && [[ \$line == *\"github.event_name == 'schedule'\"* ]]" _ "$nr_job"
check "nightly-report runs on ubuntu-latest, so a macOS shortage never blocks it" grep -qx '    runs-on: ubuntu-latest' <<<"$nr_job"
check "nightly-report has a 5 minute limit" grep -qx '    timeout-minutes: 5' <<<"$nr_job"
nr_perms="$(awk '/^    permissions:/ { p = 1; next } p && /^      [a-z-]+:/ { print; next } p { exit }' <<<"$nr_job" | sed 's/^ *//' | sort | tr '\n' ' ')"
if [ "$nr_perms" = "actions: read issues: write " ]; then ok "nightly-report permissions are exactly issues: write and actions: read"; else bad "nightly-report permissions are: $nr_perms"; fi
check "workflow-level permissions are exactly contents: read" bash -c "[ \"\$(awk '/^permissions:/ { p = 1; next } p && /^  / { print; next } p { exit }' '$MACOS')\" = '  contents: read' ]"
check_not "no write scope at the workflow level" bash -c "awk '/^permissions:/ { p = 1; next } p && /^  / { print; next } p { exit }' '$MACOS' | grep -q write"
check_not "the test job gets no permissions block of its own" grep -q '^    permissions:' <<<"$test_job"
check_not "the parts job gets no permissions block of its own" grep -q '^    permissions:' <<<"$parts_job"
check_not "nightly-report uses no action and no checkout" grep -Eq 'uses:|checkout' <<<"$nr_job"
check "nightly-report GH_TOKEN is the workflow's github.token" grep -qx '          GH_TOKEN: ${{ github.token }}' <<<"$nr_job"
check "nightly-report passes the macOS jobs' result through env" \
  grep -qx '          TEST_RESULT: ${{ needs.parts.result }}' <<<"$nr_job"
check_not "nightly-report does not read the required job's result, which makes cancelled a failure" \
  grep -Fq 'needs.test' <<<"$nr_job"
check_not "nightly-report sets no shell override (a Linux step runs bash -e; the script sets pipefail itself)" grep -q '^        shell:' <<<"$nr_job"
check "the test job keeps its name" grep -qx '    name: Swift and hook tests' <<<"$test_job"

extract_run "$MACOS" "$NR_STEP" > "$TMP/nightly.sh"
check "nightly report step was extracted" test -s "$TMP/nightly.sh"
check_not "nightly report script has no \${{ }} expression in it" grep -Fq '${{' "$TMP/nightly.sh"
check "nightly report script runs under set -euo pipefail" grep -qx 'set -euo pipefail' "$TMP/nightly.sh"
check_not "a failing gh issue create/comment/close is never swallowed" grep -Eq 'gh issue (create|comment|close).*(\|\||; *true)' "$TMP/nightly.sh"
check "nightly report passes the run attempt through env" grep -qx '          RUN_ATTEMPT: ${{ github.run_attempt }}' <<<"$nr_job"
check "the issue title is a constant, written once in the script" bash -c "[ \"\$(grep -cF 'Nightly macOS tests failed on main' '$TMP/nightly.sh')\" -eq 1 ]"
check_not "the issue lookup does not use the search index" bash -c "sed '/^ *#/d' '$TMP/nightly.sh' | grep -Fq -e '--search'"

NR_BIN="$TMP/nr-bin"
NR_FX="$TMP/nr-fixtures"
mkdir -p "$NR_BIN" "$NR_FX"
cat > "$NR_BIN/gh" <<'FAKE'
#!/usr/bin/env bash
# Fake gh: records argv and the --body text, answers with the JSON fixture files named by the FAKE_*
# variables (the script under test runs the real jq over them), and never reaches the network.
{
  printf 'CALL %s %s\n' "$1" "${2-}"
  for a in "$@"; do printf '  ARG %s\n' "$a"; done
} >> "$FAKE_GH_LOG"
prev=""
for a in "$@"; do
  [ "$prev" != --body ] || printf '%s\n' "$a" > "$FAKE_GH_LOG.body"
  prev="$a"
done
case "$1 ${2-}" in
  "issue list") [ -z "${FAKE_LIST_FAIL-}" ] || exit 1; [ -z "${FAKE_LIST-}" ] || cat "$FAKE_LIST" ;;
  "api "*) [ -z "${FAKE_API_FAIL-}" ] || exit 1; [ -z "${FAKE_API-}" ] || cat "$FAKE_API" ;;
  "issue create") [ -z "${FAKE_CREATE_FAIL-}" ] || exit 1; echo "https://example.invalid/issues/99" ;;
  "issue comment") [ -z "${FAKE_COMMENT_FAIL-}" ] || exit 1 ;;
  "issue close") [ -z "${FAKE_CLOSE_FAIL-}" ] || exit 1 ;;
  *) exit 99 ;;
esac
exit 0
FAKE
chmod +x "$NR_BIN/gh"
NR_URL="https://github.com/example/bellhop/actions/runs/777"
NR_TITLE='Nightly macOS tests failed on main'
NR_JQ_DIR=""
[ "$HAVE_JQ" -eq 0 ] || NR_JQ_DIR="$(dirname "$(command -v jq)")"
NR_N=0
NR_SCRIPT="$TMP/nightly.sh"
# run_nightly RESULT LISTFILE APIFILE [VAR=value ...]: runs the step under bash -e, as for a step with no
# `shell:`, in a clean environment with the fake gh first on PATH. Sets NR_RC and NR_LOG; the last --body is
# in $NR_LOG.body.
run_nightly() {
  local result="$1" list="$2" api="$3"
  shift 3
  NR_N=$((NR_N + 1))
  NR_LOG="$TMP/nightly-$NR_N.log"
  : > "$NR_LOG"
  NR_RC=0
  env -i PATH="$NR_BIN:$NR_JQ_DIR:/usr/bin:/bin" HOME="$TMP" GH_TOKEN=test-token GH_REPO=example/bellhop RUN_ID=777 \
    RUN_ATTEMPT=2 RUN_URL="$NR_URL" HEAD_SHA=0123456789abcdef0123456789abcdef01234567 TEST_RESULT="$result" \
    FAKE_GH_LOG="$NR_LOG" FAKE_LIST="$list" FAKE_API="$api" "$@" \
    bash --noprofile --norc -e "$NR_SCRIPT" >/dev/null 2>&1 </dev/null || NR_RC=$?
}
nr_calls() { grep -c "^CALL $1\$" "$NR_LOG" || true; }
# nr_expect DESCRIPTION CREATES COMMENTS CLOSES [fail]: the count of each write call, and exit 0 (or non-zero with "fail").
nr_expect() {
  local desc="$1" got rc_ok=1
  got="create=$(nr_calls 'issue create') comment=$(nr_calls 'issue comment') close=$(nr_calls 'issue close') rc=$NR_RC"
  if [ "${5-}" = fail ]; then [ "$NR_RC" -ne 0 ] || rc_ok=0; else [ "$NR_RC" -eq 0 ] || rc_ok=0; fi
  if [ "$rc_ok" -eq 1 ] && [ "${got% rc=*}" = "create=$2 comment=$3 close=$4" ]; then ok "$desc"; else bad "$desc ($got)"; fi
}
body_has() { grep -qxF -- "$1" "$NR_LOG.body"; }
nr_comment_target() { grep -qxF "  ARG $1" < <(awk '/^CALL issue comment/ { c = 1; next } c && /^CALL/ { exit } c' "$NR_LOG"); }

# Fixtures for `gh issue list --json number,title,author`.
# list_item NUMBER LOGIN IS_BOT TITLE: one issue (LOGIN "null" makes the author null, as for a deleted user).
list_item() {
  if [ "$2" = null ]; then
    printf '{"number": %s, "title": "%s", "author": null}' "$1" "$4"
  else
    printf '{"number": %s, "title": "%s", "author": {"is_bot": %s, "login": "%s"}}' "$1" "$4" "$3" "$2"
  fi
}
# mk_list FILE ITEM...: a JSON array of the items.
mk_list() {
  local f="$1" sep="" i
  shift
  printf '[' > "$f"
  for i in "$@"; do printf '%s%s' "$sep" "$i" >> "$f"; sep=","; done
  printf ']\n' >> "$f"
}
# Jobs API fixtures. The first is modelled on real run 50285545488, the rest vary it.
cat > "$NR_FX/jobs-real.json" <<'JSON'
{"total_count":1,"jobs":[{"id":155102422306,"run_id":50285545488,"workflow_name":"macOS tests","head_branch":"main","status":"completed","conclusion":"failure","name":"Swift tests","steps":[
{"name":"Set up job","status":"completed","conclusion":"success","number":1},
{"name":"Toolchain versions","status":"completed","conclusion":"success","number":2},
{"name":"Run actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1","status":"completed","conclusion":"success","number":3},
{"name":"Run tests","status":"completed","conclusion":"failure","number":4},
{"name":"Release build has no warnings","status":"completed","conclusion":"skipped","number":5},
{"name":"Failure summary","status":"completed","conclusion":"success","number":6},
{"name":"Upload logs","status":"completed","conclusion":"success","number":7},
{"name":"Post Run actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1","status":"completed","conclusion":"success","number":14},
{"name":"Complete job","status":"completed","conclusion":"success","number":15}],
"labels":["macos-26"],"runner_name":"GitHub Actions 1000004043"},
{"name":"Swift and hook tests","status":"completed","conclusion":"failure","steps":[
{"name":"Set up job","conclusion":"success"},{"name":"Every macOS job passed","conclusion":"failure"}]}]}
JSON
cat > "$NR_FX/jobs-nosteps.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"failure","steps":[]}]}
JSON
cat > "$NR_FX/jobs-nullsteps.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"failure","steps":null}]}
JSON
cat > "$NR_FX/jobs-timedout.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"timed_out","steps":[
{"name":"Set up job","conclusion":"success"},{"name":"Run tests","conclusion":"timed_out"},{"name":"Upload logs","conclusion":"success"}]}]}
JSON
cat > "$NR_FX/jobs-cancelled.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"cancelled","steps":[
{"name":"Set up job","conclusion":"success"},{"name":"Run tests","conclusion":"cancelled"},{"name":"Failure summary","conclusion":"skipped"}]}]}
JSON
cat > "$NR_FX/jobs-success.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"success","steps":[{"name":"Run tests","conclusion":"success"}]}]}
JSON
cat > "$NR_FX/jobs-inprogress.json" <<'JSON'
{"jobs":[{"name":"Swift tests","status":"completed","conclusion":"failure","steps":[{"name":"Run tests","conclusion":"failure"}]},
{"name":"Nightly failure report","status":"in_progress","conclusion":null,"steps":[{"name":"Open, update or close the nightly issue","status":"in_progress","conclusion":null}]}]}
JSON
cat > "$NR_FX/jobs-two.json" <<'JSON'
{"jobs":[{"name":"Swift tests","conclusion":"failure","steps":[
{"name":"Run tests","conclusion":"failure"},{"name":"Release build has no warnings","conclusion":"failure"}]}]}
JSON
cat > "$NR_FX/jobs-parts.json" <<'JSON'
{"jobs":[{"name":"Swift tests","conclusion":"cancelled","steps":[]},
{"name":"Hook, script and release checks","conclusion":"failure","steps":[{"name":"Run tests","conclusion":"failure"}]},
{"name":"Swift and hook tests","conclusion":"failure","steps":[{"name":"Every macOS job passed","conclusion":"failure"}]}]}
JSON
cat > "$NR_FX/jobs-gate-only.json" <<'JSON'
{"jobs":[{"name":"Swift tests","conclusion":"success","steps":[{"name":"Run tests","conclusion":"success"}]},
{"name":"Swift and hook tests","conclusion":"failure","steps":[{"name":"Every macOS job passed","conclusion":"failure"}]}]}
JSON
printf 'this is not json\n' > "$NR_FX/jobs-garbage.json"
mk_list "$NR_FX/list-none.json"

nr_report_tests() {
  local f="$NR_FX/list-none.json" api="$NR_FX/jobs-real.json" bot
  run_nightly failure "$f" "$api"
  nr_expect "failure with no open issue opens exactly one issue, and no comment or close" 1 0 0
  check "new issue has the exact title" grep -qxF "  ARG $NR_TITLE" "$NR_LOG"
  check "new issue body has the run URL, the short commit and the failing step" bash -c "
    grep -qxF 'Run: $NR_URL' '$NR_LOG.body' && grep -qxF 'Commit: 0123456' '$NR_LOG.body' \
      && grep -qxF -- '- Swift tests / Run tests' '$NR_LOG.body'"
  check "the body names the logs artifacts of this run attempt as the upload step spells them" \
    grep -qF "artifacts $(artifact_for GROUP 2) of the run, where GROUP is unit or scripts" "$NR_LOG.body"
  check "the body says how long the logs are kept" grep -qF 'kept 14 days' "$NR_LOG.body"
  check_not "the gate is not listed beside the part that failed" grep -qF -e '- Swift and hook tests' "$NR_LOG.body"
  check "the jobs lookup is for this run" grep -qxF "  ARG repos/example/bellhop/actions/runs/777/jobs" "$NR_LOG"
  check "the issue list is open issues with author, no search" bash -c "
    grep -qxF '  ARG --state' '$NR_LOG' && grep -qxF '  ARG open' '$NR_LOG' && grep -qxF '  ARG number,title,author' '$NR_LOG' && ! grep -qF -e '--search' '$NR_LOG'"
  check "only the passing and skipped steps of the real payload are left out of the body" bash -c "
    ! grep -qF -e 'Set up job' -e 'Release build' -e 'Upload logs' -e unknown '$NR_LOG.body'"

  local human exact
  exact="$(list_item 42 app/github-actions true "$NR_TITLE")"
  mk_list "$NR_FX/l1.json" "$exact"
  run_nightly failure "$NR_FX/l1.json" "$api"
  nr_expect "failure with an open bot issue comments on it and creates nothing" 0 1 0
  check "the comment goes to that issue's number and carries the run URL and failing step" bash -c "
    awk '/^CALL issue comment/ { c = 1; next } c && /^CALL/ { exit } c' '$NR_LOG' | grep -qxF '  ARG 42' && grep -qxF 'Run: $NR_URL' '$NR_LOG.body' \
      && grep -qxF -- '- Swift tests / Run tests' '$NR_LOG.body'"
  for bot in app/github-actions 'github-actions[bot]' github-actions; do
    mk_list "$NR_FX/l2.json" "$(list_item 42 "$bot" true "$NR_TITLE")"
    run_nightly failure "$NR_FX/l2.json" "$api"
    nr_expect "the Actions bot login '$bot' is accepted" 0 1 0
  done
  for ignored in "someone:false" "github-actions[bot]:false" "someone-else[bot]:true" "xgithub-actions:true" "github-actions[bot]x:true" "app/github-actions-evil:true" "null:true"; do
    mk_list "$NR_FX/l3.json" "$(list_item 42 "${ignored%:*}" "${ignored#*:}" "$NR_TITLE")"
    run_nightly failure "$NR_FX/l3.json" "$api"
    nr_expect "an exact-title issue by '${ignored%:*}' (is_bot ${ignored#*:}) is ignored: a new issue is opened" 1 0 0
    run_nightly success "$NR_FX/l3.json" ""
    nr_expect "a passing nightly leaves that issue alone" 0 0 0
  done
  mk_list "$NR_FX/l4.json" "$(list_item 5 app/github-actions true "$NR_TITLE (old)")" "$(list_item 6 app/github-actions true "Something else")"
  run_nightly failure "$NR_FX/l4.json" "$api"
  nr_expect "a near-miss title and an unrelated bot issue are ignored" 1 0 0
  human="$(list_item 7 someone false "$NR_TITLE")"
  mk_list "$NR_FX/l5.json" "$human" "$exact"
  run_nightly failure "$NR_FX/l5.json" "$api"
  nr_expect "a human and a bot issue with the exact title: the bot's is commented on" 0 1 0
  check "it is the bot's number, not the human's" nr_comment_target 42
  mk_list "$NR_FX/l6.json" "$exact" "$(list_item 17 app/github-actions true "$NR_TITLE")"
  run_nightly failure "$NR_FX/l6.json" "$api"
  check "with several bot issues only the first is commented on" bash -c "
    [ \"\$(grep -c '^CALL issue comment\$' '$NR_LOG')\" -eq 1 ]" 
  check "  and it is the first one's number" nr_comment_target 42

  run_nightly success "$NR_FX/l1.json" ""
  nr_expect "success with an open issue comments, then closes it" 0 1 1
  check "the comment comes before the close, both on that issue, and names the run" bash -c "
    [ \"\$(grep '^CALL issue' '$NR_LOG' | tail -2 | tr '\n' ' ')\" = 'CALL issue comment CALL issue close ' ] && [ \"\$(grep -cxF '  ARG 42' '$NR_LOG')\" -eq 2 ] && grep -qF '$NR_URL' '$NR_LOG.body'"
  run_nightly success "$f" ""
  nr_expect "success with no open issue makes no create, comment or close call" 0 0 0

  run_nightly failure "$f" "$api" FAKE_LIST_FAIL=1
  nr_expect "a failing issue list fails the step and creates, comments and closes nothing" 0 0 0 fail
  run_nightly success "$f" "" FAKE_LIST_FAIL=1
  nr_expect "a failing issue list on a passing nightly fails the step too" 0 0 0 fail
  run_nightly failure "$f" "$api" FAKE_CREATE_FAIL=1
  nr_expect "a failing gh issue create fails the step" 1 0 0 fail
  run_nightly failure "$NR_FX/l1.json" "$api" FAKE_COMMENT_FAIL=1
  nr_expect "a failing comment on a failed nightly fails the step" 0 1 0 fail
  run_nightly success "$NR_FX/l1.json" "" FAKE_COMMENT_FAIL=1
  nr_expect "a failing comment on a passing nightly fails the step and the issue is not closed" 0 1 0 fail
  run_nightly success "$NR_FX/l1.json" "" FAKE_CLOSE_FAIL=1
  nr_expect "a failing close fails the step" 0 1 1 fail
  # The script's own `set -euo pipefail` is what stops a failing list: bash -e alone would see only jq/sed.
  sed 's/^set -euo pipefail$/set -eu/' "$TMP/nightly.sh" > "$TMP/nightly-nopipefail.sh"
  check "control: the mutated copy really lost pipefail" bash -c "! grep -qx 'set -euo pipefail' '$TMP/nightly-nopipefail.sh' && [ -s '$TMP/nightly-nopipefail.sh' ]"
  NR_SCRIPT="$TMP/nightly-nopipefail.sh"
  run_nightly failure "$f" "$api" FAKE_LIST_FAIL=1
  NR_SCRIPT="$TMP/nightly.sh"
  nr_expect "control: without pipefail a failing issue list would open a duplicate issue (hence set -euo pipefail)" 1 0 0

  # The failing-step filter, over each shape of jobs payload.
  run_nightly failure "$f" "$NR_FX/jobs-nosteps.json"
  check "a failed job with no steps is named '<job> / unknown'" body_has "- Swift tests / unknown"
  run_nightly failure "$f" "$NR_FX/jobs-nullsteps.json"
  check "a failed job with null steps is named '<job> / unknown'" body_has "- Swift tests / unknown"
  run_nightly failure "$f" "$NR_FX/jobs-timedout.json"
  check "a timed-out job and step is reported" body_has "- Swift tests / Run tests"
  check_not "  and its successful steps are not" grep -qF -e 'Set up job' -e 'Upload logs' "$NR_LOG.body"
  run_nightly failure "$f" "$NR_FX/jobs-cancelled.json"
  check "a cancelled job and step is reported" body_has "- Swift tests / Run tests"
  check_not "  and its skipped steps are not" grep -qF 'Failure summary' "$NR_LOG.body"
  run_nightly failure "$f" "$NR_FX/jobs-two.json"
  check "every failed step is listed" bash -c "
    grep -qxF -- '- Swift tests / Run tests' '$NR_LOG.body' && grep -qxF -- '- Swift tests / Release build has no warnings' '$NR_LOG.body'"
  run_nightly failure "$f" "$NR_FX/jobs-parts.json"
  check "each part that did not pass is listed, and nothing else" test "$(grep '^- ' "$NR_LOG.body")" = \
    $'- Swift tests / unknown\n- Hook, script and release checks / Run tests'
  run_nightly failure "$f" "$NR_FX/jobs-gate-only.json"
  check "with only the gate failed, the failing step is 'unknown'" test "$(grep '^- ' "$NR_LOG.body")" = '- unknown'
  run_nightly failure "$f" "$NR_FX/jobs-inprogress.json"
  check "the report job itself (null conclusion) is not listed" body_has "- Swift tests / Run tests"
  check_not "  nor named at all" grep -qF 'Nightly failure report' "$NR_LOG.body"
  run_nightly failure "$f" "$NR_FX/jobs-success.json"
  nr_expect "a failed result with only successful jobs in the payload still opens the issue" 1 0 0
  check "  with the failing step 'unknown'" body_has "- unknown"
  run_nightly failure "$f" ""
  nr_expect "failure with no jobs answer still opens the issue" 1 0 0
  check "  with the failing step 'unknown'" body_has "- unknown"
  run_nightly failure "$f" "$NR_FX/jobs-garbage.json"
  nr_expect "failure with a jobs answer that is not JSON still opens the issue" 1 0 0
  check "  with the failing step 'unknown'" body_has "- unknown"
  run_nightly failure "$f" "$api" FAKE_API_FAIL=1
  nr_expect "failure with a failing jobs lookup still opens the issue" 1 0 0
  check "  with the failing step 'unknown'" body_has "- unknown"
}

if [ -s "$TMP/nightly.sh" ]; then
  # Cancelled, skipped and empty results must not touch an issue, and do not need jq.
  for other in cancelled skipped ""; do
    mk_list "$NR_FX/l1.json" "$(list_item 42 app/github-actions true "$NR_TITLE")"
    run_nightly "$other" "$NR_FX/l1.json" "$NR_FX/jobs-real.json"
    nr_expect "result '${other:-empty}' touches no issue and exits 0" 0 0 0
    check "result '${other:-empty}' does not even call gh" bash -c "[ ! -s '$NR_LOG' ]"
  done
  if [ "$HAVE_JQ" -eq 1 ]; then
    nr_report_tests
  else
    skip "jq is not installed: the report script's jq-driven cases (issue lookup, failing-step filter, failure paths) are not run"
  fi
fi

# ---- Every workflow: pins ----
unpinned="$(grep -hE '^ *-? *uses: ' "$WF"/*.yml | grep -vE 'uses: [^@ ]+@[0-9a-f]{40}( |$)' || true)"
if [ -z "$unpinned" ]; then ok "every action in every workflow is pinned by a 40-character SHA"; else bad "unpinned actions: $unpinned"; fi
check_not "no workflow pipes a download into a shell" grep -Eq 'curl[^|]*\|[[:space:]]*(ba)?sh' "$WF"/*.yml

# ---- lint.yml and dependabot.yml ----
check "lint job runs on ubuntu-latest" grep -qx '    runs-on: ubuntu-latest' "$LINT"
check "lint also triggers on push" grep -q '^  push:' "$LINT"
mac_sha="$(grep -o 'actions/checkout@[0-9a-f]\{40\}' "$MACOS" | head -1)"
check "lint pins checkout to the same SHA as the macOS workflow" bash -c "[ -n '$mac_sha' ] && grep -q '$mac_sha' '$LINT'"
check "lint checkout does not persist credentials" grep -qx '          persist-credentials: false' "$LINT"
check "lint downloads are verified with sha256sum -c" bash -c "[ \"\$(grep -c 'sha256sum -c' '$LINT')\" -eq 2 ]"
check "lint runs actionlint and check-banned" bash -c "grep -qx '        run: actionlint' '$LINT' && grep -q 'scripts/check-banned.sh' '$LINT'"
# The tests of the checks are the `portable` group of scripts/test.sh (check-banned, ci-workflows, ci-changes),
# run once here and left out of the macOS jobs. Calling a stage script directly as well would run it twice.
check "lint 'Tests of the checks' runs exactly scripts/test.sh portable" \
  bash -c "[ \"\$(sed -n 's/^        run: //p' <<<\"\$1\")\" = 'scripts/test.sh portable' ]" _ "$(step_block "$LINT" "Tests of the checks")"
check_not "lint does not also call a portable stage script directly" \
  grep -Eq 'scripts/test-(check-banned|ci-workflows|ci-changes)\.sh' "$LINT"
# Every non-comment line that names scripts/test.sh counts, whether a one-line `run:` or a line inside
# a `run: |` block, so a second invocation cannot hide in a multi-line step.
lint_test_calls="$(grep -vE '^[[:space:]]*#' "$LINT" | grep -E 'scripts/test\.sh' || true)"
check "lint has exactly one run of scripts/test.sh, and it is 'portable'" \
  bash -c "[ \"\$(grep -c . <<<\"\$1\")\" -eq 1 ] && grep -Eq '^ *run: scripts/test\\.sh portable *\$' <<<\"\$1\"" _ "$lint_test_calls"
# A direct call of a portable stage in the macOS workflow would run it twice. A tripwire, not a proof: a call
# after `if`, `then`, `env VAR=` or `time` passes, which only costs a repeat run.
check_not "macOS workflow does not call a portable stage script directly" \
  bash -c "grep -vE '^[[:space:]]*#' '$MACOS' | grep -Eq '(^[[:space:]]*(- )?(run: )?|[[:space:]](ba)?sh[[:space:]]+|\./|[;&|][[:space:]]*)scripts/test-(check-banned|ci-workflows|ci-changes)\\.sh'"
for lint_step in "Install shellcheck and actionlint" shellcheck; do
  check_not "lint step '$lint_step' cannot skip or ignore failures" \
    grep -Eq '^        (if|continue-on-error):' <<<"$(step_block "$LINT" "$lint_step")"
done
for lint_step in actionlint "Banned content" "Tests of the checks"; do
  check_not "lint step '$lint_step' cannot ignore failures" \
    grep -q '^        continue-on-error:' <<<"$(step_block "$LINT" "$lint_step")"
  check "lint step '$lint_step' runs even if an earlier step failed (so each reports on its own)" bash -c "
    step_block() { awk -v want=\"- name: \$1\" 'index(\$0, want) { f = 1; print; next } f && /^ +- (name|uses):/ { exit } f { print }' '$LINT'; }
    step_block \"\$1\" | grep -qxF '        if: \${{ !cancelled() }}'" _ "$lint_step"
done
check "dependabot watches github-actions weekly" bash -c "grep -q 'package-ecosystem: github-actions' '$ROOT/.github/dependabot.yml' && grep -q 'interval: weekly' '$ROOT/.github/dependabot.yml'"

# The lint job shellchecks every script, with no exemptions, and that step is run for real when the
# installed shellcheck is the version the job pins (another version may report different warnings).
extract_run "$LINT" "shellcheck" > "$TMP/lint-shellcheck.sh"
check "lint shellcheck step checks every scripts/*.sh and the linked fakes at severity warning" \
  grep -qxF 'shellcheck --severity=warning scripts/*.sh scripts/signal-box.bash scripts/test-linked-fakes.bash scripts/test-fake-runner' "$TMP/lint-shellcheck.sh"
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
