# Install, update and troubleshoot Bellhop

The [README](../README.md#install) has the quick Homebrew install. This page covers everything else.

> [!NOTE]
> In version 0.2.0, the one Homebrew installs, the **Agent connections** page is called **Hooks**.

To quit Bellhop, right-click an empty part of the island, or its menu bar icon, and choose **Quit
Bellhop**.

- [Troubleshooting](#troubleshooting)
- [Update](#update)
- [Restore the previous version](#restore-the-previous-version)
- [Uninstall](#uninstall)
- [Other ways to install](#other-ways-to-install)
- [Command line](#command-line)

## Troubleshooting

Start with [Nothing showing?](../README.md#nothing-showing) in the README. If that doesn't help:

- **Connect failed.** Check that the file named in the error is valid JSON and that you can read and
  write it. Bellhop doesn't touch a file it can't parse. Fix the file and click **Try Again**. To see the
  full error, run the command yourself. If you installed from source or a ZIP, start the path with
  `~/Applications` instead:

  ```sh
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook install        # Claude Code
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook codex-install  # Codex
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook agy-install    # Antigravity CLI
  ```

- **Another Antigravity hook is named `bellhop`.** Bellhop won't replace a hook it didn't create. Find out
  what added it in `~/.gemini/config/hooks.json`. If you can rename it, do that, close and
  reopen the island, and click **Connect**.
- **Codex isn't found.** Bellhop looks in `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`,
  `~/.npm-global/bin`, `~/.bun/bin` and the VS Code and Cursor extension folders. If yours is somewhere
  else, [install one it can use](../README.md#nothing-showing).
- **Subagents don't show after an update.** Click **Repair** in **Settings → Agent connections**, then
  restart your sessions.
- **You declined a macOS permission.** Turn it on in **System Settings → Privacy & Security**, under
  **Automation**, **Files & Folders** or **Media & Apple Music**.
- **macOS asks for Automation permission again.** This can happen after you replace an app that had a
  local signature, or rebuild from source.
- **Bellhop 0.1.0** has no Connect button. Click **Install** in the empty island and start a new session.

## Update

For version 0.2.0 or earlier, quit Bellhop, run this and open it again:

```sh
brew update
brew upgrade --cask hmetcalfew/bellhop/bellhop
```

If you installed from a ZIP, [replace your copy with the new release](#from-a-release). If you built from
source, pull the latest changes and run `scripts/build.sh install` again. Copies you build yourself don't
check for updates.

From version 0.3.0, which isn't out yet, Homebrew and ZIP copies will check GitHub for updates once a
day. When there is one, a download icon appears in the notch or menu bar. Click **Update & Restart** in
the island or in **Settings → About**. Your agents keep running while Bellhop restarts. You can also:

- turn off daily checks with **Check Automatically**;
- look for an update yourself with **Check for Updates**. If one is already waiting, quit and reopen
  Bellhop to look for a newer one.

Updates keep your settings and connections. If an agent shows **Repair** afterwards, click it and restart
your sessions.

## Restore the previous version

After an in-app update, **Settings → About → Restore Bellhop** goes back to the version you had before.
Check the version it shows, then click **Restore & Restart**.

Your settings and sessions stay. An older version may lack security fixes or ignore newer settings.
Bellhop keeps one earlier copy, and only when it could save and check it, so the option isn't always there.
The app and the copy have to be on the same local disk.

If the option is missing or Bellhop won't open:

1. Quit Bellhop.
2. Download the version you want from [GitHub Releases](https://github.com/HMetcalfeW/bellhop/releases),
   with its `.sha256` file. Version 0.1.0 doesn't have one.
3. Check that the ZIP's SHA-256 checksum matches that file. Don't turn off Gatekeeper to open it.
4. [Replace the app](#from-a-release) in the same folder, open it and check
   **Settings → Agent connections**.

## Uninstall

1. If you use Smart Titles with an API key, click **Remove Key** in **Settings → Smart Titles**. If you
   set up phone alerts, click **Disconnect** in **Settings → Phone**. Uninstalling doesn't remove these
   from your Keychain.
2. Turn off **Open at Login** in **Settings → General**.
3. Turn off each agent in **Settings → Agent connections**. This removes Bellhop's hooks.
4. Quit Bellhop and remove the app, as below.

**Homebrew.** To keep your settings and saved data, run:

```sh
brew uninstall --cask hmetcalfew/bellhop/bellhop
```

To move them to the Trash as well, run this instead, then empty the Trash:

```sh
brew uninstall --zap --cask hmetcalfew/bellhop/bellhop
```

**Source or ZIP.** Remove the usage status lines, then move `Bellhop.app` to the Trash:

```sh
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook uninstall-all
```

To delete your settings and saved data too, or if you already uninstalled and kept them:

1. Move these folders to the Trash. Some may not exist.
   - `~/Library/Application Support/Bellhop`
   - `~/Library/Caches/dev.bellhop.app`
   - `~/Library/HTTPStorages/dev.bellhop.app`
2. Run `defaults delete dev.bellhop.app`.
3. Empty the Trash.

The first folder holds your alert sounds and Bellhop's saved session events. The events can include your
prompts, commands, file edits, error messages and the agent's last message.

However you uninstall, Bellhop's newest three backups of each agent's settings file stay. They are next
to the original, with `.bellhop-backup-` in the name. If you changed anything in **Agent settings**, a copy
ending in `.bellhop-original` stays too. Delete them yourself if you don't want them.

## Other ways to install

### Homebrew, in another folder

Homebrew puts Bellhop in `/Applications`. If you already have a copy from source or a ZIP, install to the
same place, because the hooks contain the app's full path. Quit Bellhop, move the old app aside, then:

```sh
brew install --cask --appdir="$HOME/Applications" hmetcalfew/bellhop/bellhop
```

If the app has to move, turn off your agents in the old copy first. Then open the new one, connect them
again and restart your sessions.

To see what Homebrew will install first:

```sh
brew trust --cask hmetcalfew/bellhop/bellhop
brew info --cask hmetcalfew/bellhop/bellhop
```

Homebrew 6 and later asks you to trust software from outside its own catalogue. Installing with the full
name does that for Bellhop.

### From a release

Download the ZIP from [GitHub Releases](https://github.com/HMetcalfeW/bellhop/releases) and unzip it. Quit
Bellhop, then move `Bellhop.app` to where your current copy is, or to `~/Applications` for a new install.
Open it and check **Settings → Agent connections**.

### From source

If you have the Homebrew version, [uninstall it](#uninstall) first. Otherwise you'd have two copies, and
uninstalling the Homebrew one later would also remove the hooks of the one you built.

You need the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/HMetcalfeW/bellhop.git
cd bellhop
scripts/build.sh install
```

This builds Bellhop, copies it to `~/Applications` and opens it. Click **Connect** beside your agents, as
in the README.

macOS may ask for Automation permission again each time you rebuild. A one-time
[local signing identity](../CONTRIBUTING.md#stable-code-signing) prevents that.

To work on Bellhop itself, read [CONTRIBUTING.md](../CONTRIBUTING.md).

## Command line

The **Connect** buttons run `bellhop-hook`, a program inside the app. You can run it yourself.

| Installed with | Path                                                          |
|----------------|---------------------------------------------------------------|
| Homebrew       | `/Applications/Bellhop.app/Contents/MacOS/bellhop-hook`       |
| Source or ZIP  | `~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook`      |

| Agent           | Connect         | Check          | Disconnect        | File it changes               |
|-----------------|-----------------|----------------|-------------------|-------------------------------|
| Claude Code     | `install`       | `status`       | `uninstall`       | `~/.claude/settings.json`     |
| Codex           | `codex-install` | `codex-status` | `codex-uninstall` | `~/.codex/hooks.json`         |
| Antigravity CLI | `agy-install`   | `agy-status`   | `agy-uninstall`   | `~/.gemini/config/hooks.json` |

`agy-uninstall` deletes `hooks.json` if nothing else is in it.

`uninstall-all` disconnects every agent. It leaves a file that isn't valid JSON alone, and reports an
error only if that file mentions `bellhop-hook`.

Restart your agent sessions after connecting. `CODEX_HOME` overrides `~/.codex`. If `bellhop-hook` can't
find Codex, set `BELLHOP_CODEX=/path/to/codex` for that command. It has no effect on the app when you
open it from Finder, Spotlight or the Dock.

### Exit codes

| Code | `status`                  | `codex-status`                   | `agy-status`                      |
|------|---------------------------|----------------------------------|-----------------------------------|
| 0    | All 13 events installed   | Installed and trusted            | Installed                         |
| 1    | Some or all are missing, or the file can't be read | Not installed, or only partly    | Not installed                     |
| 2    |                           | Installed, not trusted           | Installed but changed; repair it  |
| 3    |                           | Restart Codex                    |                                   |
| 4    |                           | Codex couldn't be asked          |                                   |
| 5    |                           | The file can't be read           | The file can't be read or changed |

`agy-install` also exits 6 when another hook is already named `bellhop`.
