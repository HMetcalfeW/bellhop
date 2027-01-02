#!/usr/bin/env bash
# Static checks of release.yml's safety properties, since that workflow only runs on a tag push. The checks
# also run against broken copies, which they must reject. It uses grep and awk, because macOS has no PyYAML.
set -euo pipefail
# shellcheck source=scripts/signal-box.bash
. "$(dirname "$0")/signal-box.bash"
cd "$(dirname "$0")/.."

workflow=.github/workflows/release.yml
expected_secrets='BELLHOP_DEVELOPER_ID DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD HOMEBREW_APP_PRIVATE_KEY NOTARY_API_ISSUER_ID NOTARY_API_KEY_ID NOTARY_API_KEY_P8_BASE64 SPARKLE_ED_PRIVATE_KEY'

step() {
  awk -v heading="      - name: $2" '$0 == heading {on=1; next} /^      - / {on=0} on' "$1"
}

# Prints one line per problem and returns non-zero when there is any.
check_workflow() {
  local file="$1" problems=0 line
  problem() { echo "  $*"; problems=1; }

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
  ! grep -Eq 'environment:|secrets\.' <<<"$guard_job" || problem "the guard job has an environment or a secret"
  grep -Eq '^concurrency:' "$file" || problem "no concurrency group"
  grep -Eq '^    permissions:$' "$file" || problem "job has no permissions block"
  local release_permissions
  release_permissions="$(awk '/^    permissions:$/ {on=1; next}
    /^    [^ ]/ {on=0} on && NF && !/^[[:space:]]*#/' <<<"$release_job")"
  [ "$release_permissions" = '      contents: write' ] ||
    problem "the release job must have only contents: write, without OIDC or other permissions"
  ! grep -q 'contents: write' <<<"$guard_job" || problem "the guard job must not have contents: write"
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
  ! grep -Eq 'echo[^#]*\$\{?(DEVELOPER_ID_P12|NOTARY_API|HOMEBREW_APP_PRIVATE_KEY|HOMEBREW_TAP_TOKEN|keychain_password|header|SPARKLE_ED_PRIVATE_KEY)' <<<"$(grep -v 'add-mask' "$file")" || problem "a secret is echoed"

  # GitHub rejects the whole file (a failed run with no jobs) if job-level env uses the runner context.
  ! grep -Eq '^      [A-Z_]+: .*\$\{\{ *runner\.' "$file" || problem "job-level env uses the runner context, which GitHub rejects"

  local tap_update
  tap_update="$(step "$file" 'Update the Homebrew tap')"
  grep -Fq 'echo "::add-mask::$header"' <<<"$tap_update" || problem "the tap auth header is not masked"
  grep -Fq 'GIT_CONFIG_VALUE_0="Authorization: Basic $header"' <<<"$tap_update" || problem "the tap auth header is not passed through GIT_CONFIG_VALUE_0"
  ! grep -Fq 'http.extraheader=' "$file" || problem "the tap auth header is in a git argument"

  grep -Fq '[[ "$TAG" =~ ^v((0|' "$file" || problem "the tag pattern is not anchored"
  grep -Fq '))$ ]]' "$file" || problem "the tag pattern has no end anchor"
  grep -Fq '[ "$plist_version" = "$version" ]' "$file" || problem "the tag is not compared with the Info.plist version"
  [ "$(grep -Fc '[ "$(git rev-parse HEAD)" = "$GITHUB_SHA" ]' "$file")" -ge 2 ] || problem "the checkout commit is not checked in both jobs"

  local used tap_key_input
  # shellcheck disable=SC2016 # Match the literal Actions expression.
  tap_key_input='          private-key: ${{ secrets.HOMEBREW_APP_PRIVATE_KEY }}'
  used="$(grep -o 'secrets\.[A-Z0-9_]*' "$file" | sed 's/^secrets\.//' | sort -u | tr '\n' ' ')"
  [ "$used" = "$(printf '%s ' $expected_secrets)" ] || problem "secrets used differ from the documented list: $used"
  while IFS= read -r line; do
    [[ "$line" != "$tap_key_input" ]] || continue
    [[ "$line" =~ ^[[:space:]]+([A-Z0-9_]+):[[:space:]]+\$\{\{[[:space:]]+secrets\.([A-Z0-9_]+)[[:space:]]+\}\}$ && "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ]] ||
      problem "secret not passed as a plain step env entry: $line"
  done < <(grep 'secrets\.' "$file")

  local guard first_secret
  guard="$(grep -n 'git merge-base --is-ancestor' "$file" | head -1 | cut -d: -f1)"
  first_secret="$(grep -n 'secrets\.' "$file" | head -1 | cut -d: -f1)"
  { [ -n "$guard" ] && [ -n "$first_secret" ] && [ "$guard" -lt "$first_secret" ]; } || problem "the main-ancestry guard does not come before the first secret"
  grep -q 'CFBundleShortVersionString' "$file" || problem "no Info.plist version guard"
  grep -q 'CFBundleVersion' "$file" || problem "BUILD is not read from Info.plist"
  # shellcheck disable=SC2016 # Match literal workflow shell code.
  grep -Fq 'scripts/check-newer-release.sh "$previous" "$version" "$build"' <<<"$guard_job" ||
    problem "the guard does not check that version and build advance"

  grep -Eq 'scripts/release\.sh "\$VERSION" "\$BUILD"' "$file" || problem "scripts/release.sh is not run with VERSION and BUILD"
  grep -q 'scripts/update-homebrew-cask.py' <<<"$tap_update" || problem "the tap is not updated with update-homebrew-cask.py"

  local tap_mint expected_tap_mint tap_update_env
  tap_mint="$(step "$file" 'Get a token for the Homebrew tap' | awk 'NF && !/^[[:space:]]*#/')"
  # shellcheck disable=SC2016 # Match the exact pin, credential expressions, target and scope.
  expected_tap_mint='        id: tap
        uses: actions/create-github-app-token@acaece7d8da19e4b5d04e168913c70a76932682e # v3.5.0
        with:
          client-id: ${{ vars.HOMEBREW_APP_CLIENT_ID }}
'"$tap_key_input"'
          owner: HMetcalfeW
          repositories: homebrew-bellhop
          permission-contents: write'
  [ "$tap_mint" = "$expected_tap_mint" ] ||
    problem "the tap token step must use the pinned action and exact credentials, repository and permissions"
  [ "$(grep -Fic 'HOMEBREW_APP_PRIVATE_KEY' "$file")" = 1 ] ||
    problem "the Homebrew App private key is not confined to the token step"
  tap_update_env="$(awk '/^        env:$/ {on=1; next}
    /^        [^ ]/ {on=0} on && NF && !/^[[:space:]]*#/' <<<"$tap_update")"
  # shellcheck disable=SC2016 # Match the output expression and its shell consumer.
  [ "$tap_update_env" = '          HOMEBREW_TAP_TOKEN: ${{ steps.tap.outputs.token }}' ] &&
    grep -Fq 'header="$(printf '\''x-access-token:%s'\'' "$HOMEBREW_TAP_TOKEN" | base64)"' <<<"$tap_update" &&
    [ "$(tr -d '[:blank:]\047\042' < "$file" | grep -Eic 'steps(\.tap\.|\[tap\])')" = 1 ] ||
    problem "the App token output must feed the tap auth header only"

  local signing publication verification actual_order expected_order release_steps
  signing="$(step "$file" 'Sign the update and write the appcast')"
  publication="$(step "$file" 'Publish the GitHub release')"
  verification="$(step "$file" 'Check the published feed')"
  # shellcheck disable=SC2016 # Match the literal three-line stdin pipeline.
  grep -Fxq '          SPARKLE_ED_PRIVATE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY }}' <<<"$signing" &&
    [ "$(grep -cF 'SPARKLE_ED_PRIVATE_KEY' "$file")" = 3 ] &&
    grep -Fxq '        env:' <<<"$signing" || problem "the Sparkle secret is not confined to the signing step"
  # shellcheck disable=SC2016
  local pipeline='          printf '\''%s'\'' "$SPARKLE_ED_PRIVATE_KEY" |
            env -u SPARKLE_ED_PRIVATE_KEY \
              scripts/sign-update.sh "build/releases/Bellhop-$VERSION-$BUILD.zip" "$RUNNER_TEMP/appcast.xml"'
  [[ "$signing" = *"$pipeline"* ]] || problem "the Sparkle key must be sent through a pipe and removed from the environment"

  # shellcheck disable=SC2016
  grep -Fq 'gh release create "$TAG" "$dir/$base.zip" "$dir/$base.zip.sha256" "$RUNNER_TEMP/appcast.xml"' <<<"$publication" ||
    problem "the release does not publish the ZIP, checksum and signed appcast together"
  grep -Eq -- '(^|[[:space:]])--latest([[:space:]]|$)' <<<"$publication" &&
    ! grep -Eq -- '--(draft|prerelease)' <<<"$publication" || problem "the release is not marked latest stable"
  # shellcheck disable=SC2016
  grep -Fq 'https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml' <<<"$verification" &&
    grep -Fq 'curl ' <<<"$verification" &&
    grep -Fq 'for delay in ' <<<"$verification" &&
    grep -Fq 'cmp -s "$RUNNER_TEMP/appcast.xml" "$RUNNER_TEMP/public-appcast.xml"' <<<"$verification" ||
    problem "the published feed is not compared byte for byte with retries"
  expected_order='Build, sign, notarize and staple
Sign the update and write the appcast
Get a token for the Homebrew tap
Publish the GitHub release
Check the published feed
Update the Homebrew tap'
  actual_order="$(awk '/^      - name: / {print substr($0, 15)}' <<<"$release_job" | grep -Fx "$expected_order")"
  [ "$actual_order" = "$expected_order" ] || problem "the build, signing, token, publication, feed check and tap steps are out of order"
  release_steps="$(awk '/^      - / {print}' <<<"$release_job")"
  [[ "$release_steps" = *'      - name: Get a token for the Homebrew tap
      - name: Publish the GitHub release'* ]] || problem "the tap token must be minted immediately before publication"
  ! grep -Eq '^        (if:|continue-on-error:)' <<<"$publication"$'\n'"$verification"$'\n'"$tap_update" ||
    problem "publication, feed check and tap update must require success"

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
  local name="$1" expression="$2" expected_reason="${3-}"
  sed -E "$expression" "$workflow" > "$work/$name.yml"
  if cmp -s "$workflow" "$work/$name.yml"; then
    echo "FAIL: mutation '$name' did not change the workflow"
    exit 1
  fi
  if reasons="$(check_workflow "$work/$name.yml")"; then
    echo "FAIL: the checks accept a workflow with: $name"
    exit 1
  fi
  if [ -n "$expected_reason" ] && ! grep -Fq -- "$expected_reason" <<<"$reasons"; then
    printf 'FAIL: mutation %s did not report %s\n%s\n' "$name" "$expected_reason" "$reasons"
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
expect_failure unknown-secret "s/HOMEBREW_APP_PRIVATE_KEY/OTHER_TOKEN/g"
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
expect_failure guard-secret "s/^(          GH_TOKEN: .*)/\1\n          HOMEBREW_APP_PRIVATE_KEY: \\\${{ secrets.HOMEBREW_APP_PRIVATE_KEY }}/"
expect_failure runner-context-in-env "s/^      NOTARY_PROFILE: .*/      NOTARY_PROFILE: \\\${{ runner.temp }}/"
expect_failure release-without-guard "s/^    needs: guard/    needs: []/"
expect_failure missing-newer-check 's/scripts\/check-newer-release\.sh/echo/'
expect_failure misplaced-sparkle-secret 's/(          BELLHOP_NOTARY_PROFILE: .*)/\1\n          SPARKLE_ED_PRIVATE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY }}/'
expect_failure sparkled-key-in-environment 's/env -u SPARKLE_ED_PRIVATE_KEY/env/'
expect_failure echoed-sparkle-key 's/printf '\''%s'\'' "\$SPARKLE_ED_PRIVATE_KEY"/echo "$SPARKLE_ED_PRIVATE_KEY"/'
expect_failure unsigned-release 's/(gh release create .*sha256") "\$RUNNER_TEMP\/appcast.xml"/\1/'
expect_failure not-latest 's/ --latest$//'
expect_failure prerelease 's/ --latest$/ --latest --prerelease/'
expect_failure draft 's/ --latest$/ --latest --draft/'
expect_failure unchecked-feed 's/cmp -s/true/'
expect_failure unretried-feed 's/for delay in /for delay until /'
expect_failure wrong-feed 's@/latest/download/appcast.xml@/latest/download/another.xml@'
expect_failure feed-checked-before-publication 's/^      - name: Publish the GitHub release/      - name: Check the published feed\n      - name: Publish the GitHub release/'

tap_scope_reason='the tap token step must use the pinned action and exact credentials, repository and permissions'
tap_output_reason='the App token output must feed the tap auth header only'
expect_failure tap-app-id 's/client-id: /app-id: /' "$tap_scope_reason"
expect_failure tap-wrong-client-id 's/vars\.HOMEBREW_APP_CLIENT_ID/vars.OTHER_APP_CLIENT_ID/' "$tap_scope_reason"
expect_failure tap-key-missing '/^          private-key:/d' "$tap_scope_reason"
expect_failure tap-all-repositories '/^          repositories: homebrew-bellhop$/d' "$tap_scope_reason"
expect_failure tap-extra-scope 's/^(          permission-contents: write)$/\1\n          permission-issues: write/' "$tap_scope_reason"
expect_failure tap-oidc-enabled 's/^(      contents: write)$/\1\n      id-token: write/' \
  'the release job must have only contents: write'
# shellcheck disable=SC2016 # Preserve literal Actions expressions in the mutations.
expect_failure tap-key-in-build 's/^(          BELLHOP_NOTARY_PROFILE: .*)/\1\n          HOMEBREW_APP_PRIVATE_KEY: ${{ secrets.HOMEBREW_APP_PRIVATE_KEY }}/' \
  'the Homebrew App private key is not confined to the token step'
expect_failure tap-token-after-publication '
  /^      - name: Get a token for the Homebrew tap$/,/^      - name: Publish the GitHub release$/ {
    /^      - name: Publish the GitHub release$/! { H; d; }
  }
  /^      - name: Check the published feed$/ { x; p; x; }' \
  'the build, signing, token, publication, feed check and tap steps are out of order'
expect_failure step-between-token-and-publication 's/^(          permission-contents: write)$/\1\n\n      - run: "true"/' \
  'the tap token must be minted immediately before publication'
expect_failure tap-pat-fallback "s/steps\.tap\.outputs\.token/steps.tap.outputs.token || secrets.HOMEBREW_TAP_TOKEN/" "$tap_output_reason"
expect_failure tap-token-in-publication '/^      - name: Publish the GitHub release$/,/^      - name: Check the published feed$/s/github\.token/steps.tap.outputs.token/' "$tap_output_reason"
# shellcheck disable=SC2016
expect_failure tap-token-not-used 's/"\$HOMEBREW_TAP_TOKEN" \| base64/"\$GH_TOKEN" | base64/' "$tap_output_reason"
expect_failure tap-ignores-feed-failure 's/^(      - name: Update the Homebrew tap)$/\1\n        if: always()/' \
  'publication, feed check and tap update must require success'

# Execute the lookup portion of the checked-in guard with a local fake gh. No live release or
# token is needed to test the distinction between the first release and a broken latest lookup.
awk '/# A failed latest lookup/ {on=1} on {sub(/^          /, ""); print}
  /scripts\/check-newer-release.sh/ {exit}' "$workflow" > "$work/lookup.sh"
cat > "$work/gh" <<'STUB'
#!/bin/bash
case "$*" in
  'api --paginate --slurp repos/owner/example/releases?per_page=100')
    [ "${RELEASES-FAIL}" != FAIL ] || exit 1
    printf '%s\n' "$RELEASES" ;;
  'release view --repo owner/example --json assets,isDraft,isPrerelease,tagName')
    [ "${LATEST-FAIL}" != FAIL ] || exit 1
    printf '%s\n' "$LATEST" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$work/gh"

check_lookup() {
  local name="$1" expect="$2" output status=0
  output="$(PATH="$work:$PATH" TAG=v0.3.0 GITHUB_REPOSITORY=owner/example RELEASES="$3" LATEST="$4" \
    bash -euo pipefail -c 'version=0.3.0; build=3; source "$1"' bash "$work/lookup.sh" 2>&1)" || status=$?
  if [ "$expect" != "$status" ]; then
    printf 'FAIL: %s returned %s (expected %s)\n%s\n' "$name" "$status" "$expect" "$output" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "$name"
}

stable='[[{"tag_name":"v0.2.0","draft":false,"prerelease":false}]]'
latest='{"tagName":"v0.2.0","isDraft":false,"isPrerelease":false,"assets":[{"name":"Bellhop-0.2.0-2.zip"},{"name":"Bellhop-0.2.0-2.zip.sha256"}]}'
check_lookup 'confirmed first release' 0 '[[]]' FAIL
check_lookup 'first stable release after a prerelease' 0 '[[{"tag_name":"v0.3.0-rc.1","draft":false,"prerelease":true}]]' FAIL
check_lookup 'confirmed latest release with ZIP and checksum' 0 "$stable" "$latest"
check_lookup 'stable release on the second page' 0 "[[],${stable:1} " "$latest"
check_lookup 'list lookup failed' 1 FAIL FAIL
check_lookup 'malformed release list' 1 '[]' FAIL
check_lookup 'malformed release record' 1 '[[{"tag_name":"v0.2.0"}]]' FAIL
check_lookup 'latest lookup failed' 1 "$stable" FAIL
check_lookup 'latest ZIP missing' 1 "$stable" "${latest/Bellhop-0.2.0-2.zip\"/archive.zip\"}"
check_lookup 'latest ZIP ambiguous' 1 "$stable" "${latest/.zip.sha256/.zip}"
check_lookup 'latest ZIP tag mismatch' 1 "$stable" "${latest/Bellhop-0.2.0-2.zip/Bellhop-0.1.0-2.zip}"
check_lookup 'latest has a greater build' 1 "$stable" "${latest/Bellhop-0.2.0-2.zip/Bellhop-0.2.0-4.zip}"
check_lookup 'a draft already exists for this tag' 1 '[[{"tag_name":"v0.3.0","draft":true,"prerelease":false}]]' FAIL

echo "PASS: release workflow checks"
