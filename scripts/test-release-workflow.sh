#!/usr/bin/env bash
# Static checks for .github/workflows/release.yml. The workflow itself only runs on a tag push, so
# these guard its safety properties. Each check also runs against a broken copy, so a check that
# stops checking fails here. Plain grep and awk: PyYAML is not on macOS by default.
set -euo pipefail
cd "$(dirname "$0")/.."

workflow=.github/workflows/release.yml
expected_secrets='BELLHOP_DEVELOPER_ID DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD HOMEBREW_TAP_TOKEN NOTARY_API_ISSUER_ID NOTARY_API_KEY_ID NOTARY_API_KEY_P8_BASE64'

# Prints one line per problem and returns non-zero when there is any.
check_workflow() {
  local file="$1" problems=0 line
  problem() { echo "  $*"; problems=1; }

  # Trigger: pushed vX.Y.Z tags and nothing else.
  local trigger
  trigger="$(awk '/^on:/ {on=1; next} /^[^ #]/ {on=0} on' "$file")"
  grep -qF "tags: ['v[0-9]+.[0-9]+.[0-9]+']" <<<"$trigger" || problem "trigger is not the vX.Y.Z tag filter"
  grep -Eq '^  push:' <<<"$trigger" || problem "trigger is not a push"
  [ "$(grep -Ec '^  [a-z_]+:' <<<"$trigger")" = 1 ] || problem "more than one trigger"
  ! grep -Eq 'branches|pull_request|workflow_dispatch|schedule' <<<"$trigger" || problem "trigger allows more than tags"

  local guard_job release_job
  guard_job="$(awk '/^  guard:/ {on=1; next} /^  [a-z_-]+:/ {on=0} on' "$file")"
  release_job="$(awk '/^  release:/ {on=1; next} /^  [a-z_-]+:/ {on=0} on' "$file")"
  grep -Eq '^    environment: release$' <<<"$release_job" || problem "the release job is not in the release environment"
  grep -Eq '^    needs: guard$' <<<"$release_job" || problem "the release job does not need the guard job"
  ! grep -Eq '^    (if|continue-on-error):' <<<"$release_job" ||
    problem "the release job overrides the successful guard requirement"
  ! grep -Eq 'environment:|secrets\.' <<<"$guard_job" || problem "the guard job has an environment or a secret"
  local browser
  browser="$(awk '/^      - name: Test phone browser$/ {on=1; next} /^      - / {on=0} on' <<<"$guard_job")"
  [ "$browser" = '        run: node --test docs/remote/*.test.mjs docs/remote/app/*.test.mjs' ] && ! grep -Eq '^    continue-on-error:' <<<"$guard_job" ||
    problem "the guard must run both phone browser suites and block signing on failure"
  grep -Eq '^concurrency:' "$file" || problem "no concurrency group"
  grep -Eq '^    permissions:$' "$file" || problem "job has no permissions block"
  [ "$(grep -c 'contents: write' <<<"$release_job")" = 1 ] && ! grep -q 'contents: write' <<<"$guard_job" ||
    problem "contents: write must be on the release job only"
  ! grep -Eq '^permissions:.*(write|read-all)' "$file" || problem "workflow-level permissions are not minimal"

  while IFS= read -r line; do
    [[ "$line" =~ uses:[[:space:]]+[^[:space:]@]+@[0-9a-f]{40}([[:space:]]|$) ]] || problem "action not pinned to a 40-hex SHA: $line"
  done < <(grep -E '^[[:space:]-]*uses:' "$file")

  ! grep -Eq 'set[[:space:]]+(-[a-z]*x|.*xtrace)|bash[[:space:]]+-[a-z]*x' "$file" || problem "shell tracing (set -x) is on"
  # Every line of every run command, including block scalars, must be free of expressions.
  local commands
  commands="$(awk '
    /^[[:space:]]*run:/ {
      match($0, /^[[:space:]]*/); indent = RLENGTH
      sub(/^[[:space:]]*run:[[:space:]]*/, ""); if ($0 !~ /^[|>][-+]?$/) print
      block = 1; next
    }
    block { match($0, /^[[:space:]]*/); if ($0 ~ /[^[:space:]]/ && RLENGTH <= indent) block = 0; else { print; next } }
  ' "$file")"
  [ -n "$commands" ] || problem "found no run commands to check"
  ! grep -Fq '${{' <<<"$commands" || problem "an expression is expanded inside a run command"
  [ "$(grep -c 'persist-credentials: false' "$file")" = "$(grep -Ec '^[[:space:]-]*uses: actions/checkout@' "$file")" ] ||
    problem "a checkout keeps its credentials"
  ! grep -Eq 'echo[^#]*\$\{?(DEVELOPER_ID_P12|NOTARY_API|HOMEBREW_TAP_TOKEN|keychain_password|header)' <<<"$(grep -v 'add-mask' "$file")" || problem "a secret is echoed"

  # GitHub rejects the whole file (a failed run with no jobs) if job-level env uses the runner context.
  ! grep -Eq '^      [A-Z_]+: .*\$\{\{ *runner\.' "$file" || problem "job-level env uses the runner context, which GitHub rejects"

  # The tap auth header is masked and reaches git through its environment, not its arguments.
  grep -Fq 'echo "::add-mask::$header"' "$file" || problem "the tap auth header is not masked"
  grep -Fq 'GIT_CONFIG_VALUE_0="Authorization: Basic $header"' "$file" || problem "the tap auth header is not passed through GIT_CONFIG_VALUE_0"
  ! grep -Fq 'http.extraheader=' "$file" || problem "the tap auth header is in a git argument"

  # Tag and version guards.
  grep -Fq '[[ "$TAG" =~ ^v((0|' "$file" || problem "the tag pattern is not anchored"
  grep -Fq '))$ ]]' "$file" || problem "the tag pattern has no end anchor"
  grep -Fq '[ "$plist_version" = "$version" ]' "$file" || problem "the tag is not compared with the Info.plist version"
  [ "$(grep -Fc '[ "$(git rev-parse HEAD)" = "$GITHUB_SHA" ]' "$file")" -ge 2 ] || problem "the checkout commit is not checked in both jobs"

  # Secrets: only the documented names, each passed as `NAME: ${{ secrets.NAME }}` in a step env.
  local used
  used="$(grep -o 'secrets\.[A-Z0-9_]*' "$file" | sed 's/^secrets\.//' | sort -u | tr '\n' ' ')"
  [ "$used" = "$(printf '%s ' $expected_secrets)" ] || problem "secrets used differ from the documented list: $used"
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]+([A-Z0-9_]+):[[:space:]]+\$\{\{[[:space:]]+secrets\.([A-Z0-9_]+)[[:space:]]+\}\}$ && "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ]] ||
      problem "secret not passed as a plain step env entry: $line"
  done < <(grep 'secrets\.' "$file")

  # The guards run before the first step that sees a secret.
  local guard first_secret
  guard="$(grep -n 'git merge-base --is-ancestor' "$file" | head -1 | cut -d: -f1)"
  first_secret="$(grep -n 'secrets\.' "$file" | head -1 | cut -d: -f1)"
  { [ -n "$guard" ] && [ -n "$first_secret" ] && [ "$guard" -lt "$first_secret" ]; } || problem "the main-ancestry guard does not come before the first secret"
  grep -q 'CFBundleShortVersionString' "$file" || problem "no Info.plist version guard"
  grep -q 'CFBundleVersion' "$file" || problem "BUILD is not read from Info.plist"

  grep -Eq 'scripts/release\.sh "\$VERSION" "\$BUILD"' "$file" || problem "scripts/release.sh is not run with VERSION and BUILD"
  grep -q 'gh release create' "$file" || problem "no gh release create"
  grep -q 'scripts/update-homebrew-cask.py' "$file" || problem "the tap is not updated with update-homebrew-cask.py"

  # The cleanup step runs on failure and removes the keychain and the key files.
  local cleanup
  cleanup="$(awk '/^      - name: Remove the keychain/ {on=1; print; next} /^      - / {on=0} on' "$file")"
  grep -Eq '^        if: always\(\)$' <<<"$cleanup" || problem "cleanup step is missing if: always()"
  grep -q 'security delete-keychain' <<<"$cleanup" || problem "cleanup does not delete the keychain"
  grep -q 'developer-id.p12' <<<"$cleanup" || problem "cleanup does not remove the certificate file"
  grep -q 'notary-api-key.p8' <<<"$cleanup" || problem "cleanup does not remove the notary key file"
  return "$problems"
}

work="$(mktemp -d "${TMPDIR:-/tmp}/bellhop-release-workflow.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "real workflow"
if ! output="$(check_workflow "$workflow")"; then
  echo "FAIL: $workflow"
  echo "$output"
  exit 1
fi

# Each mutation breaks one property, and the check has to notice.
expect_failure() {
  local name="$1" expression="$2"
  sed -E "$expression" "$workflow" > "$work/$name.yml"
  if cmp -s "$workflow" "$work/$name.yml"; then
    echo "FAIL: mutation '$name' did not change the workflow"
    exit 1
  fi
  if reasons="$(check_workflow "$work/$name.yml")"; then
    echo "FAIL: the checks accept a workflow with: $name"
    exit 1
  fi
  echo "rejects: $name ->$(head -1 <<<"$reasons")"
}
expect_failure branch-trigger "s/^    tags: .*/    branches: [main]/"
expect_failure extra-trigger "s/^on:/on:\n  workflow_dispatch:/"
expect_failure no-environment "s/^    environment: release/    environment: other/"
expect_failure unpinned-action "s/(uses: actions\/checkout)@[0-9a-f]{40}.*/\1@v7/"
expect_failure short-sha "s/(uses: actions\/checkout)@[0-9a-f]{40}/\1@3d3c42e/"
expect_failure shell-trace "s/^          set -euo pipefail/          set -euxo pipefail/"
expect_failure cleanup-not-always "s/^        if: always\(\)$/        if: success()/"
expect_failure no-release-script "s/scripts\/release\.sh/scripts\/other.sh/"
expect_failure unknown-secret "s/HOMEBREW_TAP_TOKEN/OTHER_TOKEN/g"
expect_failure inline-secret "s/^        run: scripts\/release.sh.*/        run: echo \${{ secrets.NOTARY_API_KEY_ID }}/"
expect_failure echoed-secret 's/^          rm -f "\$p12"/          echo "\$DEVELOPER_ID_P12_PASSWORD"/'
expect_failure broad-permissions "s/^permissions: \{\}/permissions: write-all/"
expect_failure no-concurrency "s/^concurrency:/xconcurrency:/"
expect_failure no-merge-guard "s/git merge-base --is-ancestor/git log/"
expect_failure expression-in-block "s/^          version=\"\\\$\{BASH_REMATCH\[1\]\}\"/          version=\"\\\${{ github.ref_name }}\"/"
expect_failure kept-credentials "s/persist-credentials: false/persist-credentials: true/"
expect_failure unmasked-header "s/add-mask::\\\$header/add-mask::x/"
expect_failure echoed-header 's/^          tap="\$RUNNER_TEMP\/homebrew-bellhop"/          echo "\$header"/'
expect_failure header-in-argv 's/^( *)GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader \\/\1git -c http.extraheader=x \\/'
expect_failure unanchored-tag "s/=~ \\^v\\(/=~ v(/"
expect_failure no-version-compare 's/\[ "\$plist_version" = "\$version" \]/true/'
expect_failure no-sha-check "s/= \"\\\$GITHUB_SHA\"/= \"\\\$GITHUB_REF\"/"
expect_failure guard-environment "s/^  guard:/  guard:\n    environment: release/"
expect_failure guard-secret "s/^(          GH_TOKEN: .*)/\1\n          HOMEBREW_TAP_TOKEN: \\\${{ secrets.HOMEBREW_TAP_TOKEN }}/"
expect_failure runner-context-in-env "s/^      NOTARY_PROFILE: .*/      NOTARY_PROFILE: \\\${{ runner.temp }}/"
expect_failure release-without-guard "s/^    needs: guard/    needs: []/"
expect_failure release-on-failing-guard "s/^    needs: guard/    needs: guard\n    if: always()/"
expect_failure no-browser-tests 's@^        run: node --test docs/remote/.*$@        run: true@'
expect_failure legacy-only-browser-tests 's@^        run: node --test docs/remote/.*$@        run: node --test docs/remote/relay.test.mjs@'
expect_failure ignored-browser-failure 's@^        run: node --test docs/remote/.*$@&\n        continue-on-error: true@'

echo "PASS: release workflow checks"
