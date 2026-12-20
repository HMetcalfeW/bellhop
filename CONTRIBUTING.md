# Contributing to Bellhop

Bellhop is a macOS app that lives in the notch and shows what your Claude Code and Codex sessions
are doing. Thanks for helping. This guide covers building and testing it, the rules every change
keeps, how a pull request moves, and (for maintainers) how a release is cut.

By taking part you agree to the [Code of Conduct](CODE_OF_CONDUCT.md). To report a vulnerability,
use the private route in [SECURITY.md](SECURITY.md), not a public issue.

## Set up

You need a Mac on macOS 14 or later with the Xcode Command Line Tools (`xcode-select --install`).
Full Xcode is not required. Bellhop is a SwiftPM package with no third-party dependencies.

```sh
git clone https://github.com/HMetcalfeW/bellhop.git
cd bellhop
swift build                                 # debug build
```

Where things live:

- `Sources/Bellhop/`: the app. `Theme.swift` holds every colour, text level and fill;
  `IslandView.swift` the layout; `RowText.swift` the words and counts on every row; `Marks.swift`
  the harness icon, state dot and hover fill; `Motion.swift` every timing and the Core Animation
  layers; `Session.swift` the hook-to-state rules; `Snapshot.swift` every rendered state.
- `Sources/BellhopHook/`: `bellhop-hook`, the hook binary and its installers.
  `Sources/BellhopSupport/`: code they share.
- `Tests/BellhopTests/`: Swift Testing (`import Testing`, `@Test`, `@Suite`).
- `scripts/test-*.sh|py`: end-to-end checks for the hook, release, relaunch, cask and helper scripts.
- `docs/screens/`: committed renders. `docs/remote/`: the phone page and its wire protocol
  (`PROTOCOL.md`). Design plans are not committed to the repo.

## Build and test

```sh
scripts/test.sh                       # the test gate: Swift tests, hook, release, cask, relaunch and helper scripts
scripts/test.sh mac                   # every stage except the three Linux-portable ones (the hosted macOS job)
scripts/test.sh portable              # only the check-banned, ci-workflows and ci-changes stages, no Swift (the hosted Static checks)
scripts/test.sh unit                  # Swift tests only, in two processes (see below)
scripts/test.sh unit --filter <Name>  # a focused Swift run, in one process
scripts/gate.sh [--runs 2]            # local release build, full tests under temp homes and snapshot render
scripts/gate.sh --post-status         # post `local-gate` after testing the exact clean HEAD
swift build -c release                # must finish with zero warnings
```

**Plain `swift test` runs 0 tests here.** With only the Command Line Tools it builds and passes
while running nothing. Use `scripts/test.sh`, which passes the flags that make Swift Testing work,
and check that its output reports a non-zero test count. A green run with no count is not a pass.

GitHub Actions runs **Swift and hook tests** and **Static checks** on every pull request to `main`.
The macOS job runs `scripts/test.sh mac`, which is every stage except the three that test Linux-portable
scripts (`scripts/test.sh portable`: check-banned, ci-workflows and ci-changes, run by **Static checks** on
Linux), and requires a zero-warning release build. A bare `scripts/test.sh` runs both groups. After the hosted
gate cutover, local builds and tests are optional for the gate. UI changes require a local
snapshot render and visual review. See [Pull requests](#pull-requests) for the required checks.

The Swift tests run as two `swift test` processes: pass A, everything except the suites listed in
`scripts/blocking-test-suites.txt`, in parallel; pass B, those suites, one test at a time. Suites that
wait on a socket, a child process or the main queue block a thread of the shared pool, and several at
once starve the rest of the run on a small machine. If you add a test that blocks a thread, add its
suite to that file (`BlockingTestRulesTests` tells you which). The count floor applies to both passes
together, and each pass must print its own passing count.

A documentation-only pull request skips the macOS job; see
[Pull requests](#pull-requests).

Do not run many builds at once. Several parallel builds and test runs can exhaust the per-user
process limit ("fork failed: resource temporarily unavailable"). Two at a time is a sensible cap.

### Tests

- Every behaviour change ships with tests for the positive and the negative case. A fix gets a test
  that fails without it.
- Tests never touch your real `~/.claude`, `~/.codex` or `~/Library/Application Support/Bellhop`.
  Point them at temp homes with `BELLHOP_HOME` and `CODEX_HOME`. Setting `HOME` is not enough,
  because `homeDirectoryForCurrentUser` ignores it.
- No wall-clock deadlines. Wait on the state change, or inject a clock or a seam; fixed waits pass
  alone and fail under a parallel run.
- Fixtures use the real command syntax of the tool they fake.
- A new script gets a `scripts/test-<name>.sh`, wired into `scripts/test.sh`, that uses fakes or a
  throwaway repo in a temp directory.

### Running the app and snapshots

Run Bellhop only as `--snapshot <dir>`. Any other launch (even `--help`) starts a second island
next to your own, and `scripts/build.sh install` and `scripts/demo.sh` drive the real app. To
render every state to PNG, build from the current PR revision and use a fresh temp directory.

```sh
(
  set -eu
  render_dir=$(mktemp -d)
  mkdir "$render_dir/bellhop" "$render_dir/codex"
  swift build -c release
  bin=$(swift build -c release --show-bin-path)
  BELLHOP_HOME="$render_dir/bellhop" CODEX_HOME="$render_dir/codex" \
    "$bin/Bellhop" --snapshot "$render_dir/snapshots"
  printf 'Snapshots in %s\n' "$render_dir/snapshots"
)
```

To see fake sessions in your own running copy, `scripts/demo.sh` fills the island with four sessions
in every state and `scripts/demo.sh clear` removes them. They drive the running app, so use them
only with your own installed copy, never in tests or CI.

For any UI change, render the snapshots locally and inspect the new and affected PNGs, including
the long-title and real notch fixtures. Render again after merging `main` into the UI branch.

Every shot listed in `Snapshot.swift` has a committed PNG in `docs/screens/`. Refresh the changed
shots for UI changes and commit them with the change. Committed renders use the fallback glyphs.
Keep `--local-icons` output and vendor icon files out of the repository.

UI work follows the Apple-native direction: a flat black island, settings inside the island, and
colour only on state dots, provider icons and the settings root tiles. All other text and fills are
`Theme` greys.

### Stable code signing

Bellhop drives Terminal.app through AppleScript, so macOS asks for Automation permission. An
ad-hoc signed build gets a new identity on every rebuild, so that permission can be re-asked or
silently lost. Create a local signing identity once:

```sh
scripts/make-signing-identity.sh
```

This makes a self-signed "Bellhop Local Signing" certificate in a dedicated keychain
(`~/Library/Keychains/bellhop-signing.keychain-db`), adds it to your keychain search list, and
trusts it for code signing only (user domain; nothing in the System keychain). `scripts/build.sh`
then signs with it automatically and falls back to ad-hoc if it is missing.
`codesign -d -r- build/Bellhop.app` should show `certificate leaf = H"..."` instead of `cdhash`.
Undo everything with `scripts/make-signing-identity.sh --remove`.

## Safety rules

Bellhop sits next to a developer's agents and sees their sessions, so these rules hold for every
change. [AGENTS.md](AGENTS.md) has the full list and the reasons.

- **No permission-skipping flags**, ever, in code or in commands Bellhop builds
  (`--dangerously-skip-permissions`, `--permission-mode`, `--dangerously-bypass-approvals-and-sandbox`, `-a never`).
- **Environment through an allowlist.** Read named keys only, never log or persist the environment,
  and comment any child process that inherits it.
- **Phone approval is opt-in and never auto-allows.** Anything other than a verified, signed
  `allow` produces no decision, and shell commands are never approvable remotely.
- **Credentials are never read.** No `~/.codex/auth.json`, Keychain items or OAuth tokens, and no
  direct calls to usage or OAuth endpoints. The default-off idle refresh setting permits only the
  documented read-only CLI quota checks. Test these with fakes and temporary homes.
- **No secrets and no third-party logos** in the repository, its logs or pull request text.
- Do not edit the owner's agent config (`~/.claude/settings.json`, `~/.codex/config.toml`,
  `~/.codex/hooks.json`) from tests or scripts, and do not install certificates in the System keychain.

## Pull requests

1. Fork the repository (or branch, if you have write access) from a fresh `main`.
2. Make the change with its tests. Keep the pull request to one concern, and fold related fixes
   into it rather than opening follow-ups.
3. Commit with a conventional message under 72 characters, such as `fix(relay): drop stale pairing`
   or `docs: clarify install`. Explain why in the body.
4. **Sign your commits and sign off on them:** `git commit -S --signoff`. Branch protection on
   `main` requires signed commits (see GitHub's guide to
   [signing commits](https://docs.github.com/en/authentication/managing-commit-signature-verification)).
   The sign-off adds a `Signed-off-by:` line and certifies the
   [Developer Certificate of Origin](https://developercertificate.org): that you wrote the change or
   have the right to submit it under the project's MIT licence.
5. Open a **draft** pull request against `main` using the template. Mark it ready once the required
   checks pass on the current revision, independent review has no high findings, and UI evidence has
   been inspected for UI changes.
6. Keep the branch up to date by merging `main` into it. Resolve every conversation before merge.
7. Use the checks required by live branch protection. After the [owner cutover](MAINTAINERS.md#hosted-pr-gate-cutover),
   GitHub Actions must report **Swift and hook tests** and **Static checks** green on the current
   PR revision. While `local-gate` is required, a maintainer runs `scripts/gate.sh --post-status` in a
   clean checkout of that exact commit. Use a fresh output directory for every run, including
   retries, or use the script's default temp directory. Post the status through the script and rerun
   the gate after any change to the PR head.
   A documentation-only change is the one exception: when the **Which checks apply** job reports it,
   **Swift and hook tests** is skipped by design and that skip counts as a pass. **Static checks** must
   still be green, and every other missing, pending, skipped, neutral, cancelled or failed check blocks.
   Only the documentation paths on the allowlist in [`scripts/ci-changes.sh`](scripts/ci-changes.sh)
   count as docs. `README.md`, `AGENTS.md`, `docs/screens/`, anything under `.github/` and every other
   path count as code, and a decision that fails or is empty runs the suite.
8. A maintainer reviews every pull request. Code-owner approval will be enforced via
   [CODEOWNERS](.github/CODEOWNERS). A maintainer squash-merges the reviewed revision.

Do not add `Co-Authored-By` trailers or "generated with" lines to commits, pull requests or files.

## Releasing (maintainers)

Pushing a `vX.Y.Z` tag builds, signs, notarizes and publishes a release, then updates the Homebrew
tap. The run waits for the owner's approval before it can use any signing secret. Only maintainers
release; see [MAINTAINERS.md](MAINTAINERS.md).

### One-time setup

1. **Developer ID certificate.** In Keychain Access, find "Developer ID Application: ...", expand it,
   select the certificate and its private key, and export both as a `.p12` with a password.
2. **Notary key.** In App Store Connect (Users and Access, Integrations), create a team API key with
   the Developer role. Download the `.p8` once, and note the key ID and the issuer ID.
3. **Tap token.** Create a fine-grained personal access token limited to `HMetcalfeW/homebrew-bellhop`
   with Contents: read and write.
4. **Tag ruleset.** In Settings, Rules, create a tag ruleset targeting `v*` that restricts
   creations, updates and deletions, and blocks force pushes, with only you (or the admin role) on
   the bypass list. A tag push runs the workflow file from the tagged commit, so this ruleset is
   what keeps a release tag off an unreviewed commit.
5. **Environment.** In the repo's Settings, Environments, create `release`. Add yourself as a
   required reviewer and restrict deployment to tags matching `v*`.
6. **Secrets.** Add each one to the `release` environment, reading the value from a file or the
   clipboard so it never appears in a terminal history or a chat:

   | Secret | Value |
   |---|---|
   | `DEVELOPER_ID_P12_BASE64` | the `.p12`, as `base64 -i cert.p12` |
   | `DEVELOPER_ID_P12_PASSWORD` | the `.p12` password |
   | `BELLHOP_DEVELOPER_ID` | the full identity name, `Developer ID Application: Name (TEAMID)` |
   | `NOTARY_API_KEY_P8_BASE64` | the `.p8`, as `base64 -i AuthKey.p8` |
   | `NOTARY_API_KEY_ID` | the key ID |
   | `NOTARY_API_ISSUER_ID` | the issuer ID |
   | `HOMEBREW_TAP_TOKEN` | the tap token |

   ```sh
   base64 -i cert.p12 | gh secret set DEVELOPER_ID_P12_BASE64 --env release --repo HMetcalfeW/bellhop
   gh secret set DEVELOPER_ID_P12_PASSWORD --env release --repo HMetcalfeW/bellhop   # prompts for the value
   ```

   Delete the `.p12` and `.p8` afterwards, or keep them in your password manager.

### Each release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` by PR, and merge it.
2. Tag the merge commit and push the tag:

   ```sh
   git fetch origin && git tag vX.Y.Z <main sha> && git push origin vX.Y.Z
   ```

3. Open the run under Actions, Release. Check that the run's commit is on `main` and is the commit
   you meant to release, then approve the deployment to `release`.

The workflow on `main` runs a guard job first, before the approval prompt and with no secrets. It
fails if the tag is not on `main`, does not match the Info.plist version, or already has a release.
A tag pushed on a branch that edits the workflow could skip that guard, so the tag ruleset (setup
step 4) and your check before approving are what stop that. The release publishes the zip and its checksum
with the install notes and the commits since the previous tag, then pushes `Casks/bellhop.rb` to the tap.

### If a run fails

- Before "Publish the GitHub release": fix the cause, delete the tag (`git push origin :vX.Y.Z`), and
  tag again.
- After the release is published but before the tap is updated: download the zip from the release
  and run `python3 scripts/update-homebrew-cask.py <zip> <tap checkout>`, then commit and push the tap by hand.
- If the run fails while uploading assets, `gh release create` can leave a draft release behind.
  Delete it (`gh release delete vX.Y.Z --repo HMetcalfeW/bellhop`) before you retry, because the
  guard refuses a tag that already has a release.
- If "Import the Developer ID certificate" fails the identity check, the runner may lack Apple's
  Developer ID G2 intermediate certificate. Export the `.p12` with the chain, or import the
  intermediate from Apple's PKI page (apple.com/certificateauthority) in that step.
- To release by hand instead, follow the next two sections.

### Packaging by hand

Run this from the repository root with your full Developer ID Application identity,
including its team ID, and the name of an existing `notarytool` profile. Use a `BUILD`
number higher than every previous public build.

```sh
BELLHOP_DEVELOPER_ID='Developer ID Application: …' BELLHOP_NOTARY_PROFILE='…' scripts/release.sh VERSION BUILD
```

The script writes the signed and notarized `build/releases/Bellhop-VERSION-BUILD.zip`.
After approving the release, upload that ZIP as an asset to the matching `vVERSION`
release on GitHub and publish it manually. Signing identities, team IDs and notary profiles come
from the environment at release time and are never written down.

### Maintaining the Homebrew tap by hand

After the official ZIP is uploaded, create the empty public `HMetcalfeW/homebrew-bellhop`
repository on GitHub if it does not exist, and clone it separately from Bellhop. For each
release, use the selected local ZIP and an existing tap checkout:

```sh
git clone https://github.com/HMetcalfeW/homebrew-bellhop.git ../homebrew-bellhop
VERSION=1.2.3
BUILD=45
ARCHIVE="build/releases/Bellhop-$VERSION-$BUILD.zip"
TAP_DIR="../homebrew-bellhop"
python3 scripts/update-homebrew-cask.py "$ARCHIVE" "$TAP_DIR"
```

Substitute the released version and build above. The generator checks the archive name,
bundle metadata and required executables, then writes `Casks/bellhop.rb` with the archive's
SHA-256. It does not verify provenance or signing; use the approved release artifact.
Download the public asset and compare it byte for byte with the selected ZIP, then review
the cask's version and SHA-256 against the download:

```sh
(
  set -e
  download="$(mktemp "${TMPDIR:-/tmp}/bellhop-release.XXXXXXXX")"
  trap 'rm -f "$download"' EXIT
  curl -q -fL "https://github.com/HMetcalfeW/bellhop/releases/download/v$VERSION/Bellhop-$VERSION-$BUILD.zip" -o "$download"
  cmp "$ARCHIVE" "$download"
  shasum -a 256 "$download"
  git -C "$TAP_DIR" diff -- Casks/bellhop.rb
  git -C "$TAP_DIR" add Casks/bellhop.rb
  git -C "$TAP_DIR" diff --cached -- Casks/bellhop.rb
)
```

Review the staged cask before publishing the tap. Repeat the generation and verification
for every release, including a new build of the same version.
