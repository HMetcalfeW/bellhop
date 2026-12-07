# Install Bellhop through Homebrew

Distribute the universal macOS 14+ app from the existing Bellhop GitHub Release. Use the public tap repository `HMetcalfeW/homebrew-bellhop` and cask token `bellhop`. The user's install command after publication is `brew install --cask hmetcalfew/bellhop/bellhop`. Homebrew resolves the repository and trusts the named cask. [Third-party taps](https://docs.brew.sh/Taps) · [Tap trust](https://docs.brew.sh/Tap-Trust)

## Package and file ownership

One implementation package owns `scripts/update-homebrew-cask.py`, `scripts/test-homebrew-cask.sh`, the full-suite invocation in `scripts/test.sh`, and Homebrew installation and maintenance instructions in `README.md`. The design owner owns this plan. The tap owner owns the generated `Casks/bellhop.rb` in the separate repository. Tap publication depends on the release owner's first approved ZIP.

### Maintainer command

Run `python3 scripts/update-homebrew-cask.py ARCHIVE TAP_DIR` on the selected final ZIP and an existing tap checkout. The initial checkout may be empty. Report errors on stderr and exit nonzero on failure. Create the `Casks` directory if needed and replace `Casks/bellhop.rb` atomically, using a temporary file in its directory and cleaning up on failure. The same input produces the same file on repeated runs.

Use the Python 3.9 standard library to read the ZIP directly. Match its basename against the exact `Bellhop-VERSION-BUILD.zip` format of `scripts/release.sh`. VERSION has three canonical ASCII decimal components and BUILD is a positive canonical ASCII decimal integer. Read the single `Bellhop.app/Contents/Info.plist` and require the exact `dev.bellhop.app` identifier, matching string short version and build. Require both expected executable entries under `Bellhop.app/Contents/MacOS/` and accept ditto's `__MACOSX` metadata. Hash the exact archive bytes with SHA-256. Finish input checks before changing the destination file. A malformed ZIP, missing or ambiguous required entry, or mismatched plist must preserve any prior cask. No archive extraction is necessary.

The generator validates the naming and contents that identify the release to Homebrew. The release pipeline verifies architecture, signatures, notarization and Gatekeeper before publishing its final archive locally. The maintainer selects that artifact, confirms the public download matches it, and updates the tap by reviewing the generated version and digest. The filename and plist alone cannot establish provenance.

### Cask contract

- Pin `version "VERSION,BUILD"` and a lowercase 64-character SHA-256. A new build of the same short version must change both the cask version and URL.
- Use `https://github.com/HMetcalfeW/bellhop/releases/download/v#{version.csv.first}/Bellhop-#{version.csv.first}-#{version.csv.second}.zip`. Use the Bellhop repository homepage, a brief app description and the name Bellhop.
- Declare `depends_on macos: :sonoma` and `app "Bellhop.app"`. The canonical ZIP serves both Apple Silicon and Intel. Homebrew manages the app bundle. Users manage hooks from the island's right-click menu in the first release and from Bellhop Settings in builds with the Hooks page. [Cask Cookbook](https://docs.brew.sh/Cask-Cookbook)

### Install, upgrade and remove

While awaiting first publication, label README commands as available once the release and tap are public. Use the fully qualified token for install, upgrade and uninstall. A new install defaults to `/Applications`. For a source or ZIP installation, quit Bellhop, move the previous bundle aside for rollback, then install at the same path, using `--appdir="$HOME/Applications"` for the existing per-user destination. Keeping the path preserves absolute hook commands. If the path changes, disable the old hooks first and enable the desired Claude Code and Codex hooks from the newly installed app. Check both hook statuses and follow the app's restart or reload instructions.

Upgrade with `brew update` and `brew upgrade --cask hmetcalfew/bellhop/bellhop` after quitting Bellhop. Before uninstall, turn off the enabled hooks from the installed app, then quit and run `brew uninstall --cask hmetcalfew/bellhop/bellhop`. Preserve user preferences and third-party settings.

## Verification

1. Build synthetic ZIPs under a temporary directory. Exercise the maintainer command on paths containing spaces. Verify the full generated cask, including SHA-256 from an independent tool, the URL's resolved version and build, the minimum OS and the app artifact. Test repeated generation and a higher build of the same version. A fixture digest belongs only in temporary test output.
2. Exercise an invalid filename or build, non-ZIP input, missing or malformed plist, wrong identifier, version or build discrepancy, and missing or repeated required members. Each fails without replacing a previously valid cask. Exercise a bad destination and incorrect argument count. Run `bash scripts/test-homebrew-cask.sh`, `bash -n scripts/test-homebrew-cask.sh`, `bash -n scripts/test.sh`, and `git diff --check`.
3. Run `scripts/test.sh` with temporary Bellhop and Codex homes and the release build `swift build -c release` with zero warnings. Render and inspect standard snapshots in a temporary directory using only `.build/release/Bellhop --snapshot "$snapshot_dir"`. Independently review the staged changes and report the gates separately from distribution checks.
4. With the approved signed, notarized, stapled ZIP available, generate the cask in the tap checkout. Publish that exact ZIP under the stable release's matching tag and confirm the asset URL downloads anonymously with the pinned digest. Validate the cask through Homebrew in an isolated test tap or checkout, with `brew style Casks/bellhop.rb` and `brew info --json=v2 --cask hmetcalfew/bellhop/bellhop` against the tapped local checkout. After the tap is published, test the fully qualified install in a clean macOS account, verify the installed bundle and the bundled hook at the registered path for each enabled integration, and exercise uninstall. Verify an upgrade once a second public cask version exists. Public availability and support for both architectures require release evidence independent of fixture tests.
