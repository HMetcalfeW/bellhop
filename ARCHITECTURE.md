# Architecture and tech stack

What Bellhop is built from, everything it depends on, and how the pieces fit. This file is written
from the code. When a dependency, framework or external service changes, this file changes in the
same PR (see [Dependency policy](#6-dependency-policy)). For how to build, test and release, read
[CONTRIBUTING.md](CONTRIBUTING.md).

## 1. Overview

Bellhop is a macOS app with no Dock icon and no window. It lives in the notch (a pill on a Mac
without one) and shows what Claude Code, Codex and Antigravity CLI sessions are doing. The agents are not polled.
Each agent runs a small helper, `bellhop-hook`, on every hook event. The helper adds the agent's
process id, tty and terminal, writes a spool file, and sends one JSON envelope over a Unix socket to
the app. The app folds envelopes into a `SessionStore`, the island UI renders the store, and a click
jumps to the session's terminal.

```
 Claude Code / Codex / Antigravity CLI
        | run hook commands from ~/.claude/settings.json, $CODEX_HOME/hooks.json
        | or ~/.gemini/config/hooks.json
        v
   bellhop-hook  (Sources/BellhopHook)
        |-- spool file: ~/Library/Application Support/Bellhop/sessions/<id>.json
        |-- Unix socket: ~/Library/Application Support/Bellhop/bellhop.sock
        v
   Bellhop.app  (Sources/Bellhop)
     EventServer -> SessionStore -> island UI (NSPanel + SwiftUI)
        |                               |
        |                               +--> Jumper: osascript, `open`, wezterm / kitty / tmux CLIs
        |                                    -> the session's terminal tab
        |
        +-- decide.sock <-- `bellhop-hook await` / `codex-await` (Allow and Deny in the island,
        |       |           and phone approval; each opt-in, nothing listens while both are off)
        |       +--> ntfy server (HTTPS) <--> phone page (docs/remote), end-to-end encrypted
        |
        +-- external.sock <-- local external signals (opt-in, off by default)
        |       ExternalEventServer -> ExternalNoticeStore
        |
   bellhop-hook agy-install / agy-status  (edits ~/.gemini/config/hooks.json only)
   bellhop-hook codex-install / codex-status
        +--> `codex app-server` over stdio, newline-delimited JSON-RPC
             (initialize, hooks/list, config/batchWrite: Codex trusts Bellhop's hooks)
```

If the app is not running, the hook still writes the spool file and exits 0. The app reads the spool
when it starts, so sessions that began while it was closed still appear. In event mode the hook
prints nothing to stdout, except the `{}` Antigravity requires for every event but `PreToolUse`
(`HookDialect.reply`), and has a 3 second alarm, so it cannot hold an agent up. Two modes differ:
`bellhop-hook await` prints the phone verdict and waits longer (its own alarm: 310 seconds for Claude
Code, 130 for Codex; `Await.swift`), and `bellhop-hook statusline` prints the usage line with a
2 second limit. `bellhop-hook agy-statusline` is Antigravity CLI's counterpart. Both are thin wrappers
(`ClaudeStatusLine.swift`, `AgyStatusLine.swift`) over `StatusLineTap.swift`, which holds the alarm, the
64 KB stdin cap and the install code. The CLI pipes its status-line payload to `agy-statusline`, which
keeps only the quota windows in `usage/agy.json` (no account, plan, model or path) and prints nothing. The
installed entry carries `stack_with_default`, so with empty output the CLI's own line stays as it was.
Claude Code’s estimated session cost requires a separate opt-in. Bellhop receives the estimate keyed
to the Claude session and keeps it in memory. The quota files still contain only quota windows and
their observation times.

Separate controls in the expanded island open **Plan Usage** and **This Mac**. The left control
shows provider readings and opens limits, reset times, opt-in plan and credit details, and cost
estimates. The session brief's cost link also opens Plan Usage. The right control opens system
and agent activity or, for a disk space or folder growth warning, Storage.

**This Mac** samples resources immediately and every two seconds while open. `MacResourceSampler`
uses Mach host CPU and VM statistics and `statfs` on the startup data volume. It reads the Mac's
current-user process table through `ProcessTree`, verifies the executable of candidate agents, and
attributes each child to its nearest recognized agent. CPU and physical footprint use the Mac's total
CPU capacity and RAM. Disk I/O is each agent's share of measured agent reads and writes. Short-lived
processes may exit between readings, and missing counters are shown as unavailable. The sampler holds
only its latest baseline of process identities and counters in memory. Leaving the resource readout
stops foreground sampling.

**This Mac → Storage → Monitor This Mac** is off by default. App launch restores consent through
`StorageWatch`. When enabled, `ResourceWatch` checks host CPU, system memory pressure and available
startup disk space without reading the process table. Sustained concerns appear on **This Mac**,
alongside the provider readings. Both watches pause on sleep, resume on wake and stop on quit or
opt-out. The foreground resource readout works without background consent.

`StorageScanner` estimates allocated bytes by reading directory and file metadata under explicitly
chosen local folder roots. It bounds each walk, skips symlinks, submounts and special files, and
keeps complete root and immediate-child measurements, with up to 32 of the largest children per root.
A partial check can still compare folders measured under roots that were complete on both days.
Automatic checks run at most once per day while awake, idle and on known external power. They
use CoreGraphics for idle time and IOKit Power Sources for power. Check Now runs on request.
`StorageHistory` uses serial utility I/O to atomically record the version, consent, watched directories and pinned identities,
last attempt and up to two daily samples in private `StorageWatch.json` under Bellhop’s Application
Support directory. Turning monitoring off immediately stops both watches and clears the watched
folders and history. A private revocation marker can keep monitoring off when the old history file
cannot be removed. Quit waits up to five seconds for pending opt-outs or folder removals, and
cancels quitting if the revocation is still unconfirmed. Storage offers a retry when saved history
cannot be cleared.
No folder names, usage history or resource concerns go to the relay, logs or any external service.

The app ignores an envelope that has a top-level `schema` field. Event mode adds `"classifier": true` to the envelope when `BELLHOP_CLASSIFIER=1` is set, as it is for the agents Bellhop's own Custom Command starts.
A last message over 4,000 characters is sent as its first 1,500 and last 2,500 joined by ` … `, so the closing question survives; a prompt, a message and an error keep their first 4,000, and each string in `tool_input` keeps its first 1,500. Before that cut the hook runs the shared secret rules (`Redactor`, in `BellhopSupport`) over the whole last message and, when it finds a secret, sets `last_assistant_message_had_secret: true` on the event (never any text; absent otherwise); a message too long to scan in the hook's time (200,000 UTF-16 units) is flagged without a scan. Before it removes the tool output, the hook also reads the output of a finished `gh pr create` and, when it holds links of created pull requests, adds `opened_pull_requests`: at most five links and no other text of the command or its output (`OpenedPullRequests`, in `BellhopSupport`; Claude Code's `gitOperation` record is not read). The app keeps them in memory per session, each with when a list proved it closed.

The Codex `model/list` call is made by the hook, never by the app itself. `bellhop-hook
codex-models` asks `codex app-server` for the account's models, and falls back to the catalog built
into the installed Codex (`codex debug models --bundled`, offline); the New Task form reads it.
`bellhop-hook harness-config read codex --models` asks for the same list only while the Agent settings
page is open.

**Show external signals** starts the owner-only `external.sock` listener for local publishers
such as Doorman. Turning it off stops the listener and clears the in-memory notices. Doorman runs
separately and sends `bellhop.external.v1` snapshots over that socket. The return brief uses
in-memory receipts to include newly arrived notices that are still active.

## 2. Tech stack

| Area | What Bellhop uses | Where it is set |
|---|---|---|
| Language | Swift, `swift-tools-version: 6.0`; every target builds in Swift 5 language mode | `Package.swift` |
| Minimum macOS | 14 (`.macOS(.v14)`, `LSMinimumSystemVersion` 14.0). Only the Smart Titles On-Device source needs macOS 26: its framework is weak-linked, so the app still launches on 14 to 25 and that row reads "Needs macOS 26" | `Package.swift`, `Resources/Info.plist`, `Sources/Bellhop/SmartOnDevice.swift` |
| UI | SwiftUI views hosted in one AppKit `NSPanel` subclass (`IslandPanel`) through `NSHostingView`; `NSStatusItem` for the menu bar item; `NSOpenPanel` for file choosers; clicks are routed by `IslandController`, not SwiftUI gestures, because the panel rarely becomes key: it can only when a click or the hot key opened the island (`keyAllowed`), so the user keeps typing in their terminal otherwise | `Sources/Bellhop/IslandController.swift`, `StatusItem.swift`, `SettingsServices.swift` |
| App type | Agent app (`LSUIElement`): no Dock icon, no window | `Resources/Info.plist` |
| Concurrency | Grand Central Dispatch (`DispatchQueue`, `DispatchSource` for sockets and timers), `@MainActor` for UI state, `async`/`await` for networking and the relay, the `@Observable` macro (Observation) for models. No Combine | `Sources/Bellhop` |
| Persistence | `UserDefaults`, JSON files in `~/Library/Application Support/Bellhop`, two Keychain items of its own (the phone pairing and, if the user pastes one, the Smart Titles API key) | see section 3 |
| Testing | Swift Testing (`import Testing`, `@Test`, `@Suite`) in `Tests/BellhopTests`; bash and python3 end-to-end scripts (`scripts/test-*.sh`, `scripts/test-task-hook.py`) | `Tests/`, `scripts/test.sh` |
| Build | SwiftPM only. Command Line Tools are enough; there is no Xcode project. `scripts/build.sh` builds a release and assembles the `.app` | `Package.swift`, `scripts/build.sh`, `scripts/assemble-app.sh` |
| Packaging | `scripts/assemble-app.sh` copies the `Bellhop` and `bellhop-hook` executables, `Resources/Info.plist` and `Resources/AppIcon.icns` into `Bellhop.app`. A release is a universal binary (`arm64` and `x86_64`, `lipo`) in a zip named `Bellhop-<version>-<build>.zip` | `scripts/assemble-app.sh`, `scripts/release.sh` |
| Signing and notarization | `codesign` with the Developer ID identity from the environment and `Resources/Release.entitlements` (the Apple Events entitlement), `xcrun notarytool`, `xcrun stapler`, `spctl` to assess. Local builds use a self-made identity (`scripts/make-signing-identity.sh`) or ad-hoc signing | `scripts/release.sh`, `scripts/build.sh` |
| Distribution | GitHub Releases serves the notarized ZIP, checksum and signed Sparkle appcast from the latest stable release. The Homebrew cask in `HMetcalfeW/homebrew-bellhop` is regenerated from the same ZIP | `.github/workflows/release.yml`, [Releasing (maintainers)](CONTRIBUTING.md#releasing-maintainers), `scripts/update-homebrew-cask.py` |
| Update signing | The pinned Sparkle `sign_update` signs the ZIP and appcast with a private key supplied on stdin. CryptoKit checks the ZIP signature against the app's embedded public key before the appcast is published | `scripts/sign-update.sh`, `scripts/verify-update-signature.swift` |
| CI | GitHub Actions runs "Swift and hook tests" and "Static checks" on every PR to `main`. Two macOS jobs, one matrix, split `scripts/test.sh mac` (every stage except check-banned, ci-workflows and ci-changes) between them: `unit`, and `scripts` with a zero-warning release build that runs beside its stages. `unit` runs on `macos-26`. `scripts` runs on `macos-26-intel`, a separate runner pool, except in the nightly run, where it uses `macos-26`: a pull request compiles only the `x86_64` release (as does a push to `main`), and the nightly run builds the `arm64` one. "Swift and hook tests" is an `ubuntu-latest` job that passes only when both do. On a PR that changes nothing the test-entry and hang-guard stages read, the `scripts` job leaves those two out, and on a PR that changes only the app, its Swift tests (`IslandSurfaceTests.swift` aside), renders, `README.md` or docs it runs the release build and no stage (`script_tests`). Outside pull requests, each macOS job restores SwiftPM's shared download cache (the Sparkle clone and binary artifact) through `actions/cache`, pinned by commit SHA like the other actions; a pull request downloads them afresh. The `unit` job also reuses compiled output: after its tests pass on `main` (a push or the nightly run) it records each tracked file's blob id and modification time in `.build` and saves it with `actions/cache/save`. A restore can write outside `.build`, so this workflow restores nothing for a pull request from a fork, or one whose head repository is gone: it builds from nothing. A pull request from a branch of this repository first only looks the entry up (`lookup-only`) and asks GitHub's cache API (`gh api`, with the job's read-only token) who saved it: `main` must hold that name, and neither the run's own ref nor its base may hold an entry the name matches. Only then does it restore that name, and it gives unchanged files their recorded times, so only what changed is rebuilt. Anything else removes `.build` and builds from nothing, and the tests do not run if `.build` can be neither removed nor moved away. The key holds the toolchain, the package pins and any `.gitattributes`. Runs on `main` never restore and this workflow saves only on `main`. A pull request's copy of the workflow can be edited to save under its own ref, which `main` and other pull requests never read. The check refuses such an entry, but one saved between the check and the restore would still be unpacked; that window remains only for branches in this repository. Both checks become required at the [owner cutover](MAINTAINERS.md#hosted-pr-gate-cutover). The `ubuntu-latest` "Static checks" job runs shellcheck, actionlint, `scripts/check-banned.sh` and `scripts/test.sh portable`, which is exactly those three stages and runs no Swift; `scripts/test.sh` with no argument runs `mac` and `portable`. A `Which checks apply` job on `ubuntu-latest` (`scripts/ci-changes.sh`) skips the macOS jobs and `Swift and hook tests` for a docs-only PR by design; a push to `main` or the nightly run never skips them. Pushes to `main` share one concurrency group, so a waiting push run is cancelled when a newer push arrives, a running one is left to finish, and the newest commit is tested, with the nightly run as the backstop. The macOS jobs also run nightly on `main`; that scheduled run has a Linux report job that opens, updates and closes one GitHub issue for the ongoing failure. The release workflow checks the tag on `ubuntu-latest` and signs, notarizes and publishes on `macos-26` behind the protected `release` environment | `.github/workflows/macos-tests.yml`, `.github/workflows/lint.yml`, `.github/workflows/release.yml`, `scripts/ci-changes.sh` |
| Scripting | bash for build, test, release and worktree tooling; python3 (standard library only) for release metadata, the cask generator and test helpers; Swift scripts render the icon and verify the update signature | `scripts/` |
| Phone page | One static page in plain HTML, CSS and ES modules using the browser's Web Crypto. No third-party code. A Node test file (`relay.test.mjs`) exists; `scripts/test.sh` does not run it | `docs/remote/` |

## 3. Dependencies

### 3.1 Swift packages

None. `Package.swift` declares no `dependencies`, and the only linker setting is the system
`sqlite3` library on the `Bellhop` target.

Planned (not on `main`):

| Package | Pin | Why |
|---|---|---|
| [Sparkle](https://github.com/sparkle-project/Sparkle) | exactly 2.10.1 | In-app updates from signed GitHub Releases, drawn inside the island with a custom user driver |

### 3.2 Apple system frameworks

From `rg --no-filename "^\s*import " Sources | sort -u`:

| Framework | Used for |
|---|---|
| Foundation | Everywhere: files, JSON, `Process`, `URLSession` |
| Darwin | Unix sockets (`socket`, `bind`, `getpeereid`), `sysctl` process table reads, signals, in both the app and the hook. The This Mac page also uses Mach host statistics, `statfs`, `proc_pidpath` and `proc_pid_rusage` locally through `MacResourceSampler` |
| SwiftUI | The island, settings and setup views, theme and motion |
| AppKit | `NSPanel`, `NSStatusItem`, `NSWorkspace`, `NSScreen`, global event monitors, `NSOpenPanel` |
| IOKit.ps | Reads the power source type for the idle Storage check |
| Dispatch | Schedules background host samples and receives macOS memory-pressure notifications |
| Observation | The `@Observable` models |
| CoreGraphics | Geometry and colour, display-sleep and idle checks (`SystemPresence.swift`), QR image rendering |
| CoreImage | The pairing QR code (`CIFilterBuiltins`) and snapshot rendering |
| QuartzCore | Motion and animation |
| AVFoundation | `AVAudioPlayer` for alert sounds, waveform and clip rendering |
| iTunesLibrary | `ITLibrary`, to list the user's songs as alert-sound choices (needs `NSAppleMusicUsageDescription`) |
| CryptoKit | AES-GCM, HKDF, HMAC and P-256 for the phone relay; a SHA-256 cache key in `SmartText.swift` |
| Security | The login Keychain items Bellhop created for phone pairing and Smart Titles (`KeychainSecretStore.swift`), and code signature validation for the running and saved apps (`UpdateRecovery.swift`) |
| ServiceManagement | `SMAppService.mainApp`, for Open at Login |
| Carbon.HIToolbox | `RegisterEventHotKey`, the global Control-Option-B shortcut |
| SQLite3 | Read-only access to Codex's `state_5.sqlite` (also linked through `linkedLibrary("sqlite3")`) |
| UniformTypeIdentifiers | File types for the sound and command choosers |
| os | `Logger` (the jump and motion logs) |
| CoreFoundation | Low-level helpers in `StatusLineTap.swift` and `ClaudeStatusLine.swift` |
| FoundationModels | Apple's on-device language model, for the Smart Titles On-Device source: `SystemLanguageModel` for its status and `LanguageModelSession` for one title request, behind the `OnDeviceModel` seam in `SmartOnDevice.swift`. The import and every use sit under `#if canImport(FoundationModels)` and `#available(macOS 26, *)` (checked once, in `OnDeviceModels.live()`), and the framework is weak-linked (`LC_LOAD_WEAK_DYLIB`), so `Package.swift` is unchanged and older macOS versions launch. It sends nothing: the model runs on this Mac with no key and no network, and it writes titles only |

### 3.3 Programs invoked at runtime

| Program | When | Where |
|---|---|---|
| `/usr/bin/osascript` | Focus the right Terminal or iTerm2 tab, open a new task, list Terminal profiles and apply the chosen profile to a new window, or resume a session | `Jumper.swift`, `TaskLauncher.swift`, `TerminalDriver.swift` |
| `/usr/bin/open` | Relaunch the app after an update or restart | `StatusNotices.swift` |
| `codex` | `codex app-server` (hook trust and status and opt-in `account/rateLimits/read`) from `bellhop-hook`; New Task starts it. Found in `/opt/homebrew/bin`, `/usr/local/bin`, `PATH`, and the copies bundled inside the VS Code and Cursor `openai.chatgpt-*` extensions | `CodexRPC.swift`, `TaskCommand.swift`, `CodexLocator.swift` |
| `claude` | Detected on `PATH` to know Claude Code is installed. New Task starts it. Idle quota refresh uses the fixed `/usage` command in JSON print mode with tools and session persistence disabled, on version 2.1.353 or later | `Setup.swift`, `TaskCommand.swift`, `IdleUsageReader.swift` |
| `agy` | Version 1.5.22 and later support `agy usage --json` for idle quota refresh. Bellhop keeps the Gemini five-hour and weekly windows | `IdleUsageReader.swift`, `AgyUsage.swift` |
| `gh` (GitHub CLI) | `gh pr list` in a session's folder to label rows with pull requests, including to tell which of those a session opened are still open (their links come from the hook and need no call); skipped when `gh` is not installed, and the setting is on by default. Apart from the app, `scripts/gate.sh` runs `gh repo view` and `gh api` only with `--post-status`, to read the repository name and post one commit status for the commit it gated | `PullRequests.swift`, `scripts/gate.sh` |
| `bellhop-hook` (inside the app bundle) | The app runs it for hook install, removal and status, and for the Claude Code and Antigravity CLI usage status lines | `IslandController.swift`, `TaskUsage.swift`, `CodexHooks.swift` |
| `wezterm`, `kitty`, `tmux` | Focus a pane or window (`wezterm cli activate-pane`, `kitty @ focus-window`, `tmux select-pane` and friends) | `Jumper.swift` |
| A session's own process (Claude Code, or a Codex TUI) | Process inspection, then one SIGTERM, only for the idle session whose Restart the user confirmed. The pid, its start time, its program and its terminal are read with `sysctl` (for a Codex TUI also the thread it provably holds) and must match the session's record. Then one `kill(pid, SIGTERM)`, a wait of up to 8 s for the exit, and nothing more: no other signal, no process group, no retry. The call is made in `SessionStop.swift` only, and `scripts/check-banned.sh` fails on any other new `kill(` | `SessionStop.swift`, `CodexTerminals.swift`, `scripts/check-banned.sh` |
| `/bin/sh` | The relaunch command | `StatusNotices.swift` |
| The Smart Titles custom command (a file the user chose) | Only when Settings → Smart Titles is set to Custom Command: one run per title or turn-line request, and one for Send Test Request. Started with `posix_spawn`, no shell and no arguments, in a fresh temporary directory, in its own process group. Its environment is an allowlist (`PATH`, `HOME`, `TMPDIR`, `LANG`, `LC_ALL`, `LC_CTYPE`, `BELLHOP_CLASSIFIER=1`) and never holds the API key. 20 s timeout (SIGTERM, then SIGKILL), 16 KB cap on stdout, stderr discarded. It runs as the user, so Bellhop cannot make a hostile program safe | `SmartClassifiers.swift`, `SmartTextService.swift`, `docs/smart-titles.md` |

The app and the hook read the process table with `sysctl` (shared `ProcessTree`), not with `ps` or `lsof`, and the app reads Git branches by
parsing `.git/HEAD`, not by running `git`.

Terminals Bellhop knows how to focus, by bundle id in `Jumper.swift`: Terminal, iTerm2, WezTerm,
kitty, Ghostty, Warp, and the editors VS Code, VS Code Insiders, VSCodium, Cursor, Windsurf and Zed.
Terminal and iTerm2 are focused by tab through AppleScript, and WezTerm by pane through its CLI. kitty's
CLI can focus a pane only when `KITTY_LISTEN_ON` is in Bellhop's own environment, which it isn't when the
app is opened from Finder. Otherwise kitty comes forward as an app, like the rest.

### 3.4 External services

ntfy, the iTunes Search API and the Anthropic API are
opt-in or user-triggered. The `gh` lookup is on by default when `gh` is installed, and **Settings → Show pull
requests (uses GitHub CLI)** turns it off.

| Service | What is sent | When |
|---|---|---|
| ntfy (`https://ntfy.sh`) | Encrypted alert and approval messages, and the long-poll for the phone's signed reply | Only after the user pairs a phone. Phone approval is off by default. `NtfyTransport.swift`, `RelayProtocol.swift` |
| Apple iTunes Search API (`itunes.apple.com`, previews from `apple.com` and `mzstatic.com` hosts) | A song search term | Only when the user searches for a song as an alert sound. No identifiers, cookies or cache. `MusicPreviewSearch.swift` |
| Anthropic API (`https://api.anthropic.com`) | `POST /v1/messages`: the user's first and latest prompt, or an agent's last message, after the privacy pipeline (up to 600, 300 and 1,200 characters; secret-looking text is skipped, protected paths become `[path]`; never tool output, files, commands or plans). `GET /v1/models`: the key and nothing else, when the user opens the Model page and once right after a key is pasted. Both carry the user's own API key in the `x-api-key` header | Off by default. Only while **Settings → Smart Titles** is set to Claude API and a key was pasted. Never from replayed sessions at launch. At most 2 requests at once and 500 a day, paused 5 minutes after 3 failures in a row. Never a usage or OAuth endpoint. `SmartClassifiers.swift`, `SmartTextService.swift`, `docs/smart-titles.md` |
| GitHub, through the user's own `gh` | What `gh pr list` sends, using the user's own `gh` login. Separately, `scripts/gate.sh --post-status` sends a repository lookup and one commit status for the commit it gated, through the same login | On by default, while the pull-request setting is on and `gh` is installed. `gh` holds the login. The gate script posts only when run with `--post-status` |
| Claude, Codex and Antigravity providers through their installed CLIs | Read-only quota checks. The CLIs handle authentication and any provider requests. Bellhop retains only quota windows and observation times in memory | Off by default. Requires **Settings → Usage & Costs → Refresh usage while idle** and each provider’s usage setting. Claude and Antigravity also require Bellhop’s status line. `IdleUsageReader.swift`, `TaskUsage.swift` |
| GitHub Releases, through Sparkle | The signed appcast request and, after acceptance, the release archive request | Release builds check daily by default and on demand when no offer is pending. A pending offer holds the Sparkle session until accepted or the app quits. Users can disable scheduled checks in About. Restore uses a local copy. |

**Feedback or Report an Issue** in About opens the repository's fixed GitHub issue chooser
in the browser. Bellhop adds no query parameters and submits nothing. GitHub hosts the bug
and feature forms and links to a private security reporting form.

The phone page itself is served from `https://hmetcalfew.github.io/bellhop/remote/` (the default
`RelayConfig.defaultPageURL`; its source is `docs/remote/`).

The app never calls usage or OAuth endpoints directly and never reads `~/.codex/auth.json` or other
credentials. Idle refresh prefers local usage files and considers the CLI when a window has reset or
local data is missing or at least 11 minutes old. Failed checks preserve the previous observation time.

### 3.5 Files Bellhop reads and writes

Paths are under the home folder. `bellhop-hook` honours `BELLHOP_HOME` and `CODEX_HOME` as
overrides. The app reads the real home folder (`homeDirectoryForCurrentUser`) and takes a test-only
override for its support folder (`Paths.support` in `SessionStore.swift`); tests use temp homes.

| Path | Access | What |
|---|---|---|
| `~/.claude/settings.json` | Read and write | `bellhop-hook install` adds and removes Bellhop's hook entries and its usage status line; the app reads it to report status. Other entries stay |
| `~/.gemini/antigravity-cli/settings.json` | Read and write | `bellhop-hook agy-statusline-install` and `-uninstall` patch only the `statusLine` key, and only when the user switches Show Antigravity usage on or off in Settings; a status line of the user's own is never replaced, and a backup is made first. The app reads it to report status |
| `~/.codex/hooks.json` (`$CODEX_HOME`) | Read and write | `bellhop-hook codex-install` adds and removes Bellhop's hook entries |
| `~/.gemini/config/hooks.json` | Read and write | `bellhop-hook agy-install` adds and removes Bellhop's one named hook, `"bellhop"`; every other hook and key stays. A project's `.agents/hooks.json` is never touched |
| `~/.codex/config.toml` | Written only by Codex | Trust for the hooks is written through `codex app-server` (`config/batchWrite`), after a backup. Bellhop never edits the file itself |
| `~/.claude/projects/` | Read only | Claude Code transcripts, for session history and titles |
| `~/.vscode/extensions`, `~/.cursor/extensions` | Read only | Extension icons (`Marks.swift`) and the Codex binary bundled in the OpenAI extension (`CodexLocator.swift`) |
| `settings.json.bellhop-backup-<time>`, and the same suffix beside `hooks.json` and `config.toml` | Write | A timestamped backup copy made before Bellhop or Codex changes the file (`Installer.backUp`) |
| `~/.codex/state_5.sqlite` | Read only | Codex thread history (opened `SQLITE_OPEN_READONLY`) |
| `~/.codex/sessions/` | Read only | Codex rollout files, for titles and usage |
| `~/Library/Application Support/Bellhop/` | Read and write | `bellhop.sock`, `decide.sock`, `external.sock` (opt-in, off by default), `sessions/` (the spool), `usage/`, `launch/`, `sound-settings.json`, `Sounds/`, `relay-audit.jsonl` |
| `~/Library/Application Support/Bellhop/UpdateRecovery/` | Read and write | One previous signed app and a pending copy during an in-app update. The record binds a copy to its original location and destination build. No preferences, sessions or credentials are backed up. |
| App preferences (`UserDefaults`) | Read and write | Settings such as hover-open and the setup flag |
| Login Keychain, service `dev.bellhop.app.relay` | Read and write | The phone pairing record |
| Login Keychain, service `dev.bellhop.app.smart`, account `anthropic-api-key` | Read and write | The Anthropic API key the user pasted from the clipboard. Not synchronised, `AfterFirstUnlockThisDeviceOnly`. Written by Paste Key and deleted by Remove; choosing Off leaves it. Only its last four characters are kept in `UserDefaults` (`smart.keyHint`), beside `smart.provider`, `smart.model`, `smart.commandPath` and `smart.commandModel` |
| `~/Library/Application Support/Bellhop/smart-titles.json` | Read and write | Smart Titles cache: titles by session id, and the day's request count. Mode 0600, written through a temporary file and `rename`. Never prompts or keys. Entries older than 14 days are dropped on load. Choosing Off clears every smart title and deletes the file |

## 4. Module map

| Path | What it is |
|---|---|
| `Sources/Bellhop/` | The app. `App.swift` (entry point), `IslandController.swift` (panel, state, click routing), `IslandView.swift` (the island), `SessionStore.swift` and `Session.swift` (session model and event folding), `EventServer.swift`, `DecisionServer.swift` and `ExternalEventServer.swift` (the Unix sockets), `ExternalNoticeStore.swift` (external signals store), `Jumper.swift` (jump to terminal), `Setup*.swift` (first-run guide), `Settings*.swift` (settings inside the island), `Relay*.swift`, `Phone*.swift` and `NtfyTransport.swift` (phone relay), `Codex*.swift` (Codex discovery, history, usage, terminals), `Theme.swift` (every colour), `Snapshot.swift` (every rendered state) |
| `Sources/BellhopHook/` | `bellhop-hook`: the hook program (`main.swift`), `Installer.swift`, `CodexInstaller.swift` and `AgyInstaller.swift` (hook install and removal), `CodexRPC.swift` (the app-server client), `Await.swift` (phone approval), `StatusLineTap.swift` (the shared status-line tap) with `ClaudeStatusLine.swift` and `AgyStatusLine.swift` (usage capture), `TaskCommand.swift` (New Task launches) |
| `Sources/BellhopSupport/` | Code shared by the app and the hook: `AgentID.swift` (agent identity and per-agent descriptors), `ChildEnvironment.swift` (the allowlisted environment for child processes), `ProcessTree.swift` (the `sysctl` process table and named-key environment reads), `CodexLocator.swift` (finding the `codex` binary), `BackupNames.swift` (hook installer backup names), `TaskLaunch.swift`, `UsageReading.swift` |
| `Tests/BellhopTests/` | Swift Testing suites and shared fixtures (`Support.swift`, `ApprovalFixtures.swift`, and others) |
| `scripts/` | Build, test, gate, release, install, worktree and demo scripts, and their `test-*.sh` checks |
| `Resources/` | `Info.plist`, `AppIcon.icns`, `Release.entitlements`; `ThirdPartyLicenses/` arrives with the first third-party package |
| `docs/` | `screens/` (committed renders), `remote/` (the phone page and `PROTOCOL.md`, its wire protocol), `releasing.md`, `TODO.md` |
| `.github/workflows/` | `macos-tests.yml`, `lint.yml` and `release.yml` |
| `.agents/skills/` | Repo skills for coding agents; `.claude/skills/` links to them |

`Package.swift` has five targets: the `BellhopSupport` library, the `Bellhop` and `bellhop-hook`
executables (both depend on `BellhopSupport`), `BellhopTests`, and `TestOrphanGuard`, a small C target linked
into the tests only, which ends a test process that has outlived `swift test`.

## 5. Dev and release tooling

Usage is in [CONTRIBUTING.md](CONTRIBUTING.md).

- `scripts/test.sh`: the test gate. Adds the Command Line Tools flags that make Swift Testing run,
  then runs the Swift tests in two `swift test` processes against one build, and the script checks.
  Pass A runs every test except the suites in `scripts/blocking-test-suites.txt`, in parallel; pass B
  runs only those suites, one at a time. A test that waits on a socket, a child process or the main
  queue holds a thread of Swift's cooperative pool, and a few of them at once on a small runner
  starve the pool Swift Testing runs on; separate processes have separate pools.
  `BlockingTestRulesTests` keeps the list true. Each pass has its own test-count
  floor; `BELLHOP_TEST_MIN_TESTS` replaces the two with one on the sum of the counts.
  The stages are in two groups: `mac` (everything but the next three) and `portable` (check-banned,
  ci-workflows and ci-changes, whose subjects behave the same on Linux and which need no Swift). "Static
  checks" runs `portable`, and a run with no argument runs both. `mac` is in turn `unit` (the Swift
  tests) and `scripts` (everything else), one hosted macOS job each. On some PRs the second job adds
  `--skip-runner-tests`, which leaves out test-entry and hang-guard, the two stages that test only the test
  runner, and on a PR that changes only files on the `script_tests` allowlist in `scripts/ci-changes.sh` it
  runs no stage at all.
- `scripts/build-slot.py`: gives `scripts/test.sh` (every mode but `portable`) and `scripts/gate.sh` one
  of two build slots shared by every session on the machine. A run that finds both taken waits and says
  who holds them. `BELLHOP_BUILD_SLOTS=off` skips the wait, and so does GitHub Actions.
- `scripts/hang-guard.sh`: runs a command in its own process group and stops it, naming the unfinished
  tests, when it prints nothing for `BELLHOP_TEST_HANG_SECONDS` (default 300). `scripts/test.sh` runs
  each `swift test` pass, the hook build and every script stage in it.
- `scripts/signal-box.bash`: sourced first by every shell test script but `test-hook.sh` and
  `test-worktree.sh`, which start sandboxes of their own. The one Python test, `test-task-hook.py`, is not
  boxed and signals only the child it forked. On macOS it runs the test under `sandbox-exec` with a profile that refuses any
  signal to a process outside the run, and lets `ps` (setuid) start outside the sandbox.
- `scripts/gate.sh` runs a fresh zero-warning release build, the full tests (the posted count is the
  sum of both Swift passes) and a snapshot render locally. `--post-status` posts `local-gate` on the exact clean HEAD it tested for use when live
  branch protection requires that status.
- `scripts/build.sh`: builds `Bellhop.app` and, with `install`, installs it to `~/Applications`.
- `scripts/release.sh`: builds the universal app, signs, notarizes, staples and zips it. Owner only.
- `.github/workflows/release.yml`: on a `vX.Y.Z` tag, checks that the tag is on `main` and the
  version and build exceed the latest release, then waits for protected environment approval.
  It runs `scripts/release.sh` and signs the update assets. The pinned
  `actions/create-github-app-token` action must then mint an installation token with Contents
  write access to `HMetcalfeW/homebrew-bellhop` before publication. Only the cask update step
  gets that token, after verification of the published appcast. See [CONTRIBUTING.md](CONTRIBUTING.md#releasing-maintainers).
- `scripts/worktree.sh`: creates, lists and cleans one git worktree per work item.

## 6. Dependency policy

- Prefer Apple system frameworks. Bellhop has no third-party Swift packages today and a new one
  needs a reason the system frameworks cannot meet.
- A new package is pinned to an exact version (`exact:`), with the resolved-versions file committed (there is none yet).
- Its license must be compatible with this repo's MIT license, and the license text is recorded
  under `Resources/ThirdPartyLicenses`.
- A new dependency, framework, system tool or external service gets an entry in this file in the
  same PR.
