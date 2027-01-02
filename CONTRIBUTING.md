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
scripts/test.sh mac                   # every stage except the three Linux-portable ones (what the hosted macOS jobs run; see below)
scripts/test.sh scripts               # every stage of `mac` except the Swift tests
scripts/test.sh portable              # only the check-banned, ci-workflows and ci-changes stages, no Swift (the hosted Static checks)
scripts/test.sh unit                  # Swift tests only, in two processes (see below)
scripts/test.sh unit --filter <Name>  # a focused Swift run, in one process
scripts/gate.sh [--runs 2]            # local release build, full tests under temp homes and snapshot render
scripts/gate.sh --post-status         # post `local-gate` after testing the exact clean HEAD
swift build -c release                # must finish with zero warnings
```

`scripts/test.sh` (every mode but `portable`) and `scripts/gate.sh` share two build slots on your Mac, so
at most two of these runs build at once. A run that finds both taken waits and says who holds them. Set
`BELLHOP_BUILD_SLOTS=off` to run without waiting.

**Plain `swift test` runs 0 tests here.** With only the Command Line Tools it builds and passes
while running nothing. Use `scripts/test.sh`, which passes the flags that make Swift Testing work,
and check that its output reports a non-zero test count. A green run with no count is not a pass.

GitHub Actions runs **Swift and hook tests** and **Static checks** on every pull request to `main`.
Two macOS jobs split `scripts/test.sh mac` between them, which is every stage except the three that test
Linux-portable scripts (`scripts/test.sh portable`: check-banned, ci-workflows and ci-changes, run by **Static
checks** on Linux): **Swift tests** (`unit`) and **Hook, script and release checks** (`scripts`, with a
zero-warning release build beside it). **Swift and hook tests** passes only when both do. On a pull request that changes
nothing the `test-entry` and `hang-guard` stages read (`scripts/ci-changes.sh` lists the paths), the second job
adds `--skip-runner-tests` and leaves out those two, which test only the test runner; pushes to `main` and the
nightly run keep them. On a pull request that changes only the app, its Swift tests (`IslandSurfaceTests.swift`
aside), renders, `README.md` or docs, that job runs its release build and no stage. A bare `scripts/test.sh` runs both `mac` and `portable`. After the hosted
gate cutover, local builds and tests are optional for the gate. UI changes require a local
snapshot render and visual review. See [Pull requests](#pull-requests) for the required checks.

On a pull request from a branch of this repository, **Swift tests** starts from the compiled output that
`main` saved; one from a fork builds from nothing. If a test fails only on that reused output, a maintainer
deletes `main`'s `swift-build-` cache entries, found with
`gh cache list --repo HMetcalfeW/bellhop --ref refs/heads/main --key swift-build- --sort created_at`, each
with `gh cache delete <id> --repo HMetcalfeW/bellhop` (deleting only the newest falls back to the one before
it), and re-runs the job, which then builds from nothing. Raising `v1` in the key in
`.github/workflows/macos-tests.yml` retires all entries.

The Swift tests run as two `swift test` processes: pass A, everything except the suites listed in
`scripts/blocking-test-suites.txt`, in parallel; pass B, those suites, one test at a time. Suites that
wait on a socket, a child process or the main queue block a thread of the shared pool, and several at
once starve the rest of the run on a small machine. If you add a test that blocks a thread, add its
suite to that file (`BlockingTestRulesTests` tells you which). Each pass must print its own passing count
and has its own count floor; `BELLHOP_TEST_MIN_TESTS` replaces the two floors with one on the total.

A documentation-only pull request skips the macOS jobs; see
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

### Responsiveness replay

Use the same Mac and release configuration for paired runs on the baseline and candidate, and repeat
each pair to see how much the timings vary. Record both tested revisions and the Mac and macOS version.

```sh
BELLHOP_REPLAY=1 BELLHOP_SWIFTPM_FLAGS='-c release --no-parallel' \
  scripts/test.sh unit --filter 'ResponsivenessReplayTests|LayoutReplayTests|deliveryReplayWithApproval'
```

The script isolates the test homes. The fixtures use fixed session data, simulated process facts and
temporary sockets. The delivery replay holds the first client's frame in 15- and 40-client bursts and
exercises both arrival orders for the approval. `delivery.connect-to-accept` covers the initial
connections up to the event server's active cap of 16. `delivery.connect-to-accept.held` includes the
fixture's deliberate backpressure after that cap. No live UI, provider, or process scan is involved.

Read sample count, median, p95, and maximum by stage. Layout samples time row construction and body
sizing separately. The `fixture-first` series records the first layout of each session-count fixture
in the shared process. The `warm-open` series recalculates the initial layout with a new island state
in each remaining iteration. Layout and main-queue timings are proxies for parts of the work before
a visible frame.

The store replay discards one warm-up per arm, then reports four pairs with alternating order.
Compare `whole-workload` with timing probes on and off to estimate their overhead. Both arms include
event generation, rollout writes, observation tracking, fixture metadata, state capture and workload
assertions. Replay construction, cleanup, paired outcome assertions and reporting are outside the
timer. `invalidating-operations` counts replay operations that triggered the store observer at
least once. With `BELLHOP_REPLAY` unset, CI checks fixture outcomes without elapsed-time thresholds.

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
   checks pass on the current revision, independent review has no open finding, low ones included, and
   UI evidence has been inspected for UI changes.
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
3. **Tap GitHub App.** Use the `homebrew-cartographer` GitHub App shared by Cartographer and
   Doorman. In its installation settings, include `HMetcalfeW/homebrew-bellhop` alongside the
   existing selected repositories and verify the App has Contents set to Read and write. Use the
   App's Client ID and a private key. The private key can authenticate for all of the App's
   installations. Bellhop's per-release token is limited to the Bellhop tap.
4. **Release protections.** In Settings, enable immutable releases. In Settings, Rules, create a
   tag ruleset targeting all tags that restricts creations, updates and deletions, and blocks force
   pushes. Restrict bypass to the release maintainer. A tag push runs the workflow from the tagged
   commit. Protecting every tag matters because a release marked latest controls the feed URL.
5. **Environment.** In the repo's Settings, Environments, create `release`. Add yourself as a
   required reviewer and restrict deployment to tags matching `v*`. Add the Client ID as the
   `HOMEBREW_APP_CLIENT_ID` environment variable.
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
   | `HOMEBREW_APP_PRIVATE_KEY` | the GitHub App's private key in PEM format |
   | `SPARKLE_ED_PRIVATE_KEY` | the Sparkle private signing key, piped directly from Keychain below |

   ```sh
   base64 -i cert.p12 | gh secret set DEVELOPER_ID_P12_BASE64 --env release --repo HMetcalfeW/bellhop
   gh secret set DEVELOPER_ID_P12_PASSWORD --env release --repo HMetcalfeW/bellhop   # prompts for the value
   ```

   Delete the `.p12` and `.p8` afterwards, or keep them in your password manager.

7. **Sparkle key.** From a checkout with the pinned Sparkle dependency, `swift build` fetches
   its tools. Run `.build/artifacts/sparkle/Sparkle/bin/generate_keys` once as the owner to create a
   key in your login Keychain. `generate_keys -p` prints the public key again. Add that public value
   as `SUPublicEDKey` in `Resources/Info.plist` through a PR. Back up the Keychain item ("Private key
   for signing Sparkle updates") in an encrypted backup, and pipe its private value into the
   protected environment secret:

   ```sh
   security find-generic-password -s https://sparkle-project.org -a ed25519 -w |
     gh secret set SPARKLE_ED_PRIVATE_KEY --env release --repo HMetcalfeW/bellhop
   ```

   Keep the private key out of files, terminal arguments and logs. The environment secret is
   write-only, so confirm you can restore the encrypted backup before the first release.

### Rehearse the first in-app update

The owner runs this with the real signing identities on the Mac before pushing the first updater
tag. Use a clean checkout with the real public key, the Developer ID and notary environment from
"Packaging by hand", and a separate macOS test account. The following versions are for rehearsal.
The two builds go through Apple notarization. Keep their archives and feed private.

```sh
scripts/release.sh 90.0.0 9000
scripts/release.sh 90.0.1 9001
work="$(mktemp -d)"
tools=.build/artifacts/sparkle/Sparkle/bin
cp build/releases/Bellhop-90.0.1-9001.zip "$work/"
security find-generic-password -s https://sparkle-project.org -a ed25519 -w |
  scripts/sign-update.sh "$work/Bellhop-90.0.1-9001.zip" "$work/original.xml"
sed 's|https://github.com/HMetcalfeW/bellhop/releases/download/v90.0.1/|http://127.0.0.1:8123/|' \
  "$work/original.xml" > "$work/appcast.xml"
"$tools/sign_update" "$work/appcast.xml"
"$tools/sign_update" --verify "$work/appcast.xml"
python3 -m http.server 8123 --bind 127.0.0.1 --directory "$work"
```

In the test account, install A (`90.0.0`) in its Applications folder. Before launching it, run
`defaults write dev.bellhop.app SUFeedURL http://127.0.0.1:8123/appcast.xml` in that account.

1. Open A and confirm Gatekeeper accepts it. Set up the hooks and change a setting. Use
   **Check for Updates** in Settings → About. First confirm the server receives the signed app's
   `appcast.xml` request. If transport is blocked, stop and use a trusted HTTPS test endpoint.
   Update the enclosure URL, re-sign the feed, and point `SUFeedURL` at that endpoint. Keep App
   Transport Security enabled. Once the feed request works, confirm B (`90.0.1`) appears in About
   and in the island.
2. Leave the offer alone, then open and close the island. Confirm A stays running and the test
   server receives no ZIP request. Click **Update & Restart** once. Confirm Bellhop downloads,
   installs and reopens as B, with the setting, hooks and running sessions intact.
3. In B, open **Settings → About**. Confirm **Feedback or Report an Issue** opens the GitHub
   chooser for bugs, suggestions and private security reports. Confirm the URL contains no
   session or machine data. Close the browser tab without filing anything.
4. Check that About offers to restore A. Cancel once and verify B stays installed. Disconnect
   the test feed, choose A again and click **Restore & Restart**. Confirm A reopens at the
   same path, the setting and hooks remain intact, and a running session continues. Check
   there is no restore option for B. Reconnect the feed. A normal update check should
   offer B again and wait for a click.
5. Update to B again. In the disposable account, damage a resource in the saved copy of A.
   Confirm Bellhop refuses to restore it and B still runs. Practice the
   [manual recovery steps](docs/install.md#restore-the-previous-version) using the original
   signed ZIP for A. Check the installed version and hooks after reopening A.
6. Append a byte to the served ZIP for B and check again. Choose
   **Update & Restart** when B is offered. Confirm the server receives the ZIP request, Bellhop
   rejects the ZIP during verification, and A remains installed.
7. Restore the original ZIP and serve the appcast with its signature comment removed. Choose
   **Check for Updates**. Confirm Bellhop refuses the feed, shows no offer, and requests no ZIP.
8. Restore the signed feed and test scheduled discovery from A with automatic checks enabled.
   With A quit, run `defaults write dev.bellhop.app SULastCheckTime -date "$(date -v-1d -v-1M)"` in
   the test account and reopen it. Confirm the offer appears while the island is closed and A stays
   installed until you click **Update & Restart**.

Quit the test app, stop the local server, and delete `SUFeedURL` and `SULastCheckTime` with
`defaults delete dev.bellhop.app KEY` in the test account. Remove the test install, the local feed
directory and the rehearsal ZIPs, checksums and notes. Use the real next stable version and build
for the release tag. Once public, check that the first updater build reports it is up to date from
the stable URL. Users coming from a build without the updater must replace the app once with the
ZIP or run `brew upgrade --cask hmetcalfew/bellhop/bellhop`. Plain `brew upgrade` skips this cask
because it updates itself.

### Each release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` by PR, and merge it.
2. Tag the merge commit and push the tag:

   ```sh
   git fetch origin && git tag vX.Y.Z <main sha> && git push origin vX.Y.Z
   ```

3. Open the run under Actions, Release. Check that the run's commit is on `main` and is the commit
   you meant to release, then approve the deployment to `release`.

The workflow on `main` runs a guard job first, before the approval prompt and with no secrets. It
requires the tag's commit to be on `main`, the version to match `Info.plist`, and both version and
build to exceed the latest release. It stops if a release already exists for the tag or the latest
release cannot be determined.
A tag pushed on a branch that edits the workflow could skip that guard, so the tag ruleset (setup
step 4) and your check before approving are what stop that. After signing and notarization, the
release job must obtain a short-lived GitHub App token scoped to `HMetcalfeW/homebrew-bellhop`
with Contents write access before it can publish. It publishes the ZIP, its checksum and the
signed `appcast.xml` together as the latest stable release. It checks the stable feed byte for byte
before using the token to push `Casks/bellhop.rb` to the tap.

### If a run fails

- Before "Publish the GitHub release": fix the cause, delete the tag (`git push origin :vX.Y.Z`), and
  tag again.
- If "Check the published feed" fails, the release is already public. Compare the feed at
  `https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml` with the tag's feed
  before announcing the update. If the feed is missing or wrong and the release is immutable, cut
  the next patch release with a greater build. If assets are editable, download the published ZIP,
  sign the feed for that exact archive as below, and upload the corrected `appcast.xml`. A published
  build with a broken updater can be repaired by installing the next ZIP or named cask upgrade.
- If the feed passes but the tap update fails, download the ZIP and update the tap by hand as below.
- If the run fails while uploading assets, `gh release create` can leave a draft release behind.
  Delete it (`gh release delete vX.Y.Z --repo HMetcalfeW/bellhop`) before you retry, because the
  guard refuses a tag that already has a release.
- If "Import the Developer ID certificate" fails the identity check, the runner may lack Apple's
  Developer ID G2 intermediate certificate. Export the `.p12` with the chain, or import the
  intermediate from Apple's PKI page (apple.com/certificateauthority) in that step.
- If "Get a token for the Homebrew tap" fails, check the Client ID and PEM in the `release`
  environment and verify the App installation and Contents permission on the tap.
- To release by hand instead, follow the next two sections.

If the private Sparkle key and its backups are lost, create a new key, merge its public half, set
the new environment secret and publish the next release with that key. Tell users to reinstall
once using the ZIP or the named cask upgrade. Existing copies trust the original key and cannot
take the new release in place. If the private key leaks, suspend release publishing and replace
the key promptly. Keep the immutable release and all-tag protections in force.

### Packaging by hand

Run this from the repository root with your full Developer ID Application identity,
including its team ID, and the name of an existing `notarytool` profile. Use a version and build
greater than the latest stable release and verify both with `scripts/check-newer-release.sh`.

```sh
BELLHOP_DEVELOPER_ID='Developer ID Application: …' BELLHOP_NOTARY_PROFILE='…' scripts/release.sh VERSION BUILD
```

The script writes the notarized ZIP, checksum and install notes under `build/releases`. Sign the
exact ZIP you will publish, using the Sparkle key from Keychain. Set `VERSION` and `BUILD` below
to the two arguments used for packaging, and push the matching tag from the reviewed main commit.

```sh
base="build/releases/Bellhop-$VERSION-$BUILD"
work="$(mktemp -d)"
security find-generic-password -s https://sparkle-project.org -a ed25519 -w |
  scripts/sign-update.sh "$base.zip" "$work/appcast.xml"
gh release create "v$VERSION" "$base.zip" "$base.zip.sha256" "$work/appcast.xml" \
  --title "Bellhop $VERSION" --notes-file "$base-notes.md" --verify-tag --latest
curl -q -fL https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml \
  -o "$work/public-appcast.xml"
cmp "$work/appcast.xml" "$work/public-appcast.xml"
```

Verify the public feed before updating the tap. Signing identities, team IDs and notary profiles
come from the environment at release time. For a manual release, coordinate the tag push and the
Actions run so only one path publishes it.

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
for every release.
