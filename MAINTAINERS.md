# Maintainers

| Name | GitHub | Role |
|---|---|---|
| Hunter Metcalfe | [@HMetcalfeW](https://github.com/HMetcalfeW) | Lead maintainer and code owner |

## What maintainers own

- **Merges.** Every change to `main` goes through a pull request that a maintainer reviews and that
  passes live branch protection on its current revision. See [Pull requests](CONTRIBUTING.md#pull-requests).
  Code-owner approval will be enforced. Maintainers squash-merge.
- **Releases.** Cutting a version, the release workflow and its approval, the Homebrew tap. See
  [Releasing](CONTRIBUTING.md#releasing-maintainers).
- **Signing.** The Developer ID certificate, the notary key and the release secrets. They are
  held by the maintainer and never written into the repository.
- **Security reports.** Triage and fixes for reports made through
  [SECURITY.md](SECURITY.md).
- **Conduct.** Enforcement of the [Code of Conduct](CODE_OF_CONDUCT.md).

Contributors do not need to be maintainers to help: see [CONTRIBUTING.md](CONTRIBUTING.md).

## Hosted PR gate cutover

The repository owner runs this once, after independent review and after verifying that **Swift and
hook tests** and **Static checks** passed for the current PR revision from GitHub Actions (app
`15368`). Live branch protection determines the required checks throughout the transition.

Use the reviewed checkout and run the blocks in the same terminal from the repository root.
The first block saves the full protection response and the rollback payload in a private temp
directory. It stops before the PATCH if the required checks differ from the expected `local-gate`
status with no app binding and `strict` set to `false`. The PATCH sends only the checked-in checks
array to GitHub's [status check protection endpoint](https://docs.github.com/en/rest/branches/branch-protection#update-status-check-protection).

```bash
protection=repos/HMetcalfeW/bellhop/branches/main/protection
backup_dir=$(mktemp -d)
(
  set -euo pipefail
  printf 'Protection backup directory %s\n' "${backup_dir:?}"
  gh api "$protection" > "$backup_dir/before.json"
  jq -e '.required_status_checks |
    .strict == false and .contexts == ["local-gate"] and
    .checks == [{context: "local-gate", app_id: null}]' "$backup_dir/before.json" >/dev/null
  jq '.required_status_checks | {checks: [.checks[] | .app_id |= (. // -1)]}' \
    "$backup_dir/before.json" > "$backup_dir/rollback.json"
  gh api --method PATCH "$protection/required_status_checks" \
    --input .github/required-status-checks.json >/dev/null
)
```

Read back `main` protection. The verifier checks both context names, both app IDs, `strict: false`,
and every other protection against the saved response. If the PATCH reports a network error, read
back before retrying. Investigate any verification failure before proceeding.

```bash
verify_status_checks() (
  set -euo pipefail
  gh api "$protection" | jq -e \
    --slurpfile before "${backup_dir:?}/before.json" --slurpfile expected "$1" '
      del(.required_status_checks) == ($before[0] | del(.required_status_checks)) and
      (.required_status_checks |
        .strict == false and
        (.contexts | sort) == ($expected[0].checks | map(.context) | sort) and
        (.checks | sort_by(.context)) == ($expected[0].checks |
          map(if .app_id == -1 then .app_id = null else . end) | sort_by(.context)))'
)
verify_status_checks .github/required-status-checks.json
```

To roll back, use the saved payload. GitHub's write API uses `-1` to restore a check with no app
binding. The readback represents that binding as `null`. Verify the hosted configuration before
the rollback write, then verify the restored checks and the rest of branch protection.

```bash
verify_status_checks .github/required-status-checks.json &&
  gh api --method PATCH "$protection/required_status_checks" \
    --input "$backup_dir/rollback.json" >/dev/null &&
  verify_status_checks "$backup_dir/rollback.json"
```
