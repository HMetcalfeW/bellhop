# Bellhop: in-app updates with Sparkle

A buildable plan: five work packages with disjoint files, for one PR that makes 0.3.0 the first
Bellhop that can update itself. `AGENTS.md` binds every builder (Safety, Tests, Design, the run
limits). This file replaces the two-milestone plan of 2026-12-06: its first milestone (the signed,
notarized ZIP, `scripts/release.sh`, the Homebrew tap) shipped in 0.1.0, and this is its second.
It settles roadmap item X5 and owner decision D7 in `docs/plans/bellhop-roadmap.md`.

Line numbers are for `main` at `43719f9`. The release workflow is PR #53 (`ci/release-workflow`
at `8c3a862`), which is not on `main` yet.

## 0. Decisions on record

Owner, 2026-12-08: "In-app updates; I have an App Dev account and signing key, we could include
this in our next release and going forward."

`needs Hunter`. Three items, and only the owner can do them.

| # | What | Blocks |
|---|---|---|
| H1 | **Create the update-signing key once, store the private half as a GitHub secret, back it up, and hand over the public half** (section 9; the backup is D2). The Sparkle key is a new ed25519 key. It is not the Apple Developer ID key. Agents never run `generate_keys`: it writes to the login Keychain. | Marking the PR ready, and tagging 0.3.0. `scripts/release.sh` refuses to build without `SUPublicEDKey`. It does not block any builder: tests use a fixture key. |
| H2 | **Approve the mockups in section 6**, including the one deliberate omission: there is no "Later" button, so the grey ring and the notice stay until the update is installed or Bellhop restarts. | Nothing. WP-U3 builds as drawn if there is no answer, and the copy is one file to change. |
| H3 | **Run the rehearsal in section 11 before tagging 0.3.0.** It launches Bellhop and signs a test feed with the real key, so no agent can run it. | Tagging 0.3.0. |

`host decided`, by the lead session after the plan's review on 2026-12-08:

| # | Decision | Why |
|---|---|---|
| D1 | **`SUSignedFeedFailureExpirationInterval` stays 0: an installed Bellhop reads a signed feed or none.** Sparkle's lost-key path (an unsigned feed after 20 days of failures, then a Developer-ID-signed disk image) stays unavailable by design. | That path is also open to anyone who can replace the feed asset and wait. |
| D2 | **A lost key is handled by prevention and one manual reinstall**, not by an unsigned-feed path. H1 includes a backup of the private key (section 9). If the key is lost anyway, the next release is signed with a new key, and its notes and the README tell users to reinstall once (R2). | It costs each user one download, once, and keeps D1 whole. |
| D3 | **The tag ruleset covers every tag, not only `v*`.** | The feed URL follows whichever release is marked latest, on any tag (R3). |

`architect decided`:

| # | Decision | Why |
|---|---|---|
| U1 | **Sparkle 2, pinned to exactly 2.10.1** through SwiftPM, with `Package.resolved` committed. | It is the standard macOS updater, and it builds under the Command Line Tools with no Xcode project (V1). The package is a binary target whose checksum sits in Sparkle's manifest at the pinned revision, so the framework and the signing tools are the same bytes on every machine. |
| U2 | **The appcast is a release asset at one stable URL**, `https://github.com/HMetcalfeW/bellhop/releases/latest/download/appcast.xml`. | GitHub's `latest` never resolves to a prerelease or a draft, so the stable feed cannot offer one. The feed is published in the same `gh release create` call as the ZIP, behind the same `release` environment approval, with no extra branch, token or Pages build. The redirect is served `cache-control: no-cache` (V9). Deleting a bad release makes `latest` fall back to the release before it, feed included. GitHub Pages adds a deploy and a ten-minute cache; the tap repo would put the update feed behind the tap token. |
| U3 | **The feed lists the latest release only**, written from scratch each release. | Sparkle picks the newest item it can install; skip state lives in user defaults; delta updates (the one feature that reads history) are a non-goal. A cumulative feed would have to be downloaded, validated and carried forward on every release, and a failed download would silently drop history. One item has no state to lose. |
| U4 | **Both the archive and the feed are EdDSA-signed, and the app requires both**: `SUVerifyUpdateBeforeExtraction` and `SURequireSignedFeed` are on from the first updater build. | A release asset can be replaced by anyone with write access to the repo. With a signed feed that person can neither install anything nor change what a user is told. Turning it on later would leave every earlier build accepting unsigned feeds. Verified end to end (V7, V8). `SUSignedFeedFailureExpirationInterval` is 0 (D1), so the requirement never lapses: by default Sparkle reads an unsigned feed after 20 days of failed checks. The cost is that the key must never be lost (R2). |
| U5 | **Bellhop draws the update itself, in the island, with a custom `SPUUserDriver`.** Sparkle's own windows are never shown. | `AGENTS.md` Design: settings live inside the island, no separate windows. Bellhop has no Dock icon, and Sparkle's documentation says its scheduled alert for such apps opens behind other windows. The custom driver is 17 callbacks feeding one small state machine that unit tests can drive with no window and no network. The whole flow was run against real Sparkle with a driver of this shape (V7). |
| U6 | **While an update is on offer, Sparkle's reply is held** until the user clicks. Bellhop does not dismiss and re-check. | It is what Sparkle's own alert does. Dismissing and checking again works (V7) but has a race: a check made before the first session has fully ended only refocuses. Holding has one state fewer. |
| U7 | **Two clicks, both the user's: Update (download, verify, unpack), then Restart (install, relaunch).** `SUAllowsAutomaticUpdates` is false, so nothing is downloaded before the first click. Once an update is ready, Restart installs it now, and any quit installs it then without reopening Bellhop: that is Sparkle's behaviour (`SPUUserDriver.h`, `showReadyToInstallAndRelaunch:`), and the About footnote says so. | The acceptance check: prompt before install and restart in v1. The first click is the consent to install; the second chooses when. It also matches the notice Homebrew upgrades already raise ("Restart to finish"). |
| U8 | **Automatic checks are on by default, once a day (Sparkle's default), with a switch in About.** No first-run question, no system profile. | A question on second launch would be a Sparkle window (U5), and an updater that is off by default updates nobody. The request is one GET to github.com. The README says so. |
| U9 | **The source build has no feed.** The committed `Resources/Info.plist` never contains `SUFeedURL`; `scripts/release.sh` stamps it into the staged copy, as it stamps the version. The app builds its updater only when its own Info.plist has `SUFeedURL` and `SUPublicEDKey` and it runs from an `.app`. | The dev Mac's everyday app must never be replaced by a release build. One missing key is the whole switch: no flag, no environment variable, nothing to forget. The gate reads the Info.plist only, never user defaults, so a leftover test setting cannot switch it on. |
| U10 | **The framework is embedded whole and unmodified**, XPC services included, and signed inside out exactly as Sparkle's documentation lists. `--deep` is never used to sign. | Removing the unused XPC services saves 0.4 MB and adds a step that can break the bundle's symlinks or seal. |
| U11 | **No new entitlements.** | Bellhop is not sandboxed. The hardened runtime needs none for Sparkle (V5). |
| U12 | **Update signing is its own script and its own workflow step.** The private key reaches it on standard input only, and `scripts/release.sh` never sees it. | Least exposure: the step that runs the whole build, `codesign` and `notarytool` has no reason to hold the update key. One input path serves the workflow and a by-hand release alike. |
| U13 | **Before anything is published, the archive's signature is checked against the public key inside that archive**, with CryptoKit. | The one mistake that strands every user is signing with a key that does not match `SUPublicEDKey` in the shipped app. Sparkle's own `--verify` checks against the private key it was given, which cannot catch that. |
| U14 | **The guard job refuses a release whose version or build is not greater than the latest release's.** | Sparkle compares `CFBundleVersion`. A release that forgets to bump it is never offered, silently, to anyone. |
| U15 | **The cask says `auto_updates true` from 0.3.0.** | Without it, `brew upgrade` reinstalls a version Sparkle already installed and quits the running app to do it. With it, Homebrew compares the installed bundle's version and leaves a current app alone (read in Homebrew 7.0.19's `cask.rb`). The cost: plain `brew upgrade` skips Bellhop, so 0.2.0 users must name the cask (section 11, step 5). |
| U16 | **The feed URL is not pinned in code.** Sparkle lets a `SUFeedURL` user default override the Info.plist. | It is the rehearsal's test hook (section 11) with no test-only code in the app. A process that can write the user's defaults can already edit the hook commands in `~/.claude/settings.json`; with U4 it gains nothing here except stopping updates. |
| U17 | **Release notes are a link**, "Release Notes", to the repository's releases page: a compile-time constant. | Rendering notes needs a web view, and with a signed feed the notes would need signing too. The link follows the rule that About never opens a URL taken from data. |
| U18 | **One PR**, `feat/in-app-updates`, for all five packages. | Owner rule: fold related work into one PR. WP-U4 edits files that exist only after #53 merges, so the branch merges `main` once #53 lands. |
| U19 | **Sparkle's licence ships in the app bundle and in the repo.** | Its MIT licence requires the notice in copies. |

## 1. Goal

A Bellhop installed from a release finds a newer stable release by itself, says so in the island,
and on the user's two clicks downloads it, verifies it and restarts into it, with settings, hooks
and macOS permissions intact. Every release from 0.3.0 on publishes what that needs, from the tag,
with no step done by hand.

## 2. Non-goals

- Silent or automatic installs, and a "skip this version" choice.
- Delta updates, beta or prerelease channels, phased rollouts, critical or informational updates.
- Release notes shown inside Bellhop.
- Updating a source build, or any way to switch updates on in one.
- Updating 0.1.0 or 0.2.0 in place: they have no updater (section 11).
- Changing how hooks are installed. An update must leave them alone.
- Sparkle's standard windows, its permission prompt and its system profile.
- A "Later" button, a "last checked" time, or an update item in the right-click menu.
- Rotating the EdDSA key (R2 says what it would take).

## 3. What is verified, and what is not

Checked on 2026-12-08 in scratch directories with a throwaway app and throwaway keys: nothing in
the repo, no Bellhop launch, no Keychain access, no real key.

| # | Verified | How |
|---|---|---|
| V1 | A SwiftPM package with `.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")` builds under the Command Line Tools (Swift 6.3.3) with zero warnings, for `arm64-apple-macosx14.0` and `x86_64-apple-macosx14.0`. A target that does not depend on Sparkle does not link it. | `swift build -c release [--triple …]`, `otool -L` |
| V2 | `swift build` copies `Sparkle.framework` into the bin directory (`--show-bin-path`) with every symlink intact, identical to the copy in `.build/artifacts`. One universal slice serves both triples. A bare binary run from the bin directory finds it through SwiftPM's own `@loader_path` rpath. | `diff -rq`, `lipo -archs`, ran the probe |
| V3 | Swift Testing still runs under the CLT flags with Sparkle linked into the target under test (a non-zero test count). | `swift test -Xswiftc -F… ` as `scripts/test.sh` does |
| V4 | The linker flag `-rpath @executable_path/../Frameworks` (through `unsafeFlags`) lets the binary inside `Probe.app/Contents/MacOS` load `Contents/Frameworks/Sparkle.framework`. Signing only the app, ad hoc and without the hardened runtime (what `scripts/build.sh` does), verifies with `--deep --strict` and launches. | `codesign`, ran the probe from the bundle |
| V5 | The shipped framework is ad-hoc signed with the hardened runtime. Its nested code is `Versions/B/Autoupdate`, `Versions/B/Updater.app`, `Versions/B/XPCServices/Installer.xpc` and `Downloader.xpc`. Re-signing inside out with `--options runtime` verifies with `--deep --strict`, before and after a `ditto` ZIP round trip, and the ZIP keeps the symlinks. | `codesign -dv`, `ditto -c -k`, `ditto -x -k` |
| V6 | The tools sit at `.build/artifacts/sparkle/Sparkle/bin/` (`sign_update`, `generate_keys`). `sign_update --ed-key-file - -p FILE` reads the key from standard input and prints an 88-character signature; the key file is the base64 of a 32-byte seed; the signature is plain ed25519 over the file's bytes, and CryptoKit verifies it. `sign_update --ed-key-file - feed.xml` embeds a signature in the feed, which still parses as XML. | Ran with a throwaway seed |
| V7 | A custom `SPUUserDriver` with the 17 required methods compiles in Swift 5 mode and works. Order seen for an install: `showUserInitiatedUpdateCheck`, `showUpdateFound` (reply held), a second `checkForUpdates()` gives only `showUpdateInFocus`, reply `.install`, `showDownloadInitiated`, expected length, data, `showDownloadDidStartExtractingUpdate`, `showReady(toInstallAndRelaunch:)`, reply `.install`, `showInstallingUpdate`, the app terminates and the new build launches after it. A scheduled check calls `showUpdateFound` with `userInitiated == false` and no check callback first. | Two builds of a scratch app, local feed, `SUVerifyUpdateBeforeExtraction` and `SURequireSignedFeed` on |
| V8 | Rejections, each leaving the old build installed: a tampered archive and an archive signed with another key (`showUpdaterError`, code 4005, before anything is unpacked); an unsigned feed and a feed signed with another key (code 1000, underlying 3002); a feed whose build is equal or lower (`showUpdateNotFoundWithError`, code 1001). Every error is followed by `dismissUpdateInstallation`. | Same rig |
| V9 | `releases/latest/download/<asset>` answers 302 with `cache-control: no-cache` to the tag's own URL. For `appcast.xml` it is 404 today, because no release has one. | `curl -sI` |
| V10 | Sparkle reads `SUFeedURL` from user defaults before the Info.plist, accepts `http://127.0.0.1` for a feed and its download, and never asks for permission to check when `SUEnableAutomaticChecks` is in the Info.plist. | Sparkle 2.10.1 source (`SPUUpdater.m`, `SUHost.m`), and V7 |
| V11 | Homebrew 7.0.19: for a cask with `auto_updates true` and one app, `brew upgrade` with no names skips it; `brew upgrade --cask <name>` upgrades it when the installed bundle's version is older than the tap's. | Read `Library/Homebrew/cask/cask.rb` and `upgrade.rb` |

Not verified, with the spike or rehearsal step that settles each:

| What | Why not | Settled by |
|---|---|---|
| Bellhop itself builds, tests and renders with Sparkle linked | Only a scratch package was built | S1 |
| The app loads Sparkle under the hardened runtime when both are signed with the Developer ID | With ad-hoc signatures library validation refuses, as it should; it needs the real identity | Rehearsal R1 |
| Notarization accepts the bundle with the framework inside | Needs the owner's notary profile | Rehearsal R1 |
| `scripts/build.sh` with the "Bellhop Local Signing" identity and the ad-hoc framework | Only the ad-hoc case was run | S1, then the first `scripts/install-main.sh` |
| Automation permission, Open at Login and both hooks after a real update | Needs a real install | Rehearsal R4 |
| An update that is ready is installed when Bellhop quits without Restart, and Bellhop does not reopen | Read in `SPUUserDriver.h`, not exercised | Rehearsal R3 |
| `security find-generic-password … -w` prints the same line `generate_keys -x` writes | Stated in `generate_keys`' help; agents do not read the Keychain | Section 9: a wrong secret fails the workflow's signature check (U13) before anything is published |
| A Homebrew-installed copy can be replaced by Sparkle | Needs a real cask install | Section 11, step 7 |

## 4. Design

### 4.1 Keys and trust

Two unrelated keys protect a release:

- **Developer ID** (Apple's): signs every executable in the bundle, so Gatekeeper and notarization
  accept it. Already in use; nothing changes except that Sparkle's nested code is signed too.
- **Sparkle EdDSA key** (new, the owner's): signs the ZIP and the feed. The public half is
  `SUPublicEDKey` in `Resources/Info.plist`, committed. The private half lives in the owner's login
  Keychain and password manager and in the `release` environment secret `SPARKLE_ED_PRIVATE_KEY`.
  It is never in the repo, a log, an argument list or a file on the runner.

An installed Bellhop accepts an update only when the feed is signed by that key and, before
anything is unpacked, the download is either signed by that key or is a disk image signed with
Bellhop's own Developer ID team (Sparkle's key-rotation fallback, `SUUpdateValidator.m`; Bellhop
ships ZIPs, so the fallback is never used in a normal release).

The EdDSA key is the whole gate. Once its check passes, Sparkle asks only that the new bundle has
some intact code signature, ad hoc included, with no team check, and it removes the quarantine
flag, so Gatekeeper does not look again. The Developer ID is not a second lock on updates (R3).

### 4.2 Info.plist

Committed in `Resources/Info.plist`, inert without a feed:

| Key | Value |
|---|---|
| `SUPublicEDKey` | the owner's public key (H1) |
| `SUEnableAutomaticChecks` | true |
| `SUAllowsAutomaticUpdates` | false |
| `SUVerifyUpdateBeforeExtraction` | true |
| `SURequireSignedFeed` | true |
| `SUSignedFeedFailureExpirationInterval` | 0 (a number): a feed that fails its signature check is never read, however long the failures last (D1) |

Stamped by `scripts/release.sh` into the staged bundle only: `SUFeedURL`, the URL in U2.
`SUScheduledCheckInterval` is left at Sparkle's default (86 400 s).

### 4.3 The feed

One file, one item, every value a checked token (version `X.Y.Z`, integer build, base64
signature, byte count), so nothing in it needs escaping:

```xml
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Bellhop</title>
    <item>
      <title>0.3.0</title>
      <pubDate>Tue, 15 Dec 2026 18:00:00 +0000</pubDate>
      <link>https://github.com/HMetcalfeW/bellhop/releases/tag/v0.3.0</link>
      <sparkle:version>3</sparkle:version>
      <sparkle:shortVersionString>0.3.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/HMetcalfeW/bellhop/releases/download/v0.3.0/Bellhop-0.3.0-3.zip"
                 length="4812345" type="application/octet-stream" sparkle:edSignature="…"/>
    </item>
  </channel>
</rss>
```

`sparkle:version` is `CFBundleVersion`, the integer Sparkle compares. `sign_update` then embeds
the feed's own signature as a trailing comment. The file is uploaded as written and never edited.

### 4.4 Packaging

- `Package.swift`: the Sparkle dependency (U1), the product added to the `Bellhop` target only, and
  one linker setting on that target, `.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker",
  "@executable_path/../Frameworks"])`. `bellhop-hook` and `BellhopSupport` do not depend on it.
- `scripts/assemble-app.sh BIN_DIR APP`: `BIN_DIR` must now also hold `Sparkle.framework`. It is
  copied with `ditto` to `Contents/Frameworks/Sparkle.framework`, and
  `Resources/ThirdPartyLicenses/Sparkle.txt` to `Contents/Resources/Sparkle-LICENSE.txt`. A missing
  framework is an error, because the app would not launch without it.
- `scripts/build.sh`: SwiftPM has already put the framework in the bin directory (V2), so the
  source build embeds it through the same helper. It keeps signing the hook and the app only: the
  framework's ad-hoc signature is valid, and without the hardened runtime nothing requires a
  matching team (V4).
- `scripts/release.sh`:
  1. Before building, fail unless `Resources/Info.plist` has a `SUPublicEDKey` of 44 base64
     characters and has no `SUFeedURL`.
  2. After the two builds, `ditto` the framework from the arm64 bin directory into
     `$stage/universal`, and `lipo -verify_arch arm64 x86_64` its five executables (`Sparkle`,
     `Autoupdate`, `Updater.app/Contents/MacOS/Updater`, and `Installer` and `Downloader` in their
     `.xpc/Contents/MacOS`).
  3. After stamping the version, `plutil -insert SUFeedURL`.
  4. Sign, each with `--force --sign "$identity" --options runtime --timestamp`, in this order:
     `Installer.xpc`; `Downloader.xpc` (plus `--preserve-metadata=entitlements`); `Autoupdate`;
     `Updater.app`; `Sparkle.framework`; then the hook and the app as today. The Sparkle parts keep
     their own identifiers; only the app gets `Resources/Release.entitlements`.
  5. `verify_signatures` also checks each of the five Sparkle parts against the Developer ID
     requirement for the same team. Library validation needs that, and it cannot be seen without
     launching.
  6. The checks on the extracted archive also assert `SUFeedURL`, the `Versions/Current` symlink
     and the licence file.
  7. The notes file gains one paragraph (section 11, step 5).

### 4.5 The app

Two new files. Only the second imports Sparkle.

`Sources/Bellhop/Updates.swift`, plain Swift. (The existing `UpdateWatch` in `StatusNotices.swift`
is a different thing, the bundle-on-disk watch; these names do not replace it.)

- `UpdateConfig.from(info: [String: Any]?, bundleURL: URL) -> UpdateConfig?`: non-nil only when
  `bundleURL` ends in `.app`, `SUFeedURL` is an `https` URL and `SUPublicEDKey` is not empty. It
  takes the Info.plist dictionary and nothing else, so it cannot read user defaults.
- `UpdatePhase`: `idle`, `checking`, `upToDate`, `available(version)`,
  `downloading(version, fraction: Double?)`, `preparing(version)`, `ready(version)`,
  `installing(version)`, `failed(UpdateFailure)`.
- `UpdateFailure`: `unreachable`, `wrongLocation`, `noPermission`, `other(code: Int)`, each with a
  fixed sentence (section 6). Built from an error's domain, code and underlying error:
  `NSURLErrorDomain` anywhere in the chain, or Sparkle codes 1002 and 2001, are `unreachable`; 1003
  and 1005 are `wrongLocation`; 4001 and 4012 are `noPermission`; everything else is `other`. The
  error's own text, a URL or a path is never shown; the full error goes to `NSLog`.
- `UpdateEngine`, the seam: `start() throws`, `check()`, `automaticallyChecks { get set }`.
- `UpdateModel`: holds the phase, the engine and at most one held reply.
  - `primary()`, the one user action: in `idle`, `upToDate` and `failed` it marks the session as
    asked for and calls `engine.check()`; in `available` it answers the held reply with install
    and moves to `downloading`; in `ready` it answers install and moves to `installing`;
    otherwise it does nothing. A held reply is answered at most once.
  - `setAutomaticChecks(_:)` writes through to the engine.
  - The events the driver sends:

| Event | Effect |
|---|---|
| `checkStarted()` | `checking` |
| `found(version:alreadyDownloaded:reply:)` | hold the reply; `available`, or `ready` when already downloaded |
| `notFound(acknowledge:)` | `upToDate`; acknowledge |
| `failed(_:acknowledge:)` | acknowledge; drop any held reply; `failed` if the user asked for this session, else `idle` (a background failure is logged, not shown) |
| `downloadStarted()`, `expectedLength(_:)`, `received(_:)` | `downloading` with a fraction once the length is known |
| `extracting()` | `preparing` |
| `readyToInstall(reply:)` | hold the reply; `ready` |
| `installing()` | `installing` |
| `sessionEnded()` | drop any held reply; `upToDate` and `failed` stay, everything else becomes `idle` |
| `focusRequested()` | nothing |

`Sources/Bellhop/SparkleUpdates.swift`:

- `IslandUserDriver: NSObject, SPUUserDriver` maps each callback to one event and holds no state:

| Sparkle callback | Event |
|---|---|
| `show(_:reply:)` (permission) | reply at once: automatic checks on, no profile. Not expected, because of `SUEnableAutomaticChecks` |
| `showUserInitiatedUpdateCheck(cancellation:)` | `checkStarted` |
| `showUpdateFound(with:state:reply:)` | `found`, with `displayVersionString`, `state.stage != .notDownloaded`, and a reply that maps install to `.install` and later to `.dismiss`. Never `.skip` |
| `showUpdateNotFoundWithError(_:acknowledgement:)` | `notFound` |
| `showUpdaterError(_:acknowledgement:)` | `failed` |
| `showDownloadInitiated(cancellation:)` | `downloadStarted` |
| `showDownloadDidReceiveExpectedContentLength(_:)`, `showDownloadDidReceiveData(ofLength:)` | `expectedLength`, `received` |
| `showDownloadDidStartExtractingUpdate()` | `extracting` |
| `showReady(toInstallAndRelaunch:)` | `readyToInstall` |
| `showInstallingUpdate(withApplicationTerminated:retryTerminatingApplication:)` | `installing` |
| `showUpdateInstalledAndRelaunched(_:acknowledgement:)` | acknowledge |
| `showUpdateInFocus()` | `focusRequested` |
| `dismissUpdateInstallation()` | `sessionEnded` |
| `showUpdateReleaseNotes(with:)`, `…FailedToDownloadWithError`, `showExtractionReceivedProgress(_:)` | ignored |

- `SparkleEngine: UpdateEngine` wraps one `SPUUpdater(hostBundle: .main, applicationBundle: .main,
  userDriver:, delegate: nil)`. It never sets `automaticallyDownloadsUpdates`.
- `Updates.live(bundle: Bundle = .main) -> UpdateModel?`: nil without an `UpdateConfig`; otherwise
  it builds the driver, the engine and the model and calls `start()`. If `start()` throws, it logs
  and returns nil.
- A comment at the top says Sparkle starts its own helpers (`Autoupdate`, `Updater.app`) as launchd
  jobs, which do not inherit Bellhop's environment, and that Bellhop passes them nothing (the
  `AGENTS.md` environment rule; read in Sparkle 2.10.1's `SUInstallerLauncher.m`).

Wiring (WP-U3). `AppDelegate` sets `island.updates = Updates.live()` beside the existing update
watch (`App.swift:151`). `--snapshot` returns before the delegate exists and tests have no bundle,
so neither can start an updater. `IslandController` listens for phase changes and keeps two things
in step: the notice (section 6) and `SystemSettingsState.update: UpdatePhase?` with
`updateChecksAutomatically`. A nil phase means no updater: About draws no Updates group, its
keyboard rows stay `[.openRepository, .quit]`, and the update actions do nothing.

The existing `UpdateWatch` and its "Bellhop was updated · Restart to finish" notice stay as they
are. They cover a bundle replaced underneath a running app (`brew upgrade --cask`, a manual copy).
Sparkle replaces the bundle only after Bellhop has quit, so the two never meet.

### 4.6 Restart, sessions and hooks

- **Hooks stay valid.** Hook entries hold the absolute path of `Contents/MacOS/bellhop-hook`
  (`Installer.hookPath`, `Installer.swift:25`). Sparkle replaces the bundle in place, so the path
  does not change. During the swap the binary is briefly absent; the guarded hook form does
  nothing then, as it does during a Homebrew upgrade. A release that adds hook events shows Repair
  or Update on the Hooks page, as today.
- **Sessions come back.** The new copy replays the spool (`App.swift:97`) and rediscovers live
  sessions, as after any restart. A phone approval that is waiting ends when the old copy quits,
  and the hook falls back to the agent's own prompt.
- **No second island.** Sparkle starts the new copy after the old one has exited (V7), so
  `LaunchGuard` sees no duplicate and no `--relaunched` argument is needed.
- **Permissions.** Automation consent and the login item are keyed to the bundle identifier and the
  Developer ID team, which do not change. Checked in rehearsal R4, not assumed.
- **Preferences.** Sparkle adds a few `SU…` keys to `dev.bellhop.app`'s defaults and a cache under
  `~/Library/Caches/dev.bellhop.app`; the cask's `zap` learns both.

### 4.7 Homebrew

`scripts/update-homebrew-cask.py` writes `auto_updates true` after `homepage`, requires
`Bellhop.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle` in the archive (a ZIP
without it cannot launch), and adds `~/Library/Caches/dev.bellhop.app` and
`~/Library/HTTPStorages/dev.bellhop.app` to `zap`. From then on the generator refuses a pre-0.3.0
archive, which is intended.

### 4.8 The release workflow (after #53)

- **Guard job** (no secrets): after its existing checks, read the latest release's ZIP name with
  `gh release view --json assets` and run `scripts/check-newer-release.sh "$previous" "$version"
  "$build"` (U14).
- **Release job**, a new step after "Build, sign, notarize and staple":

  ```yaml
  - name: Sign the update and write the appcast
    shell: bash
    env:
      SPARKLE_ED_PRIVATE_KEY: ${{ secrets.SPARKLE_ED_PRIVATE_KEY }}
    run: |
      set -euo pipefail
      printf '%s' "$SPARKLE_ED_PRIVATE_KEY" |
        env -u SPARKLE_ED_PRIVATE_KEY \
          scripts/sign-update.sh "build/releases/Bellhop-$VERSION-$BUILD.zip" "$RUNNER_TEMP/appcast.xml"
  ```

  `printf` is a shell builtin, so the key is never in a process's arguments. `env -u` starts the
  script without the variable, so the script's children (`sign_update`, `swift`, `unzip`) do not
  inherit the key in their environment. The only copy is the one the script reads from the pipe.
- **Publish** adds `"$RUNNER_TEMP/appcast.xml"` to the assets and `--latest` to
  `gh release create`. `gh` uploads assets to a draft and publishes last, so the feed and the ZIP
  appear together.
- **A new step after publishing**, "Check the published feed": download the stable URL (with
  retries) and `cmp` it with the local file. A failure says that the release is public but nobody
  will be offered it until the feed is fixed, and how (section 11).
- **Secrets**: one addition, `SPARKLE_ED_PRIVATE_KEY`, in the `release` environment, used by the
  signing step only.

`scripts/sign-update.sh ARCHIVE OUTPUT` (key on standard input):

1. Read the key once, into one shell variable, with `IFS= read -r key || [ -n "$key" ]`. Plain
   `read` returns 1 at end of input when the last line has no newline, which under `set -e`
   would stop the script on every workflow release: the workflow pipes `printf '%s'`, with no
   newline, while the Keychain path (`security … -w`) ends with one. Every later use is
   `printf '%s' "$key" | sign_update --ed-key-file - …`: a builtin writing to a pipe. The script
   contains no here-document and no here-string anywhere (the feed is written with `printf`),
   because bash before 5.1 writes those to a temporary file, and macOS ships bash 3.2. The key is
   never exported, never an argument and never in a file.
   Refuse a terminal on standard input, an existing `OUTPUT`, an `ARCHIVE` not named
   `Bellhop-VERSION-BUILD.zip`, and a key that is not one line of base64. No message ever contains
   the key, and the script never turns on tracing.
2. Find `sign_update` at `.build/artifacts/sparkle/Sparkle/bin/sign_update`, or at
   `BELLHOP_SIGN_UPDATE` when set (the test seam, like `BELLHOP_GATE_SWIFT`).
3. Read from the archive's own Info.plist: version and build (must match the name),
   `LSMinimumSystemVersion`, `SUPublicEDKey`, and `SUFeedURL` (must be the stable URL).
4. `printf '%s' "$key" | sign_update --ed-key-file - -p ARCHIVE` gives the signature.
5. `swift scripts/verify-update-signature.swift PUBLIC_KEY ARCHIVE SIGNATURE` must pass (U13).
6. Write the feed (4.3) with `printf` to a temporary file beside `OUTPUT`, sign it with
   `sign_update --ed-key-file - FILE` and check it with `--verify` (the key piped the same way
   each time), then move it to `OUTPUT` without overwriting. On any failure nothing is left at
   `OUTPUT`.

`scripts/verify-update-signature.swift PUBLIC_KEY FILE SIGNATURE`: CryptoKit's
`Curve25519.Signing.PublicKey`. Exit 0 valid, 1 not valid, 2 bad arguments.

`scripts/check-newer-release.sh PREVIOUS_ARCHIVE_NAME VERSION BUILD`: an empty previous name
passes (no release yet). Otherwise the name must parse, the version must be greater compared
number by number (0.10.0 is after 0.9.0), and the build must be greater as an integer. Plain bash,
because the guard runs on Linux.

## 5. Spikes

Agents run S1 and S2. Everything that needs the real identity or a launch is in the rehearsal
(section 11).

**S1. Bellhop builds, tests and renders with Sparkle linked.** WP-U1's builder, first, in its
worktree, after the `Package.swift` change and before anything else:

```sh
swift build -c release 2>&1 | tee "$TMPDIR/u1-release.log"; ! grep 'warning: ' "$TMPDIR/u1-release.log"
swift build -c release --triple x86_64-apple-macosx14.0
ls -l "$(swift build -c release --show-bin-path)/Sparkle.framework/Versions"   # Current -> B
scripts/test.sh unit --filter StatusNotice        # must report a non-zero test count
shots="$(mktemp -d)"; "$(swift build -c release --show-bin-path)/Bellhop" --snapshot "$shots" && ls "$shots" | wc -l
```

Then, once `assemble-app.sh` is changed:

```sh
scripts/build.sh                                   # no `install`
codesign --verify --deep --strict build/Bellhop.app
otool -l build/Bellhop.app/Contents/MacOS/Bellhop | grep -A2 LC_RPATH | grep '@executable_path/../Frameworks'
shots="$(mktemp -d)"; build/Bellhop.app/Contents/MacOS/Bellhop --snapshot "$shots" && ls "$shots" | wc -l
```

The last line runs the binary inside the bundle, where only `Contents/Frameworks` can satisfy the
load. If any step fails, stop and return to the architect: every other package assumes this.

**S2. The real `sign_update` accepts the script's calls.** WP-U4's builder, once, with a seed made
on the spot and deleted:

```sh
T=.build/artifacts/sparkle/Sparkle/bin; d="$(mktemp -d)"
(umask 077; head -c 32 /dev/urandom | base64 > "$d/seed"); printf 'x\n' > "$d/Bellhop-9.9.9-99.zip"
"$T/sign_update" --ed-key-file - -p "$d/Bellhop-9.9.9-99.zip" < "$d/seed" | wc -c    # 89
rm -rf "$d"
```

`scripts/test-sign-update.sh` then keeps this true on every run (section 8).

## 6. Mockups

Text only, in `Theme` greys. The one mark on the collapsed island is the existing hollow grey
notice ring. Rows, switches and footnotes are the settings kit's (`SettingsRow`,
`SettingsSwitchRow`).

About, release build, nothing to report:

```
 ‹  About

 [icon]  Bellhop
         Version 0.3.0 (3)

 ┌──────────────────────────────────────────────────────────┐
 │ Check for Updates                                        │
 ├──────────────────────────────────────────────────────────┤
 │ Check Automatically                               [ on ] │
 ├──────────────────────────────────────────────────────────┤
 │ Release Notes                                          ↗ │
 └──────────────────────────────────────────────────────────┘
   Bellhop checks GitHub once a day.

 ┌──────────────────────────────────────────────────────────┐
 │ GitHub                                                 ↗ │
 ├──────────────────────────────────────────────────────────┤
 │ License                                              MIT │
 └──────────────────────────────────────────────────────────┘

 ┌──────────────────────────────────────────────────────────┐
 │ Quit Bellhop                                             │
 └──────────────────────────────────────────────────────────┘
```

The first row and the footnote, by phase. The row is a target only where the table says so;
otherwise it is drawn at 40 % like a busy hook switch.

| Phase | Row title | Row value | Target | Footnote |
|---|---|---|---|---|
| `idle` | Check for Updates | | yes | Bellhop checks GitHub once a day. (With the switch off: Automatic checks are off.) |
| `checking` | Checking… | | no | as above |
| `upToDate` | Check for Updates | Up to date | yes | as above |
| `available("0.3.1")` | Update to 0.3.1 | Update | yes | as above |
| `downloading("0.3.1", 0.42)` | Downloading 0.3.1… | 42% | no | as above |
| `preparing("0.3.1")` | Preparing 0.3.1… | | no | as above |
| `ready("0.3.1")` | Restart to Update | 0.3.1 | yes | Bellhop closes for a moment and your sessions keep running. If you quit instead, the update installs then. |
| `installing("0.3.1")` | Installing 0.3.1… | | no | as above |
| `failed(…)` | Check for Updates | | yes | the failure's sentence, in secondary grey |

Failure sentences: "Couldn't reach GitHub to check for updates." · "Move Bellhop to your
Applications folder to update it." · "Bellhop doesn't have permission to replace itself here." ·
"The update couldn't be installed (error 4005)."

About, source build: exactly today's page. No Updates group, no footnote.

The island, an update found by the daily check (the island does not open itself for it; the ring
shows on the collapsed island):

```
 5 sessions · 2 agents                         ● 1 needs you   ⌕  ⚙

 Bellhop 0.3.1 is available                               [ Update ]

 Needs you  1
 …
```

After Update, the same row, in place, with no button, then with Restart:

```
 Downloading Bellhop 0.3.1…

 Bellhop 0.3.1 is ready · Restart to finish              [ Restart ]
```

If a step the user asked for fails:

```
 Bellhop couldn't update                               [ Try Again ]
 Couldn't reach GitHub to check for updates.
```

Notice rules: one notice kind, `appUpdate`, replaced in place as the phase changes, so the list
never jumps. It is raised with `announce: false`. `idle`, `checking` and `upToDate` clear it.
`StatusNotice.button` becomes optional for the in-progress row. VoiceOver labels: "Update Bellhop
to 0.3.1", "Restart Bellhop to finish updating", "Try updating Bellhop again".

New and changed shots (`Snapshot.swift`, `docs/screens/`): `settings-about` (release build, idle),
`settings-about-source`, `settings-about-update-available`, `settings-about-update-downloading`,
`settings-about-update-ready`, `settings-about-update-failed`, `settings-about-update-hover`,
`16-notice-app-update-available`, `16-notice-app-update-downloading`, `16-notice-app-update-ready`,
`16-notice-app-update-failed`, `16-collapsed-notice-app-update`, and one status-item panel shot
with the notice.

## 7. Work packages

One branch, `feat/in-app-updates`; one worktree per builder (`scripts/worktree.sh`). Order: WP-U1
alone, then WP-U2 followed by WP-U3, with WP-U4 and WP-U5 in parallel with them. At most three
builders at once, each on focused runs; the lead runs the full gate. No two packages own the same
file.

| WP | Owns | After | Tier |
|---|---|---|---|
| U1 Packaging | `Package.swift`, `Package.resolved` (new), `Resources/Info.plist`, `Resources/ThirdPartyLicenses/Sparkle.txt` (new), `scripts/assemble-app.sh`, `scripts/build.sh`, `scripts/release.sh`, `scripts/test-release.sh`, `AGENTS.md` | nothing | Sonnet, then an Opus security review |
| U2 Update core | `Sources/Bellhop/Updates.swift`, `Sources/Bellhop/SparkleUpdates.swift`, `Tests/BellhopTests/UpdatesTests.swift`, `Tests/BellhopTests/SparkleUpdatesTests.swift` (all new) | U1 | Sonnet |
| U3 Island and About | `Sources/Bellhop/App.swift`, `IslandController.swift`, `IslandView.swift`, `StatusNotices.swift`, `SystemSettings.swift`, `SettingsTypes.swift`, `SettingsModel.swift`, `SettingsMenuView.swift`, `Snapshot.swift`; `Tests/BellhopTests/StatusNoticeTests.swift`, `SystemSettingsTests.swift`, `SettingsMenuViewTests.swift`, `SettingsViewTests.swift`, `UpdateIslandTests.swift` (new); `docs/screens/` | U2 | Sonnet, then a design look at the renders |
| U4 Release pipeline | `scripts/sign-update.sh`, `scripts/verify-update-signature.swift`, `scripts/check-newer-release.sh`, `scripts/test-sign-update.sh`, `scripts/test-check-newer-release.sh` (all new), `scripts/test.sh`, `.github/workflows/release.yml`, `scripts/test-release-workflow.sh`, `docs/releasing.md` | #53 on `main` and merged into the branch | Sonnet, then an Opus security review |
| U5 Cask and README | `scripts/update-homebrew-cask.py`, `scripts/test-homebrew-cask.sh`, `README.md` | nothing | Sonnet |

**WP-U1. Packaging.** Section 4.2 and 4.4, and S1 first.
- `Package.resolved` is committed (`.gitignore` does not exclude it).
- `Resources/Info.plist` gets the five policy keys now. `SUPublicEDKey` is added to this PR when
  the owner hands it over (H1); until then `release.sh` refuses, which is the intended state.
- `Resources/ThirdPartyLicenses/Sparkle.txt` is the `LICENSE` file from
  `.build/artifacts/sparkle/Sparkle/` at the pinned version, unchanged.
- `scripts/test-release.sh`: the fake `swift` also produces a fixture `Sparkle.framework` with the
  real layout (the `Versions/Current` and top-level symlinks, the five executables); the template
  plist gets a fixture key of 32 zero bytes in base64. New assertions: the order and flags of all
  seven signatures; `--preserve-metadata=entitlements` on `Downloader.xpc` only; the entitlements
  file on the app only; no `--deep` beside `--sign`; the five extra verifications; `SUFeedURL` in
  the built plist and absent from the source plist; symlinks and the licence file in the final
  ZIP. New failing cases, none leaving output: no `SUPublicEDKey`; a malformed one; `SUFeedURL`
  present in the source plist; no framework in the products; signing a nested part fails;
  verifying a nested part fails.
- `AGENTS.md`, Toolchain traps, one entry: the first build in a fresh worktree or build path
  downloads Sparkle's binary (about 10 MB) from GitHub, so a session with no network cannot do it.
- Acceptance: the S1 commands, then `scripts/test-release.sh`.

**WP-U2. Update core.** Section 4.5, the two new files and their tests. No existing file changes.
- Acceptance: `scripts/test.sh unit --filter 'Update(Config|Model|Failure)|SparkleDriver'`, with a
  non-zero count, and `swift build -c release` with zero warnings.

**WP-U3. Island and About.** Section 4.5 (wiring) and section 6.
- `StatusNotices.swift`: the `appUpdate` kind with its four stages, the optional button, and
  `NoticeAction.update`. `IslandView.swift`: draw a row without a button. `targets`
  (`StatusNotices.swift:99`) skips a notice with no button.
- `SettingsTypes.swift` and `SettingsModel.swift`: actions `updatePrimary`, `toggleUpdateChecks`,
  `openReleases`, with matching effects. Each acts only on the About page, and the first two only
  when there is an updater. About's key rows (`SettingsModel.swift:797`) gain the three rows, in
  order, only then.
- `SystemSettings.swift`: `update` and `updateChecksAutomatically` on the state,
  `AboutInfo.releasesURL` (the repository URL plus `/releases`, a constant), and one pure function
  from phase to row title, value, target and footnote (the section 6 table).
- `IslandController.swift`: `updates`, the phase listener, `performNotice` and the three effects.
- Render every shot in section 6 and open them (the `bellhop-snapshots` skill), with a long
  version string ("10.10.10") in one fixture. Commit the PNGs.
- Acceptance: `scripts/test.sh unit --filter 'UpdateIsland|StatusNotices|UpdateNotice|NoticesAreNotSessions|AboutAndGeneral|SettingsGeneralAbout|SettingsKeyRows'`,
  then `scripts/gate.sh`.

**WP-U4. Release pipeline.** Section 4.8, and S2 first.
- `scripts/test.sh` runs the two new script tests in its full run.
- `scripts/test-release-workflow.sh`: add `SPARKLE_ED_PRIVATE_KEY` to the expected secrets and to
  the echoed-secret pattern. New checks, each with a mutation that must fail: the secret appears
  only in the signing step's `env` and in one `printf '%s' "$SPARKLE_ED_PRIVATE_KEY" |` line; that
  pipe runs the script through `env -u SPARKLE_ED_PRIVATE_KEY`; the build step's `env` does not
  have it; the guard job calls `check-newer-release.sh` and still has
  no secret; `gh release create` uploads `appcast.xml` with `--latest` and with neither
  `--prerelease` nor `--draft`; the feed check comes after publishing; the cleanup still runs
  always.
- `docs/releasing.md`: the key setup (section 9), the new secret in the table, the feed in "Each
  release", in "If a run fails" the feed cases from section 11, and the two repository settings
  R3 depends on (immutable releases; a tag ruleset that covers every tag, D3), and the lost-key
  steps from R2 (D2).
- Acceptance: `bash scripts/test-sign-update.sh && bash scripts/test-check-newer-release.sh && bash scripts/test-release-workflow.sh`.

**WP-U5. Cask and README.** Section 4.7.
- `README.md`: "Updating" is rewritten (Bellhop 0.3.0 and later update themselves, from Settings,
  About; from 0.2.0 or earlier, name the cask; a source build has no updater and updates with
  `scripts/install-main.sh` or `scripts/build.sh install`). The last line of "From a release" goes.
  One sentence on the daily check and its switch. One line naming Sparkle and its licence.
- Acceptance: `bash scripts/test-homebrew-cask.sh` and `git diff --check -- README.md`.

Done for the PR: `scripts/gate.sh --runs 2` green on a Mac, hosted CI green on the head, an
independent Opus review with no high finding (security for U1 and U4), the renders looked at, the
owner's public key committed (H1), and the rehearsal passed (H3).

## 8. Test plan

Automated tests use fakes, fixture bundles and keys made inside the test. None uses the Developer
ID, the notary service, the real update key, a Keychain, the network or a launched Bellhop.

Swift (`scripts/test.sh unit`):

| Suite | Positive | Negative |
|---|---|---|
| `UpdateConfigTests` | A plist with an https feed and a key, in an `.app`, gives a config. | No feed; no key; an empty key; an `http` feed; a bundle that is not an `.app`; nil info: each gives nil. The repo's own `Resources/Info.plist` (read through `#filePath`) has no `SUFeedURL` and does have the five policy keys with the values in 4.2, `SUSignedFeedFailureExpirationInterval` being the number 0. `Updates.live` for the test bundle is nil. |
| `UpdateModelTests` | Every row of the event table. The full path: check, found, `primary`, download with a fraction, preparing, ready, `primary`, installing; the held reply is answered with install exactly once each time. A scheduled find (no check first) gives `available`. An already-downloaded find gives `ready`. | `primary` while checking, downloading, preparing or installing does nothing. A second `primary` in `available` does not answer the reply again. A failure in a session the user did not ask for gives `idle`; in one they did, `failed`. `sessionEnded` keeps `upToDate` and `failed` and clears the rest. A reply is never answered after `sessionEnded`. Not found gives `upToDate` and acknowledges. |
| `UpdateFailureTests` | Each mapping in 4.5, including the two seen in V8 (1000 with underlying 3002, and 4005) as `other`. | No sentence contains the error's own text, a URL or a path. |
| `SparkleDriverTests` | Each callback sends its one event. The version is the item's display version. Install maps to `.install`, later to `.dismiss`. The permission request is answered with checks on and no profile. | No path answers `.skip`. The ignored callbacks change nothing. |
| `UpdateIslandTests` | Each phase raises, replaces or clears the one notice as section 6 says, without opening the island. The notice's button calls `primary`. The phase reaches `SystemSettingsState`. | With no updater: no notice, no Updates rows, key rows `[.openRepository, .quit]`, and the three actions do nothing. With settings open, the notice button does nothing (the existing rule). The in-progress notice is not a keyboard or click target. |
| Additions to `StatusNoticeTests`, `SystemSettingsTests`, `SettingsMenuViewTests`, `SettingsViewTests` | Titles, buttons and labels of the four stages; the phase table; the About actions and effects on the About page; `openReleases` opens exactly `AboutInfo.releasesURL`. | The actions are refused on other pages; the exhaustive action switches cover the new cases. |

Scripts (the full `scripts/test.sh`):

| Test | Positive | Negative |
|---|---|---|
| `test-release.sh` | The WP-U1 assertions. | The six WP-U1 failing cases. |
| `test-sign-update.sh` | The key is fed twice, and both must succeed with the same feed: exactly as the workflow does (`printf '%s' "$key" \|`, no trailing newline), and once with a trailing newline (the Keychain path). With the real pinned `sign_update` and a seed made in the test: a fixture archive whose plist carries the matching public key gives a feed with the right version, build, length, URL and minimum system version, a signature the Swift verifier accepts, and a feed `sign_update --verify` accepts. The key appears in no output and no file, and is not in the environment of the `sign_update` the script runs (a recording fake checks). The script's own text has no `<<`: a copy with a here-document or a here-string added fails the check. | **Bad signature:** an archive whose `SUPublicEDKey` is another key's fails and writes nothing; `verify-update-signature.swift` rejects a changed byte, another key and a malformed signature. A failing `sign_update` (a fake); empty input; a key of two lines or with other characters; a terminal on standard input; an existing output; a name that is not `Bellhop-X.Y.Z-B.zip`, including a prerelease suffix; a plist whose version or build differs from the name; a plist without `SUFeedURL` (a source build's archive): each fails and writes nothing. |
| `test-check-newer-release.sh` | Empty previous; 0.2.0/2 to 0.3.0/3; 0.9.0/9 to 0.10.0/10. | **Downgrade and no bump:** same build; lower build; same version with a higher build; lower version with a higher build; a previous name that does not parse; a non-numeric build. |
| `test-release-workflow.sh` | The real workflow passes every check. | Each new mutation in WP-U4 is rejected. |
| `test-homebrew-cask.sh` | The cask has `auto_updates true` and the two new `zap` paths. | An archive without the framework binary is refused; one that lists it twice is refused. |

Every output path: both architectures (`lipo -verify_arch` on the app, the hook and the five Sparkle
executables); the notch island and the status-item panel (a shot of each with the notice); the
release build and the source build (About with and without the group); the workflow release and a
release by hand (the same `sign-update.sh`).

Where each acceptance check is proved:

| Check | Automated | By the owner (section 11) |
|---|---|---|
| Two-build upgrade | `UpdateModelTests` full path; V7 | R2, R3 |
| Bad signature rejected | `test-sign-update.sh`; V8 | R5, R6, R7 |
| Prerelease not offered | The tag filter and the guard's pattern (`test-release-workflow.sh`); `sign-update.sh` refuses a suffixed name; `--latest`, never `--prerelease` | R12 |
| Downgrade not offered | `test-check-newer-release.sh`; V8 | R8 |
| Source build never updates | `UpdateConfigTests`; `UpdateIslandTests`; `test-release.sh` (no `SUFeedURL` in the source plist) | R10 |
| Settings survive | none possible without an install | R4 |
| Hooks work after the update | none possible without an install | R4 |
| Automation permission kept | none possible without an install | R4 |
| Prompt before install and restart | `UpdateModelTests` (nothing moves without `primary`); `SUAllowsAutomaticUpdates` false in the plist test | R3, R9 |

## 9. Owner setup, once

After WP-U1 is on the branch (it brings Sparkle's tools), in a checkout of that branch:

```sh
swift build                                   # fetches the pinned tools
T=.build/artifacts/sparkle/Sparkle/bin
"$T/generate_keys"                            # makes the key in your login Keychain, prints the public key
"$T/generate_keys" -p                         # prints the public key again, any time
```

1. Hand over the public key (the 44-character line). It is not a secret. It goes into
   `Resources/Info.plist` as `SUPublicEDKey`, in the PR.
2. Store the private key as the environment secret, straight from the Keychain, so it is never in
   a file. `generate_keys` keeps it as the password of a generic Keychain item (service
   `https://sparkle-project.org`, account `ed25519`); macOS asks before `security` may read it:

   ```sh
   security find-generic-password -s https://sparkle-project.org -a ed25519 -w |
     gh secret set SPARKLE_ED_PRIVATE_KEY --env release --repo HMetcalfeW/bellhop
   ```

   Back the key up (D2), one of:

   - Export it into your password manager and delete the file. `generate_keys -x` refuses a path
     that already exists, so name a new file in a private directory:

     ```sh
     d="$(mktemp -d)"; "$T/generate_keys" -x "$d/sparkle-private-key"
     # attach or paste "$d/sparkle-private-key" into the password manager, then:
     rm -r "$d"
     ```

     Deleting it removes the file but does not erase it from an SSD (`rm -P` does nothing on
     current macOS); FileVault is what protects the remains.
   - Or rely on your normal Keychain backup, if the login Keychain is in it: the key is the item
     "Private key for signing Sparkle updates".
3. Never paste the private key into a chat, an issue, a commit or a terminal command line.
4. Turn on the two repository settings R3 depends on: immutable releases, and a tag ruleset that
   covers every tag, not only `v*` (D3), with only you on the bypass list.

The key in the Keychain is what `sign_update` uses for the rehearsal. The secret is what the
workflow uses and cannot be read back. The backup is the third copy: R2 says what losing the
Keychain item and the backup costs.

## 10. Risks

| # | Risk | Mitigation |
|---|---|---|
| R1 | The Developer ID build fails to load Sparkle, or notarization rejects it. It cannot be tried with ad-hoc signatures. | Sparkle's documented signing order; the same-team check in `verify_signatures`; rehearsal R1 runs the real thing before any tag. |
| R2 | **The EdDSA key is lost.** No feed can be signed, and an installed copy reads a signed feed or none (D1), so installed copies cannot be updated in place. Sparkle's own recovery (an unsigned feed after 20 days, then a Developer-ID-signed disk image accepted in place of the EdDSA signature; `SUAppcastDriver.m`, `SUUpdateValidator.m`) is unavailable by design. | Prevention: the key exists in the Keychain, in the backup (section 9) and, write-only, as the secret. If it is lost anyway (D2): make a new key, commit its public half, set the new secret, and publish the next release signed with it. That release's notes and the README say that every installed copy must be reinstalled once, by downloading the ZIP or with `brew upgrade --cask bellhop`; copies installed from then on update themselves again. A planned rotation needs none of that while the old key exists: ship one release, signed with the old key, whose Info.plist carries the new public key. |
| R3 | **The EdDSA key leaks.** The holder can sign a feed and an archive that every installed copy accepts and runs. The Developer ID does not stop it: after the EdDSA check Sparkle requires only some intact code signature, ad hoc included, and removes quarantine (4.1). What is left is that the holder must also get the files served from the feed URL, which follows whichever release is marked latest. | Keeping the key in: the `release` environment behind the approval, one step, standard input, absent from child environments. Keeping a forged release out: GitHub's immutable releases, so a published release's assets and tag cannot be replaced; a tag ruleset on every tag (D3), so no one else can publish a release (on any tag) and mark it latest; the `release` environment as the only path that publishes. After a leak: rotate at once with the old key (R2), knowing that copies which have not yet taken that release still trust the old key. |
| R4 | A release is published by hand without `appcast.xml`. The stable URL is 404 until the next release: manual checks fail and scheduled ones fail silently. | The workflow always uploads it and checks the public URL. `docs/releasing.md` gives the by-hand steps. |
| R5 | A build number is not bumped, so the release is never offered. | The guard job refuses the tag before anything is signed (U14). |
| R6 | 0.3.0's updater has a fault found only in the field. Those users are no worse off than on 0.2.0, but plain `brew upgrade` now skips them. | The rehearsal. The named `brew upgrade --cask` and the ZIP keep working; the next release's notes say to use them. |
| R7 | The custom driver mishandles a callback Sparkle adds or changes, and a session hangs. | The pin is exact. A Sparkle bump is its own change: new licence file, `SparkleDriverTests`, and rehearsal R2 and R3 again. |
| R8 | A held offer goes stale: the notice shows 0.3.1 for days while 0.3.2 exists. | The user gets 0.3.1, then 0.3.2 the next day. A restart of Bellhop checks afresh. Accepted for v1. |
| R9 | Bellhop runs from a quarantined download folder or a read-only place and cannot replace itself. | The failure sentence says to move it. Homebrew and the README install to an Applications folder. |
| R10 | Fresh worktrees, fresh build paths (`scripts/gate.sh`) and CI download the 10 MB binary each time; a sandbox with no network cannot build. | The `AGENTS.md` note. SwiftPM's shared cache covers repeat builds under the same home. |
| R11 | WP-U3 edits files that #49, the model picker, notch approvals and relay R7 also edit (`IslandController.swift`, `SettingsModel.swift`, `Snapshot.swift`, `docs/screens/`). | U3 goes last, merges `main` before its final gate, and re-renders after every merge. Its changes are additive. |
| R12 | The repository is renamed or moved, and installed copies still ask the old URL. | GitHub redirects a renamed repository. A real move ships one release, from the old place, whose `SUFeedURL` is the new one. |
| R13 | A rehearsal leaves `SUFeedURL` in the user's defaults. | Section 11 ends by deleting it. The source build ignores it (U9). A release build with a stray value can only be offered updates signed by the real key (U4). |

## 11. Rehearsal, and the first updater release

### Rehearsal (owner, before tagging 0.3.0)

Best done with a second macOS user account, so the test install's hooks and defaults are not the
dev account's: build, sign and serve in the dev account; install, write the default and click in
the test account (127.0.0.1 is the same Mac for both). Needs the PR's head checked out and clean,
`BELLHOP_DEVELOPER_ID` and `BELLHOP_NOTARY_PROFILE` as for 0.1.0, and the key in the Keychain
(section 9).

```sh
scripts/release.sh 0.3.0 3                      # build A
scripts/release.sh 0.3.1 4                      # build B: same commit, throwaway numbers
T=.build/artifacts/sparkle/Sparkle/bin; W="$(mktemp -d)"; cp build/releases/Bellhop-0.3.1-4.zip "$W/"
```

Write `$W/appcast.xml` from the template in 4.3 with version 0.3.1, build 4, the URL
`http://127.0.0.1:8123/Bellhop-0.3.1-4.zip`, and the length and signature that
`"$T/sign_update" "$W/Bellhop-0.3.1-4.zip"` prints. Sign it with `"$T/sign_update"
"$W/appcast.xml"`. Then:

```sh
python3 -m http.server 8123 --bind 127.0.0.1 --directory "$W" &
defaults write dev.bellhop.app SUFeedURL http://127.0.0.1:8123/appcast.xml
```

Run the `defaults write` line in the test account. Install build A in that account's Applications
folder, open it, click Connect.

| # | Do | Expect |
|---|---|---|
| R1 | Open A. | It launches with no Gatekeeper warning and the island appears. (This also means `release.sh` got both builds through notarization.) |
| R2 | Settings, About, Check for Updates. | "Update to 0.3.1", and the notice in the island. |
| R3 | Update, then Restart. Once more from A: Update, then quit instead of Restart, and reopen. | Downloading, Preparing, "Restart to Update"; Bellhop reopens as 0.3.1 (4). After the quit, Bellhop does not reopen by itself, and opening it shows 0.3.1 (4). |
| R4 | In the updated copy: check the sounds, shortcuts and Open at Login you set in A; Hooks page; start a Claude and a Codex session; click a session. | Settings as left; both agents Connected; sessions appear; the terminal tab comes forward with no new Automation prompt. |
| R5 | Reinstall A. Append a byte to the served ZIP. Update. | "The update couldn't be installed (error …)". A still runs and is still 0.3.0. |
| R6 | Restore the ZIP. Put a signature from a throwaway key in the feed's enclosure (`head -c 32 /dev/urandom \| base64 > "$W/k"; "$T/sign_update" --ed-key-file "$W/k" -p …`), and re-sign the feed with the real key. Update. | Refused, as R5. |
| R7 | Serve the feed unsigned. Check. | A failure sentence; no update offered. |
| R8 | Serve a correctly signed feed that lists build 2. Check. | "Up to date". |
| R9 | Restore the good feed. Quit A; `defaults write dev.bellhop.app SULastCheckTime -date "$(date -v-1d -v+30S)"`; open A and wait a minute without touching it. | The ring on the collapsed island and the notice inside; no window; nothing downloads until Update is clicked. |
| R10 | On the dev account, with the same `SUFeedURL` default written: open the source build's About. | No Updates group. `plutil -extract SUFeedURL raw ~/Applications/Bellhop.app/Contents/Info.plist` fails. |

Afterwards: stop the server, `defaults delete dev.bellhop.app SUFeedURL` in every account used,
delete the two rehearsal ZIPs from `build/releases`, the test install and `$W`.

### 0.3.0, the first build that can update itself

1. **Before the tag:** #53 and this PR are merged; `SPARKLE_ED_PRIVATE_KEY` is in the `release`
   environment; `SUPublicEDKey` is on `main`; the rehearsal passed.
2. **Bump** `Resources/Info.plist` to 0.3.0, build 3, by PR.
3. **Tag** `v0.3.0` on that merge and push it. Approve the `release` deployment after checking the
   run's commit, as in `docs/releasing.md`.
4. **The run** checks that 0.3.0 (3) is newer than the latest release, builds, signs, notarizes,
   signs the update, writes the feed, publishes the ZIP, its checksum and `appcast.xml`, checks the
   public feed, and pushes the cask with `auto_updates true`.
5. **0.2.0 and 0.1.0 have no updater.** The release notes that `release.sh` writes say, from 0.3.0
   on: "Bellhop 0.3.0 and later update themselves (Settings, About). From an earlier version:
   `brew upgrade --cask hmetcalfew/bellhop/bellhop`, or download the ZIP below and replace the
   app. A plain `brew upgrade` skips apps that update themselves."
6. **Check the real feed:** install 0.3.0 in the test account and use Check for Updates. "Up to
   date" proves the public URL, the redirect and the feed's signature with the production key.
7. **The dev Mac** gets `scripts/install-main.sh` as always. Its About shows no Updates group.
8. **0.3.1 is the first real in-app update.** Before announcing it, open the 0.3.0 test install
   (ideally a Homebrew-installed one): notice, Update, Restart, then R4's checks.
9. **R12, once:** by hand, create a prerelease on a throwaway tag such as `v0.3.1-rc.1` (the
   workflow's tag filter ignores it) with any file attached; `curl -sI` on the stable feed URL
   still redirects to the latest stable tag; delete the prerelease and its tag.

If something goes wrong:

- **The feed check fails after publishing.** The release is public but not offered. Rebuild the feed
  by hand: download the release's ZIP, then `security find-generic-password -s
  https://sparkle-project.org -a ed25519 -w | scripts/sign-update.sh Bellhop-X.Y.Z-B.zip
  appcast.xml`, and `gh release upload vX.Y.Z appcast.xml`. With immutable releases on, a published
  release cannot take or replace an asset: cut the next patch release instead.
- **A release is bad.** Delete it (`gh release delete vX.Y.Z`). `latest` falls back to the release
  before it, whose feed offers that version, so nobody else is offered the bad build. Copies that
  already took it stay on it until the next release: Sparkle never downgrades. If immutable releases
  refuse the deletion, cut the next patch release at once instead.
- **The updater itself is broken in a shipped build.** Homebrew by name and the ZIP still work; say
  so in the next release's notes and fix forward.
