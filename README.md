<p align="center">
  <img src="docs/bellhop.png" width="128" alt="Gopher bellhop ringing a service bell">
</p>
<h1 align="center">Bellhop</h1>

<p align="center">
  <strong>See what Claude Code, Codex and Antigravity CLI are doing, from your MacBook&nbsp;notch.</strong><br>
  When a session needs an answer, the notch tells you. Click it to go to the right terminal or editor.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#what-it-does">What it does</a> ·
  <a href="#nothing-showing">Nothing showing?</a> ·
  <a href="docs/guide.md">User guide</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

<p align="center">
  <a href="docs/screens/18-appearance-dune-sessions.png"><img src="docs/screens/18-appearance-dune-sessions.png" width="680" alt="The open island with five sessions. One Claude Code session is asking a question, two are waiting for a prompt, one is new and one is working with two helper agents."></a><br>
  <em>Five sessions in the Dune palette. The default background is black.</em>
</p>

## Install

You need macOS 14 or later.

1. Install Bellhop with Homebrew, then open it:

   ```sh
   brew install --cask hmetcalfew/bellhop/bellhop
   open -a Bellhop
   ```

   Bellhop has no Dock icon and no window. It lives in the notch. On a Mac without a notch, look for
   its icon in the menu bar.

2. Bellhop's panel, called the island, opens the first time you run it. Click **Connect** beside each
   agent you use. If it stays closed, click the notch or the menu bar icon.

3. Start a new `claude` or `agy` session. For Codex, reload the VS Code window
   (*Developer: Reload Window*) or quit and reopen the terminal session.

The guide says **Waiting for the first event…** until a session reports in, and then your sessions
appear. Connecting your first agent here also turns on **Open at Login**. You can turn it off in
**Settings → General**.

![Setup guide with a Connect button for Claude Code, Codex and Antigravity CLI](docs/screens/5-setup-not-connected.png)

> [!NOTE]
> Homebrew installs version 0.2.0. This page describes `main`, which has features 0.2.0 doesn't, such as
> Antigravity CLI, Allow and Deny in the notch, pull request check results and the usage page. To use
> them now, [build from source](docs/install.md#from-source). In 0.2.0, the **Agent connections** page is
> called **Hooks**, and the closed notch shows coloured dots and one number.

## What it does

- [Shows every session](docs/guide.md#sessions): the closed notch counts your sessions and the ones
  waiting for you. Open it to see what each one is doing.
- [Alerts you](docs/guide.md#sounds): the island drops down and plays a sound when a session needs
  you, finishes or fails. You choose the sound for each agent.
- [Takes you there](docs/guide.md#jump-to-a-session): click a session to go to its Terminal or iTerm2
  tab, its tmux or WezTerm pane, or its editor window.
- [Answers permission requests](docs/guide.md#allow-and-deny-in-the-notch): allow or deny from the
  notch. This is off until you turn it on.
- [Starts tasks](docs/guide.md#start-a-task): pick a folder, write a prompt and launch Claude or Codex.
- [Reaches your phone](docs/guide.md#phone-alerts): get alerts when you're away, through ntfy, a free
  notification app.
- [Follows pull requests](docs/guide.md#pull-requests): see each session's pull request and whether
  its checks passed.
- [Tracks usage](docs/guide.md#usage-and-costs): see how much of each agent's allowance is left, and
  how much of your Mac each agent is using.

| Shortcut                    | What it does                                  |
|-----------------------------|-----------------------------------------------|
| Control-Option-B            | Open or close the island from anywhere        |
| Control-Option-J            | Go to the next session waiting for you        |
| ↑ and ↓, then Return        | Choose a session and go to it                 |
| Command-F, with island open | Find a session                                |

The [user guide](docs/guide.md) covers the rest.

## Nothing showing?

- **Start a new session.** Connect adds small commands, called hooks, that tell Bellhop what an agent is
  doing. Agents load them when a session starts, so restart any session that was already open.
- **Restart Codex.** Reload the VS Code window (*Developer: Reload Window*) or quit and reopen the
  terminal session.
- **Check the connection.** Click the gear, then **Agent connections**. If an agent shows **Repair**
  or **Update**, click it and restart your sessions.
- **Check where the agent runs.** Bellhop only sees sessions on this Mac. Sessions over SSH, in a
  dev container or in a cloud environment don't appear.
- **Bellhop can't find Codex.** Codex has to trust Bellhop's hooks before it runs them, so Bellhop needs
  to find it. It can't use a Codex installed with nvm, fnm, volta, mise or asdf. Install one with Homebrew
  as well, then click **Try Again** or **Repair** and restart Codex:

  ```sh
  brew install --cask codex
  ```

- **You moved the app.** In **Agent connections**, turn the agent off and on again.

For failed connections and error messages, see [Troubleshooting](docs/install.md#troubleshooting). If you
run `bellhop-hook` yourself, you can point it at Codex with `BELLHOP_CODEX=/path/to/codex`.

## What Bellhop touches on your Mac

### What Connect changes

Connect saves a backup of the agent's settings file, then adds Bellhop's hooks to it. Your other
settings and hooks stay as they are.

| Agent           | File                          | What is added                                                 |
|-----------------|-------------------------------|---------------------------------------------------------------|
| Claude Code     | `~/.claude/settings.json`     | One entry for each of 13 hook events                          |
| Codex           | `~/.codex/hooks.json`         | The same kind of entries, which Codex is then asked to trust  |
| Antigravity CLI | `~/.gemini/config/hooks.json` | One hook named `bellhop`                                      |

Codex records its trust in `~/.codex/config.toml`, which is also backed up first. Backups sit beside
the original, with `.bellhop-backup-<time>` added to the name. Bellhop keeps the newest three.

To undo it, turn the agent off in **Settings → Agent connections**.

### Permissions macOS may ask for

Bellhop needs no permission to show your sessions. macOS asks the first time you use a feature that
needs one:

- **Automation**, to control Terminal or iTerm2 when you jump to a session or start a task.
- **Files and folders**, when a session runs in Documents, Desktop, Downloads or an external or network
  volume. Bellhop reads the project's `.git/HEAD` to show its branch. If you decline, the row has no
  branch or pull request.
- **Media & Apple Music**, when you open the Apple Music tab to choose a sound.

### What leaves your Mac

Your prompts, commands and code stay on this Mac by default. Bellhop goes online for these features:

| Feature                               | What it contacts                           | On by default                 |
|---------------------------------------|--------------------------------------------|-------------------------------|
| Pull request numbers and checks       | GitHub, through your own `gh` login        | Yes, if Bellhop finds `gh`    |
| Update checks                         | GitHub Releases                            | Yes, from 0.3.0. Not in copies you build |
| Phone alerts                          | ntfy.sh                                    | No                            |
| Smart Titles with the Claude API      | Anthropic, with your own API key           | No                            |
| Codex status, settings and model list | Your installed Codex, which may contact OpenAI | Once you connect Codex, or choose it in New Task or Agent settings |
| Refresh usage while idle              | Each provider, through its own CLI         | No                            |
| Song search for alert sounds          | Apple                                      | Only when you search or pick a song |

Smart Titles sends short excerpts of your prompts and the agent's last message. If you set it to run your
own command, that command gets the same excerpts.
[What each source receives](docs/smart-titles.md) lists them.

## Update or uninstall

To update, quit Bellhop, run these commands and open it again. To quit, right-click an empty part of the
island and choose **Quit Bellhop**.

```sh
brew update
brew upgrade --cask hmetcalfew/bellhop/bellhop
```

To uninstall, follow [these steps](docs/install.md#uninstall). They turn off your agents and **Open at
Login** first, and let you keep or delete your settings and saved session events.

The [install guide](docs/install.md) covers ZIP and source installs, going back to an earlier version
and the command line.

## How it works

```
claude ──hook──▶ bellhop-hook ──unix socket──▶ Bellhop.app ──▶ notch
```

Your agents run a small program, `bellhop-hook`, each time something happens in a session. It passes the
event to Bellhop on the same Mac and exits. It also saves the latest event for each session in
`~/Library/Application Support/Bellhop/sessions`, so your sessions are there when you open Bellhop. A
saved event can include your prompt, a command or file edit, an error message and the agent's last
message. Normal tool output isn't saved, except for links to pull requests the session opened.

[ARCHITECTURE.md](ARCHITECTURE.md) has the details.

## Contributing

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to
build and test Bellhop. Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md), and
[MAINTAINERS.md](MAINTAINERS.md) lists who looks after the project.

Report security problems privately, as [SECURITY.md](SECURITY.md) describes, and not in a public issue.

## License

MIT. See [LICENSE](LICENSE). Bellhop uses Sparkle for updates; see
[Sparkle's license and notices](Resources/ThirdPartyLicenses/Sparkle.txt).
