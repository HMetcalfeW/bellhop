<p align="center">
  <img src="docs/bellhop.png" width="128" alt="Gopher bellhop ringing a service bell">
</p>
<h1 align="center">Bellhop</h1>

<p align="center">
  <strong>Follow Claude Code, Codex and Antigravity CLI from your MacBook&nbsp;notch.</strong><br>
  See which session needs an answer, then click it to jump to its terminal or editor.
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#features">Features</a> ·
  <a href="#appearance">Appearance</a> ·
  <a href="#keyboard">Keyboard</a> ·
  <a href="#how-it-works">How it works</a>
</p>

<p align="center">
  <a href="docs/screens/18-appearance-dune-sessions.png"><img src="docs/screens/18-appearance-dune-sessions.png" width="680" alt="Five sessions in the Dune palette, with a Claude Code question at the top and two subagents working below"></a><br>
  <em>Dune with a Silk finish and Light at 80%.</em><br>
  Appearance arrived after v0.2.0. <a href="#from-source">Build from <code>main</code></a> to try it.
</p>

## Quick start

Requires macOS 14 or later.

1. Install with Homebrew:

   ```sh
   brew install --cask hmetcalfew/bellhop/bellhop
   ```

   Use the full name as shown: Homebrew 6 and later refuses casks from a tap you have not trusted,
   and the install command trusts this one. To look first, run
   `brew trust --cask hmetcalfew/bellhop/bellhop` before `brew info --cask hmetcalfew/bellhop/bellhop`.

   Homebrew installs the app and does not start it. The next step is below.

2. Open Bellhop:

   ```sh
   open -a Bellhop
   ```

   Bellhop has no Dock icon and no window. It lives in the notch at the top of the screen (a small
   pill at the top of the main display on a Mac without one). The first time it runs, the island
   opens by itself if Bellhop finds no connected agents (it stays closed if Antigravity’s hook status
   cannot be read). The setup guide helps you connect Claude Code, Codex and Antigravity CLI.

3. Click **Connect** beside each agent you use.

4. Start a new `claude` or `agy` session in a terminal. For Codex, restart Codex (reload the VS Code
   window, or quit and reopen the terminal session). The session appears in the island. See
   [Antigravity CLI](#antigravity-cli) for the events it reports.

The setup guide shows **Waiting for the first event…** until Bellhop receives a live event.
**Settings → Agent connections** asks you to start or restart the agent to send its first event,
then shows **Receiving events**. Codex also has to trust the installed hooks. If the guide finds a
problem, follow the action or **Troubleshooting** link it shows.

Bellhop switches **Open at Login** on when your first connection through the guide is confirmed
while the guide is still visible. Turn it off under the agents or in **Settings → General** and it stays off.

![setup](docs/screens/5-setup-not-connected.png)

Sessions that were already open when you connected do not show until you restart them: Claude Code
and Codex read their hooks when a session starts.

To open the island later, click the notch, hover it, or press Control-Option-B. Opening Bellhop again
(`open -a Bellhop`, Spotlight or Finder) while it is running opens the island too, so you can always
tell it is there.

Bellhop works on Macs without a notch: a small pill at the top of the main display takes the notch's place.

Version 0.1.0 has no Connect button: its empty island shows `hooks: not installed · Install`
instead. Click **Install**, then start a new session.

### What Connect changes

Connect adds Bellhop's hooks to the agent's own settings file, after saving a backup, and changes
nothing else.

- **Claude Code**: one entry for each of 13 hook events in `~/.claude/settings.json`. The backup
  is `settings.json.bellhop-backup-<time>`, beside the file. Every other setting and hook is left
  alone.
- **Codex**: the same kind of entries in `~/.codex/hooks.json` (`CODEX_HOME` overrides `~/.codex`).
  Bellhop then asks Codex to trust them, because Codex never runs a hook it has not reviewed. Codex
  records that trust in its `config.toml`, which is backed up first. Bellhop never edits
  `config.toml` by hand.
- **Antigravity CLI**: one named hook, `"bellhop"`, in `~/.gemini/config/hooks.json`, covering
  session start, each prompt, tool results and the end of a turn. The backup is
  `hooks.json.bellhop-backup-<time>`, beside the file. Bellhop does not register `PreToolUse`, so it
  can never answer for agy's own approval prompt, and it never touches a project's
  `.agents/hooks.json`. If a hook named `bellhop` already exists and is not Bellhop's, Bellhop
  leaves it alone and says so.

Each entry runs `bellhop-hook`, a small program inside the app, which passes the event to Bellhop
on this Mac ([How it works](#how-it-works)). To undo it, switch the agent off in
**Settings → Agent connections** and confirm. The setup guide’s **Connect** button and the
switch in **Agent connections** install the same hooks.

## Nothing showing?

- **Start a new session.** Quit and restart any `claude` or `agy` session that was open before
  you connected.
- **Restart Codex.** Reload the VS Code window (*Developer: Reload Window*), or quit and reopen the
  terminal session. Bellhop says "Restart Codex" for as long as an old Codex process is running.
- **Check the connection.** Click the gear, then **Agent connections**. The line under each
  agent shows its status. Use **Repair** or **Update** if offered, then follow the restart instructions.
- **Connect failed.** Check that the file named in the error is readable, writable and valid JSON.
  Bellhop leaves invalid JSON untouched. Fix the file and click **Try Again**. To see the full error,
  run the command yourself (see [Command line](#command-line) for the path):

  ```sh
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook install        # Claude Code
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook codex-install  # Codex
  /Applications/Bellhop.app/Contents/MacOS/bellhop-hook agy-install    # Antigravity CLI
  ```

- **Antigravity CLI says another hook is named `bellhop`.** Identify the owner of the existing hook
  in `~/.gemini/config/hooks.json`. Rename the hook only with its owner's agreement, then reopen the
  island and click **Connect**. If you no longer see the guide, turn Antigravity CLI back on in
  **Settings → Agent connections**.
- **The agent runs somewhere else.** Bellhop shows sessions that run on this Mac, because the hooks
  run where the agent runs. Sessions over SSH, in a dev container or in a cloud environment never
  appear. For the Claude Code or Codex extension in VS Code or Cursor, reload the window
  (*Developer: Reload Window*) after you connect.
- **Codex says it could not be asked to trust the hooks.** Bellhop looks for `codex` in
  `/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `~/.npm-global/bin`, `~/.bun/bin` and the
  VS Code and Cursor extension folders. A Codex installed under nvm, fnm, volta, mise or asdf is in
  none of them, so the hooks are written but untrusted and Codex never runs them. Link it into one
  of those folders, then click **Try Again** and restart Codex:

  ```sh
  mkdir -p ~/.local/bin && ln -s "$(command -v codex)" ~/.local/bin/codex
  ```

- **You moved the app.** The hooks hold the app's full path. Switch the agent off and on again in
  **Settings → Agent connections** (or click **Repair**) after moving `Bellhop.app`.
- **Subagents do not show after an update.** Choose **Repair** in **Settings → Agent connections**
  or run `bellhop-hook install`, then restart running sessions.

### Permissions macOS may ask for

Bellhop needs no permission to show your sessions. Each prompt below appears the first time you
use the feature that needs it.

- **Automation**, when Bellhop first controls Terminal or iTerm2. This can happen when you bring
  a session's tab forward, launch a task, or open **Terminal style** in New Task while Terminal is
  running. If you decline, Bellhop tells you where to allow access. A session's error message
  includes a button that opens the Automation pane.
- **Media & Apple Music**, the first time you open the Apple Music tab when choosing a sound. If
  you decline, the tab explains and links to *Privacy & Security > Media & Apple Music*.
- **Files in your Documents, Desktop or Downloads folder, or on a network or external volume.**
  Bellhop reads each live session's `.git/HEAD` (and `commondir` for a worktree) to show its branch.
  macOS may ask whether Bellhop can access that folder the first time a session in it appears. If you
  decline, the row shows no branch, worktree or pull request.
- **Open at Login** is switched on when the visible guide confirms your first connection. Turn it off
  in the guide or in **Settings → General**. macOS lists Bellhop under Login Items. If macOS holds the
  request for approval, the guide's row says where to allow it.
- The hot key needs no Accessibility permission.

## Features

Press **Control-Option-B** to open the island.

- Click the agent count under a session to see its [subagent tree](docs/screens/15-codex-agents-expanded.png).
- Click **Questions** under **Needs you** to [read open questions](#read-open-questions).
- Press **Command-F** to [find a session](#find-a-session) by branch or pull request.
- Click **+** to open [New task](#start-a-task) and launch Claude or Codex in a folder you choose.

### Appearance

Open **Settings → Appearance** and choose **Expanded** or **Peek** to preview the island on sample
sessions. Both previews update as you change the palette, finish or light.
[Classic](docs/screens/18-appearance-classic.png), the default, uses a black background and the
full set of [status colours](#sessions-and-states). [Focus](docs/screens/18-appearance-focus.png)
keeps the black background and turns routine status dots grey.

<p align="center">
  <a href="docs/screens/18-appearance-glacier-sessions.png"><img src="docs/screens/18-appearance-glacier-sessions.png" width="48%" alt="Session list in Glacier, a blue and violet gradient"></a>
  <a href="docs/screens/18-appearance-ember-sessions.png"><img src="docs/screens/18-appearance-ember-sessions.png" width="48%" alt="Session list in Ember, a warm pink and purple gradient"></a><br>
  <em>The same five sessions in Glacier and Ember.</em>
</p>

For a gradient, choose **Glacier**, **Iris**, **Ember**, **Jade**, **Pearl** or **Dune**.
Choose **Custom** to edit and save your own gradient. Pick a **Silk**,
[Mist](docs/screens/18-appearance-mist-peek.png) or [Rim](docs/screens/18-appearance-rim-no-notch.png)
finish and adjust **Light** from 10% to 100% in steps of 5%. **Reset** returns to Classic.
Rim sends a palette reflection around the open island and Peek, including both Appearance samples.
In the collapsed notch, the reflection travels between the visible wings. The rim stays still with
Reduce Motion or Counts Only.

<p align="center">
  <a href="docs/screens/18-appearance-page-dune.png"><img src="docs/screens/18-appearance-page-dune.png" width="520" alt="Appearance settings with Dune selected, a sample session preview, finish choices and the Light slider at 80%"></a>
</p>

The camera area stays black. With macOS [Increase Contrast](docs/screens/18-appearance-page-contrast.png)
on, the whole island turns black and the text and peek countdown brighten. Bellhop keeps your
palette for when you turn it off.

### Sessions and states

Each session has a status dot. The count beside the notch uses the same colours.

| State     | Classic | Focus and gradients | Meaning                                           |
|-----------|---------|---------------------|---------------------------------------------------|
| needs you | amber   | amber               | a question, permission request or plan to approve |
| your turn | green   | grey                | the agent finished and awaits your next prompt    |
| working   | blue    | grey                | thinking, running tools or waiting on subagents   |
| error     | red     | red                 | the turn failed                                   |
| ready     | grey    | grey                | the session is waiting for its first prompt       |

![Collapsed island with session dots on the left and a count on the right](docs/screens/1-collapsed.png)

- **Collapsed.** Up to four session dots appear on the left, most urgent first. The right side
  counts **needs you** and **error** together. Its dot pulses amber if any session needs you,
  red for errors alone. Otherwise the count shows **your turn**, then **working** if no turn
  is waiting. The session indicators hide when every session is ready or finished more than
  15 minutes ago. A separate [grey ring](docs/screens/16-collapsed-notice-sessions.png) marks a notice.
- **Peek.** The island drops down for six seconds when a session needs you or hits an error,
  and for three seconds when it finishes. It shows the session that triggered the peek.
  A thin line counts down the time left. Hover to keep it open. Choose an alert for each event
  in [Sounds](#sounds).
- **Expanded.** Click the notch, hover over it, or press the hot key. The header counts sessions
  and running subagents ("5 sessions · 3 agents"). An unanswered question can lead the
  **Needs you** section. Other session rows show a title, project or agent, short activity or
  result, state and update age. Use the disclosure beside a row for context such as the branch
  and [pull request](#pull-requests), question choices, shell activity or a live Claude estimate
  when enabled. Click the agent count below a session to see its subagents, or click the session
  title to jump to its terminal. **Recent** lists past sessions, newest first. Bellhop resumes
  sessions in Terminal, including threads that started in VS Code. If the IDE still has a thread
  open, Terminal starts a second client. Bellhop focuses threads Terminal already holds and reports
  when the `codex` binary is missing. **Show more** reveals the rest of the cached history.

![peek](docs/screens/2-peek-question.png)

Bellhop uses the icons and colours of the apps and editor extensions installed on your Mac.
When it can’t find an icon, it shows an asterisk for Claude, `</>` for Codex, an atom for
Antigravity or a terminal for other agents. Rows keep their order while the pointer is over the
island. With *Reduce Motion* on, the collapsed dot holds still and the peek countdown still runs.

### Settings

Click the gear in the open island to see the [settings menu](docs/screens/18-appearance-settings.png).

- [**Appearance**](#appearance) shows your current palette and opens the preview and controls.
- **Sounds** shows the current volume or mute state and opens the sound grid below.
- **Phone** sets up ntfy alerts and controls delivery for each agent.
- **Agent settings** shows and changes how [Claude Code and Codex are set up](#agent-settings).
- **Agent connections** installs, repairs and removes the hooks for Claude Code, Codex and
  Antigravity CLI. Turning a switch off asks for confirmation. **Allow and Deny in Bellhop**
  has switches for Claude Code and Codex. See [Allow and Deny in the notch](#allow-and-deny-in-the-notch).
- **Smart Titles** is off by default. **Claude API** (with your own API key) and **Custom Command**
  (a program you choose) can name untitled Codex sessions and write one-line summaries of eligible
  finished turns. **On-Device** writes Codex titles only. It needs macOS 26 or later and a ready
  Apple Intelligence model, and runs entirely on this Mac. Open **Data & Privacy** to see what
  each source receives. [Smart Titles setup and limits](docs/smart-titles.md)
- **General** has Open at Login, Open on hover, Keep history open (the history list starts open
  each time the island opens) and Show pull requests (uses GitHub CLI), which is on when `gh` is
  installed and stops every `gh` call when you turn it off. [Show external signals](#doorman-signals)
  is off by default.
- **Usage & Costs** shows how many agents have usage enabled and whether estimates are on.
  Open it to manage provider usage and estimates.
- **About** shows the version, GitHub link, license and Quit Bellhop. Choose
  [**Feedback or Report an Issue**](#feedback-and-issues) to suggest a change or report a bug.
  Release builds also show [update and restore controls](#updating). The menu shows when an
  update is available.

A back arrow, Esc or Left goes up one level; from the menu itself it returns to the sessions.

Right-click (or Control-click) the island for **Agent connections…**, **Play Sounds**,
**Open on Hover**, **Open at Login** and **Quit Bellhop**.

### Share counts only

For a presentation or screen share, right-click the island and choose **Share Counts Only**.
If none of your active displays has a notch, right-click Bellhop’s menu bar icon for the same option.
With the island open and focused, you can also press
**Command-Shift-P**. Bellhop shows the number of pending sessions and hides work details,
including questions, approval requests and signals. This setting applies to Bellhop’s own display
and stays on when you quit or relaunch it.

To bring back details, open the counts-only island and click **Restore Details**, or choose it
from the context menu. The island closes. Press **Control-Option-B** or click the notch to reopen
it. If none of your active displays has a notch, click Bellhop’s menu bar icon to reopen it.

### Agent settings

Open **Settings → Agent settings** to see how Claude Code and Codex are set up. The page shows
their default model and effort, when the context is compacted, subagent defaults, permissions,
plugins and more. Each value says where
it comes from: your own file, a project or managed settings. Pick a folder to see what its
project settings change.

Codex's settings are read from Codex itself. Claude Code's are read from `~/.claude/settings.json`
and the folder's `.claude` files; Bellhop can't see managed settings, your shell's environment or
a `--settings` flag, and any of them can override what is shown.

Settings are grouped into topics such as Permissions and Model & effort, and each topic page says
in a sentence what each of its settings does. A setting's own page shows where its value comes from
and, when Bellhop can change it, the choices. Bellhop asks first, keeps the file as it was before
its first change and a backup of the last three, and writes only that one setting: through Codex's
own configuration service for `config.toml`, and as a one-key edit of `settings.json` that leaves
the rest of the file exactly as it was. If the file changed while the page was open, nothing is
written. When a change takes effect depends on the setting, and its page or the question says so,
including when the agent doesn't specify.

![restart to apply](docs/screens/settings-agents-restart.png)

Open sessions keep the settings they started with. After a change, the page lists that agent's
open sessions that started before it, under **Restart to apply**. Each idle one has a **Restart**
button: click it, confirm, and Bellhop stops that session's process with one ordinary termination
request, waits for it to exit, and resumes the session in a new Terminal window. Only a click or an
accessibility press does this, never a key, one session at a time, and only for a session that is
idle. A session that is working, waiting for you or running subagents or background commands shows
why and waits; one that runs in an editor (the VS Code extension) is not restarted, so restart it
there. Anything you typed but did not send is lost. A process that does not exit is left alone
and the row says so. Codex Restart is available only while Bellhop can prove which thread the
terminal is on, which it reads from the thread's open session file; when it cannot, the row says
so and nothing is stopped (that may be often). Claude Code Restart needs its recorded process and
terminal. If Terminal does not answer within 30 seconds the row stops waiting and offers
**Resume Again**; a Terminal that opens the session late and a click on Resume Again can leave two windows. Bellhop can't see a `--model` flag, your shell's environment or managed
settings, so the list says a session *may* still use the old setting. After a change, the setting's
page also says how many open sessions may still use the old one.

### Phone alerts

Install ntfy on your iPhone or Android phone and allow notifications for it. On the Mac, open
**Settings → Phone → Set up phone alerts**. [ntfy setup for iPhone and Android](https://docs.ntfy.sh/subscribe/phone/)

- **Pair with the browser.** Scan the Mac’s QR code with your phone camera to open Bellhop’s
  pairing page. Check that both devices display the same six digits before confirming on the
  Mac and choosing **They match** on the phone. Then subscribe in ntfy. On Android the page’s
  **Subscribe in ntfy** link can open the app directly. On iPhone, or if the link does not open
  ntfy, use **Copy topic** on the phone and add the server and topic in the ntfy app.
- **Set up by hand.** This works without the Bellhop pairing page. Choose **Set up by hand** on
  the Mac and add the displayed server and topic in the ntfy app using **Add subscription** or
  the **+** button. The Mac also shows an ntfy subscription QR for Android when the server
  supports that link format. Choose **Enable alerts** after subscribing. The default server
  is `https://ntfy.sh`.

Bellhop sends a test alert when you confirm setup. Choose **Send test alert** to try again
after subscribing and check your phone. If Bellhop asks you to reload Phone settings after
setup, reload and send the test manually. **Test sent to ntfy** means the server accepted
the test. If you don’t see it on the phone, check the server and topic under
**Subscription details**, then check ntfy’s notification permissions. The automated tests
use a fake transport and the snapshots render sample data.

Phone alerts are opt-in. By default, Claude Code and Codex send alerts when a session needs you,
finishes or hits an error. Antigravity CLI’s alerts start off; turn them on under
**Alert me when**. They cover finishing and errors, because Antigravity doesn’t report when it
waits for you. **External signals** is off by default; when you switch it on,
newly alerted local PR signals also send a fixed `Local PR signal · …` status line (up to 30
per 24 hours within the topic’s 200-publish daily cap, in bursts of up to four with a
60-second refill; reconciled snapshots, repeated event IDs and `info` notices send nothing).
**Only when I’m away** sends after three minutes idle or as soon
as the Mac locks or its display sleeps. Use the minus and plus buttons to change the idle
threshold. **Pause phone alerts** also pauses tests and keeps your selections. **Disconnect**
removes the pairing from the Mac. To remove the old subscription from your phone, unsubscribe
in the ntfy app.

Bellhop’s default lock-screen text contains the agent and the kind of event. External signal
alerts send only the fixed `Local PR signal · …` status line: never notice titles, details,
repository names, pull-request links or worktree paths, and any process running under your
Mac user account can post a local signal when external signals are enabled. The ntfy
server can see the topic, alert text and delivery metadata. Bellhop keeps prompts, commands,
paths and session IDs on the Mac. An anonymous ntfy topic is accessible to anyone who knows
its name, so keep the topic and QR codes private. Phone alerts work independently of sound
settings.

### Allow and Deny in the notch

Off by default, and never on until you turn it on. For an agent whose switch is on, its
permission requests show in the island with the whole request, and you answer them there instead
of in the terminal. Claude Code and Codex only; shell commands are included (they are never sent to
the phone, but you are at the Mac).

**Turn it on.** Open **Settings → Agent connections**. The group **Allow and Deny in Bellhop** has a switch
for each agent, and it needs that agent's hooks to be on first. Click the switch, then **Turn On**
in the question that opens (**Cancel** or a second click closes it and changes nothing). Only a click
or a VoiceOver press confirms **Turn On**; Return and Space on the switch open and close the question
and never turn it on. Turning an agent's hooks off turns its switch off too, so putting the hooks back
asks again. A switch that is on can
always be turned off, even while the agent's hooks are missing or still being checked. Bellhop
adds one extra hook to that agent's settings. It applies to sessions started from now on, so
restart the ones already open. Turning it off takes effect at once. The hook is removed a
moment later (after the status check, if that is still running), unless phone approval for that
agent still needs it.

**Review.** Choose **Review in Bellhop** on a Permission notification to open that exact request in
place. Opening it leaves the request waiting. Choose **All Sessions** to return to the list without
answering.

**Answer.** The request shows its tool, folder and the whole command or change in small
monospaced type (10.5 pt, about 70 characters a row), up to 24 rows; a character that would
draw blank, wide, right to left or outside the box shows as a small chip with its code. The
buttons become available after the card has been fully visible and still for one second. If the
request is too long to show in full, the card offers **Deny** and **Answer in Terminal**.

- Click **Allow** or **Deny**.
- After opening the island, move the pointer onto the card or move the keyboard highlight to it
  with **↓** or **Tab**. With the card highlighted, press **Command-Return** to allow or
  **Command-D** to deny. The opening click or hot key gives no movement credit. A session row or
  notice cannot receive either decision shortcut.
- VoiceOver users press the buttons, which are named for their request.
- **Answer in Terminal** hands the request back to the agent's own prompt and jumps to it. So does
  clicking that session's row, pressing its digit, or Control-Option-J: any way into the session's
  terminal returns the request to the agent's own prompt, with no answer.

Plain **Return**, **Space**, the digits, hovering, a peek, a double click and a held key never
answer. An island opened by hovering shows **Click to answer** on its card. Click it to take the card.
**Esc** closes the island and answers nothing. When several sessions ask at once, one card shows
and the others wait as small stubs; a stub only opens its card.

**What is never done for you.** Bellhop does not answer on a timer, a rule, a default or a
remembered choice, and it does not answer by doing nothing. It only ever sends a plain allow or a
plain deny: never an edited request, a saved "always allow" rule or an interrupt. A request that
could not be shown whole (very long, or too many rows) can only be denied or handed back. Any
other end gives no answer, and the agent asks in its own terminal as it would without Bellhop: the
request timing out, the session moving on, you answering in the terminal, you switching it off or
quitting Bellhop.

**Codex.** While a request waits here, Codex hides its own prompt for up to 2 minutes. Click
**Answer in Terminal** to bring it back at once; after 2 minutes, or if Bellhop quits, it comes back
on its own with no answer. A request that is too long to read in that time (with VoiceOver, say)
returns the same way.

**Limits.**

- If you allow a long-running Claude Code command in the terminal while its card is still up, the
  card stays until the command ends or 300 seconds pass, because Claude Code sends nothing in
  between. A click then sends an answer Claude Code ignores, and a Deny does not stop the command
  that is already running. **Answer in Terminal** removes the card without an answer.
- Codex only runs a hook it trusts. When Bellhop can't confirm that trust after adding the hook, the
  row reads "Approval hook trust is unconfirmed" with a **Repair** button, which runs the change again.
  Until then, a request waits in the island only if Codex does trust the hook.
- A session that started before you turned the switch on, or whose hook entry you removed by hand,
  shows no card even though the switch reads On. The terminal still asks, so nothing is lost.
  Turning the switch off and on again puts the hook back.

### Sounds

Open **Settings → Sounds** to choose each agent’s alert sounds, set the volume and toggle
**Play sounds**. These are the defaults.

| moment    | Claude Code | Codex  | Antigravity CLI | Other agents |
|-----------|-------------|--------|-----------------|--------------|
| needs you | Glass       | Ping   | Submarine       | Submarine    |
| finished  | Tink        | Pop    | Bottle          | Bottle       |
| error     | Basso       | Sosumi | Funk            | Funk         |

Finished plays quieter than needs you and errors. Sounds are capped at 3 seconds with a short fade,
so a long file never rings on. An upgrade from the old chime switch keeps its on or off choice.

To check an assigned alert, hover over its row and click the play icon at the left, or select
the row with the arrow keys and press **Space**. A manual check uses that alert’s effective
volume, even with **Play sounds** off. It can play the default if the assigned file is missing.
The status line shows the effective volume and result. **Sent to audio output** means Bellhop
submitted playback to macOS. Listen on your selected output to confirm you can hear it.

**Last silent alert** in **Sounds** gives the reason Bellhop recorded for a silent notification,
such as **Play sounds** being off, no assignment, zero volume, missing media, a skipped repeat,
a higher-priority alert or a playback failure.

Each slot takes a sound from one of these sources:

- **Built-in**: the Classic sounds in `/System/Library/Sounds`, plus the alert tones and
  ringtones that ship with macOS. Those two are read from a private framework path that a macOS
  update can move; if it does, they disappear from the list and the Classic sounds remain.
- **My files**: clips you saved, and "Choose a file…" for any audio file on this Mac. The
  clip editor trims a file to up to 3 seconds with a start and a fade, and saves it as a
  clip. A file downloaded with DRM from Apple Music cannot be clipped; the editor says so.
- **Apple Music**: your Music library, read on this Mac only when you open that tab. macOS asks
  for permission the first time; if you decline, the tab explains and links to
  *Privacy & Security > Media & Apple Music*. Picking a song clips its local file when that is
  possible, otherwise Apple's 30 second preview of it.
- **Search**: Apple's preview of any song in the catalog.

Clips live in `~/Library/Application Support/Bellhop/Sounds`, and the settings in
`sound-settings.json` beside it. Downloaded previews sit in a temporary folder that is emptied
each time Bellhop starts.

What is sent to Apple, and when. Typing in the search field sends nothing; pressing Return sends
the search term to `itunes.apple.com`, with fixed parameters and no identifiers. Choosing a song
from your library uses its own file when Bellhop can read it; when it cannot, the song's title
and artist go to the same search to find the matching preview. Choosing a result downloads its
preview from Apple. Your Music library stays on the Mac.
"Listen on Apple Music" opens the song's page in `music.apple.com` in
your browser; Bellhop opens no other address.

Apple offers these previews to promote its store, and keeping a trimmed one as a personal alert
sound is outside what its terms describe. Clips made from them are marked "Apple Music preview"
beside the sound's name and are for personal use only.

Mute everything from the right-click menu (Play Sounds). Closing the island keeps your place in
the settings: you return to the same page and clip.

### Keyboard

Control-Option-B opens and closes the island from anywhere (no Accessibility permission
needed). Use **↑** and **↓** to move through the list. The island scrolls to keep the highlighted
row in view. **Return** jumps to a live session, resumes a recent one, or activates **Show more**.
**1** to **9** jump straight to the corresponding live session. Numbers appear beside the
first nine sessions when the list has keyboard focus. On a session with running agents, press
**→** to open its tree and **→** again to select the first worker. Use **↑** and **↓** to
browse workers. **Return** or **Space** toggles a worker’s details. **←** closes the details or
moves to its parent. On the agent count, **←** closes that tree. **Esc** backs out and closes the list.
With a permission request showing, **Command-Return** allows it and **Command-D** denies it only
under the conditions in [Allow and Deny in the notch](#allow-and-deny-in-the-notch); **Return**
never does. An island opened by hover never takes the keyboard.

**Control-Option-J** jumps directly to the first live session waiting for your input.
Press it again to cycle through waiting sessions in list order, including when the island is
closed. In **Settings → General → Jump to next waiting session**, choose **Control-Option-Shift-J**
or **Off**. If a combination is unavailable, the settings page shows which one could not be registered.

In the settings, **Esc** or **←** goes back one level (a focused search field gives up its focus
first, and an open "turn off hooks?" question closes), **↑ ↓** move through the rows and scroll them
into view, **Return** opens a row or presses its switch (**→** on rows with a chevron), and **Space** does what Return
does, except that on a sound slot it plays the sound. Digits and Delete do nothing there.

### Pull requests

Open a live session’s details to see the open pull request for its branch, such as `#27` or `#27 draft`.
Right-click the row for **Open Pull Request #27** or **Copy PR Link**. **Copy Branch Name**
appears when the checkout has a branch. **Copy Worktree Path** copies the checkout root,
including when the session is running in a subfolder of a linked worktree.

A row also lists the pull requests its session opened with `gh pr create` or `gh pr new`. With two
or more, it shows numbers only, such as `#27, #211, #210 +2`: the branch's own first, then the
newest. The check result covers all of them: failed if any failed, else pending if any is pending,
passed only if all passed. **Open Pull Request** and **Copy PR Link** become submenus, naming the
repositories when they differ.

A merged or closed one leaves the row once a list of its repository's open pull requests lacks it
(a list asked for after Bellhop heard of the link, shorter than 100 and fully readable; an empty one
counts only once an earlier list has named the repository). It then stays off, after a failed look
too, unless a later list has it. One that no list has or rules out shows as a bare number. This takes
no extra `gh` call.

The hook finds the links in `gh`'s own output, the same way for Claude Code and Codex: a link alone
on its line, no more links than the command has `create`s, and not one under `gh`'s "already exists"
message when the output still holds that message. So a pull request that already existed can show up
when a command hides the message, or edits or prints one while its text has a line that starts with
`gh pr create`. The rest of the output is not kept. Bellhop holds up to 20 links a session in memory,
until the session goes or Bellhop quits (the hook's spool file keeps those of the latest event for the
next launch), and never sends them to the phone.

Where the row has room, the number is followed by **Checks failed**, **Checks pending** or
**Checks passed**; there is no verdict when GitHub’s answer is missing, unclear or possibly cut
short. A verdict covers only the checks GitHub lists for the pull request at that moment. It stays
while the next look is on its way, and one that no newer answer has replaced is dropped within two
and a half minutes.

The numbers come from the [GitHub CLI](https://cli.github.com), if it is installed and signed in.
Bellhop runs one command, `gh pr list --state open --json number,headRefName,isDraft,url,isCrossRepository,statusCheckRollup --limit 100`,
once per repository, at most every two minutes, and only while the island is open or when a row
for a new session appears. A peek does not run it. If that call fails, the numbers on screen stay
without a verdict and the next look runs
`gh pr list --state open --json number,headRefName,isDraft,url,isCrossRepository --limit 100`
instead; if that fails too the numbers go, and the count of failures starts again. If it succeeds,
the look after that asks for checks once more. When checks fail a second time, with no look that got
them in between, and the call without them succeeds, Bellhop leaves them out for an hour. If checks
still fail after that hour, another hour starts at once. Nothing but the repository's directory is
given to `gh`: no session title, path list or prompt. Bellhop does not read `gh`'s sign-in or config.
For a branch's own number, pull requests from forks are ignored.

Without `gh` installed, Bellhop shows no numbers, opened ones included. If `gh` is signed out or
offline, branch numbers already loaded stay through the first failed look, without a verdict, and go
if the next look fails too; during an hour without checks they go at the first failure. If the first
look after launch fails, no branch shows one until a later look succeeds. Opened pull requests not
known to be closed stay on the row meanwhile.

To turn it off, switch off **Settings → General → Show pull requests (uses GitHub CLI)**. Bellhop
then makes no `gh` call and drops every number; turning it back on looks again at once.

### While You Were Away

In v0.3.0, the next time you open the island after returning from five minutes of inactivity, a
locked screen or a sleeping display, **While You Were Away** shows requests that arrived during
the absence and still need you, plus turns that finished or failed. With external signals enabled, it also
shows newly arrived Doorman signals that are still active. Select a signal in the brief to open its
details in **Pinned Signals**. Dismiss the brief to clear the recap. Active signals stay pinned until
you dismiss them or they clear. [See a return brief with pinned signals in Dune](docs/screens/19-signals-return-brief-dune.png).

### Doorman signals

[Doorman](https://github.com/HMetcalfeW/doorman) is an optional, read-only watcher for pull
requests. To pin its updates about CI, reviews and merge readiness in Bellhop v0.3.0, turn on
**Settings → General → Show external signals**. The switch starts Bellhop’s local listener.
Run Doorman separately on the same Mac with an authenticated GitHub CLI (2.106.0 or later).
Track a pull request at its current head commit.

From the Doorman checkout, build it and replace the example repository, PR number and head SHA
before running the tracking command.

```sh
CGO_ENABLED=0 go build -o doorman ./cmd/doorman
./doorman doctor --require-bellhop
./doorman track add --repo OWNER/REPO --pr 42 --head PR_HEAD_SHA
./doorman sweep run
```

The sweep runs in the foreground. Use `./doorman sweep install` to keep it running in the
background.

Click the pin in the island header to open **Pinned Signals**. The list shows up to three active
signals at first. Use **Show _n_ more** for the rest. Each row shows its source, reason and age.
The collapsed island counts marked signals, such as a failed check or a PR ready to merge,
separately from session alerts. Click a row to see its details and destination. **Open** tries the
matching worktree session and can fall back to GitHub. A signal with only a GitHub destination
shows **Open on GitHub**. **Dismiss** clears that signal.

Turning off **Show external signals** stops the listener and clears the cards. To receive phone
alerts for these signals, turn on **External signals** in [Phone settings](#phone-alerts) as well. See the
[Doorman setup and commands](https://github.com/HMetcalfeW/doorman#build).

### Read open questions

Click **Questions** under **Needs you** to open the reader. It starts on the question you last
viewed, or on the first one if that has ended. It shows who asked, how long the question has been
waiting, and the original wording Bellhop can show, and it labels excerpts and unavailable wording.
Use the previous and next arrows to move between questions. Choose **Open Session** to read the full
question and answer in its source session. Opening the session leaves the question pending. If a
question ends while you have it open, the reader says that the request ended and **Open Session** is
disabled. The back arrow in the reader shows the list of open questions; use it again to leave
**Questions**. **Esc** leaves at once.

### Find a session

Open the island with **Control-Option-B** and press **Command-F**, or use the magnifying glass
in the header. Search by session title, project, worktree, branch, the number of any pull request the row lists (`#27` or `27`),
a live session’s check result (such as `checks failed`), or harness. For example, type
`relay codex` to narrow the list to Codex sessions whose title or checkout matches “relay”.
If a match is in a shortened path, the result highlights the matching text.
Use **↑** and **↓** to select a result. **Return** jumps to a live session or resumes a recent
one. **Esc** returns to the session list.

Type `is:question` in **Find sessions** to filter the results to live sessions with structured
unanswered questions. Add a project name to narrow the results. Each session has one result
with a question preview, its age and the count of any further questions. Use the
[question reader](#read-open-questions) to browse individual questions.

Right-click a live session in the island and choose **Mark for Follow-up**. To find your marks,
choose **Show Follow-ups** from the island’s context menu or type `is:follow-up` in search.
Add a project name or `is:question` to narrow the results. Finder shows a bookmark beside each
marked session. Choose **Clear Follow-up** from the session’s menu to remove the mark. Marks
last until the session leaves the island or Bellhop quits.

### Start a task

Click **+** in the expanded island to open **New task**. Pick a recent **Folder** or choose
**Browse…**, enter a **Prompt**, then select Claude or Codex. **Return** adds a line while the
prompt is focused. Check the destination summary and click **Launch task** when you're ready.
To start in a live Claude or Codex session's folder, right-click its row and choose
**New Task Here…**. This selects the agent and working folder and keeps your draft prompt.
An empty prompt opens the CLI ready for input. A prompt can contain up to 8,000 characters
and must start with something other than a dash. The usual harness permissions apply.

**Model** and **Effort** sit under the Claude and Codex tiles. **Open in**, **Terminal style**
and **Launch as** show the available destination choices. New tasks open in a new Apple Terminal
window with your default profile. To use a named profile for this task, open Terminal first,
then choose a profile under **Terminal style**. The pickers open beneath their controls. Use
**↑** or **↓** to move, **Return** or **Space** to choose, and **Esc** to close a picker.
A fresh task inherits the agent's model and effort for that folder. **Default · High**
shows a known setting. **Agent default** leaves the choice to the agent when Bellhop can't
read a value. Both pass no override for that field.

Claude uses the folder's `.claude/settings.local.json` and `.claude/settings.json`, then your
own settings. Bellhop hides models excluded by `availableModels` or `deniedModels`. Codex
reports the effective configuration for the folder, including applicable `config.toml` settings.
Its model list comes from your account when available, with a labeled built-in list as a fallback.
Choose **Custom…** to enter a model ID or **Last used** to reuse a previous override for that
agent. A launch that exits right away keeps your draft, model and effort.

The **New Task** tiles for Claude and Codex can show up to two allowance windows, their
reported reset times, and the age of the reading. A stale or missing reading leaves either
harness available to launch.

The island's usage footer shows the percentage left and the window length for the
tightest current allowance reported by each enabled provider. Select the footer to open Usage
and see the reported windows for each provider. Hover over a provider's reading
to see reset times for its reported windows. Stale readings display their age. Each enabled
provider starts at **Waiting for usage**. Turn off its usage switch in **Usage & Costs** to hide
its line.

Bellhop reads the rate limits Codex writes to its local sessions. For Claude, switch on
**Settings → General → Usage & Costs → Show Claude usage** and start a new interactive Claude session. Bellhop
leaves a status line of your own alone and says so instead of replacing it. **Show Codex usage**
hides or shows Codex's line. **Show Antigravity usage** appears in the same group when
Antigravity's hooks or Bellhop's status line for it are on, and works the same way.

**Settings → General → Usage & Costs → Refresh usage while idle** lets Bellhop check quota through the installed
CLIs for providers whose usage is enabled. It is off by default. With it on, Bellhop checks local
readings first and may ask the CLI when a reading is missing, at least 11 minutes old, or has a
window that has reset. Claude and Antigravity still require Bellhop’s status line to be installed.
Claude Code needs version 2.1.353 or later and Antigravity CLI needs 1.5.22 or later. The CLIs may
contact their providers. A failed or unsupported check leaves the age of the previous reading as is.
Bellhop keeps the background results in memory on the Mac.

**Show plans and credits** in **Usage & Costs** in Settings is off by default. With it on,
the **Usage** detail view can show Codex's reported plan and balance in credits after an enabled
idle check. A newer local Codex quota reading clears those details until a later idle check supplies
them again. Fresh local readings can delay that check while Codex is active. Antigravity can show its
reported plan from its enabled status line with or without idle refresh. Bellhop shows only current
details that the CLIs supply and keeps them in memory on the Mac.

With **Show Claude usage** on, **Settings → General → Usage & Costs → Show estimated Claude session cost** adds the USD
estimate that Claude Code reports for the matching live session. It is off by default, stays in
memory, and can differ from your bill. [Claude Code status line documentation](https://code.claude.com/docs/en/statusline)

Bellhop clears the submitted draft once it confirms the CLI started. If startup fails,
the form shows the error and keeps your draft for another try. If Bellhop couldn't confirm
startup, check Terminal before trying again.

## Updating

Starting with the planned 0.3.0 release, Bellhop will check GitHub daily by default.
In **Settings → About**, turn off **Check Automatically** to disable scheduled checks.
Choose **Check for Updates** to check manually.

When an update is available, a download badge appears in the menu bar and on the collapsed
island. **Update & Restart** replaces **Check for Updates**. Bellhop keeps that offer open
and pauses new checks until you accept it or quit Bellhop. To look for a newer release
without installing the one shown, quit and reopen Bellhop, then check again.

Click **Update & Restart** in the open island or in **Settings → About**. Sparkle downloads
and verifies the update, installs it, and reopens Bellhop while your agent sessions keep running.

For the first upgrade from Bellhop 0.2.0 or earlier, quit Bellhop and upgrade the Homebrew
cask by name once the new release is available:

```sh
brew update
brew upgrade --cask hmetcalfew/bellhop/bellhop
```

Then open Bellhop again. A plain `brew upgrade` skips casks that update themselves. If you
installed from a ZIP, replace your copy using the [release ZIP](#from-a-release).

For a source build, update your checkout and run `scripts/build.sh install`, or use
`scripts/install-main.sh` to install from `origin/main`.

Your settings and connections stay in place when you update. If an update adds hook events,
use **Repair** in **Settings → Agent connections** and restart running sessions.

### Restore the previous version

If a new release gets in your way, open **Settings → About**. Choose **Restore Bellhop**
and check the version shown. **Cancel** keeps your current version. **Restore & Restart**
puts back the copy you were running before the update, even if you skipped several releases.

Bellhop keeps one previous app on this Mac when it can save and verify the copy during an
in-app update. The restore option appears only when that copy is available and safe to use.
The app and its backup must be on the same writable local volume. If Bellhop can't save
the copy, the update still proceeds.
Restoring leaves your settings and session files in place. An older version may lack security
fixes or ignore newer settings. Automatic checks keep your preference. You decide when to
update again.

If Bellhop won't open or the restore option is missing, quit Bellhop and find the version
you want in [GitHub Releases](https://github.com/HMetcalfeW/bellhop/releases). Download its
ZIP and matching `.sha256` file. Compare the ZIP's SHA-256 checksum with the published one
before [replacing the app in the same folder](#from-a-release). Keep macOS security checks
enabled. Open Bellhop and check **Settings → Agent connections**.

### Feedback and issues

Choose **Settings → About → Feedback or Report an Issue** to open
[Bellhop's GitHub forms](https://github.com/HMetcalfeW/bellhop/issues/new/choose).
Pick **Bug report** or **Feature request**. Bellhop attaches no logs or session details.
You choose what to share and submit it on GitHub. Issues are public, so remove private
details from screenshots. For security concerns, use the
[private reporting form](https://github.com/HMetcalfeW/bellhop/security/advisories/new).

## Uninstalling

Before uninstalling, turn off Open at Login (**Settings → General**) and the enabled hooks in
**Settings → Agent connections** (or the island's right-click menu in the first release). Running
`bellhop-hook uninstall-all` removes the hooks too, along with Bellhop's usage status lines for Claude and
Antigravity. Then quit the app:

```sh
brew uninstall --cask hmetcalfew/bellhop/bellhop
```

Your Bellhop preferences and other settings remain in place.

## Other ways to install

### Homebrew, in another folder

For a new installation, Homebrew places Bellhop in `/Applications`.

To move from a source or ZIP installation, quit Bellhop and move the previous app bundle
aside for rollback. Install at the same path to preserve the absolute paths used by hooks.
For an existing `~/Applications/Bellhop.app`, use:

```sh
brew install --cask --appdir="$HOME/Applications" hmetcalfew/bellhop/bellhop
```

If the path must change, turn off the old hooks before moving the old app. Use
**Settings → Agent connections**, or the island's right-click menu in the first release. Open
the new app, turn on the hooks you use and follow the restart or reload instructions.

### From a release

When a versioned ZIP is available on GitHub Releases, download it and unzip it. Quit
Bellhop, then move `Bellhop.app` to your existing install location (usually
`~/Applications/Bellhop.app`) and replace the old copy. For a new install, place it in
`~/Applications`.

Replacing the app in place keeps your settings. Open Bellhop and check your hooks in
**Settings → Agent connections**. If your previous copy used a local signature, macOS may ask for
Automation permission again on the first terminal jump.

### From source

Building from source requires the Xcode Command Line Tools.

```sh
scripts/build.sh install                                   # builds, copies to ~/Applications, launches
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook install   # adds hooks to ~/.claude/settings.json
```

The hook installer backs up `settings.json` first and only touches its own entries.
`bellhop-hook uninstall` removes them and `bellhop-hook status` checks them. You can also
connect from the island itself (**Connect** in the empty island or the switches in
**Settings → Agent connections**).
Claude Code sessions that were already running need a restart to pick up the hooks.
To work on Bellhop itself, see [CONTRIBUTING.md](CONTRIBUTING.md).

### Stable code signing (recommended for source builds)

Ad-hoc signed source builds get a new identity on every rebuild, so macOS can re-ask for
Automation permission. A one-time local signing identity prevents that; see
[Stable code signing](CONTRIBUTING.md#stable-code-signing) in the contributor guide.

## Command line

The island’s **Connect** button and the switches in **Agent connections** run `bellhop-hook` commands.
The program is inside the app: `/Applications/Bellhop.app/Contents/MacOS/bellhop-hook` for a
Homebrew install, `~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook` for a source or ZIP
install. The examples below use the source path.

### Claude Code

```sh
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook install     # adds hooks to ~/.claude/settings.json
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook status      # prints "Bellhop hooks: n/13 events installed"; exits 0 when all 13 are, else 1
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook uninstall
```

### Codex

Bellhop also follows Codex (the VS Code extension and the bundled CLI):

```sh
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook codex-install    # adds hooks to ~/.codex/hooks.json and has Codex trust them
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook codex-status     # 0 trusted, 1 not installed, 2 untrusted, 3 restart Codex, 4 trust unknown, 5 unreadable
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook codex-uninstall
```

`CODEX_HOME` overrides `~/.codex`. After installing, restart Codex so it picks the hooks up:
reload the VS Code window (*Developer: Reload Window*) for the extension's Codex, or quit and
reopen a terminal session. `codex-status` exits 3 until you do. Exit 1 also covers a partial
install, and exit 4 means Codex could not be asked (no `codex` found, or it did not answer);
`BELLHOP_CODEX=/path/to/codex` in the command's environment points the command at a binary
(the app does not read it; see [Nothing showing?](#nothing-showing) for the link that works for both).
**Settings → Agent connections** shows the hook status and can install or remove the hooks.

### Antigravity CLI

```sh
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook agy-install    # adds the "bellhop" hook to ~/.gemini/config/hooks.json; 5 could not read, parse or change it, 6 the name "bellhop" is someone else's
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook agy-status     # 0 installed, 1 not installed, 2 installed but different (repair), 5 could not read, parse or change it
~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook agy-uninstall  # removes it, only when it is Bellhop's; deletes hooks.json if nothing else was in it
```

Start a new `agy` session after installing. `bellhop-hook uninstall-all` removes this hook too. For
each of Claude's `settings.json`, Codex's `hooks.json` and this file, a config that is not valid JSON
is left alone, and the command fails on it only when the text mentions `bellhop-hook` (our hook may be
stuck in it), so a hand-edited file cannot make `brew uninstall` fail.

Bellhop shows Antigravity commands after they finish. The session stays working until Antigravity
reports that background commands and subagents are idle. The row shows the parent session only.
Answer approval prompts and questions in `agy`. Bellhop has no Antigravity approval or question
alerts, launch or resume actions, or Agent settings controls. Its [phone alerts](#phone-alerts)
cover finishing and errors, and start off.

## How it works

```
claude ──hook──▶ bellhop-hook ──unix socket──▶ Bellhop.app ──▶ notch UI
                     │                              ▲
                     └── ~/Library/Application Support/Bellhop/sessions/<id>.json
```

- `bellhop-hook` (7 ms, always exits 0, prints nothing except the `{}` Antigravity expects on
  stdout) is registered for 13 Claude Code
  events: `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`,
  `PostToolUseFailure`, `PermissionRequest`, `Notification`, `Stop`, `StopFailure`,
  `Interrupt`, `SubagentStart` and `SubagentStop`. To see subagents after updating, choose **Repair**
  in **Settings → Agent connections** or run `bellhop-hook install`, then restart running sessions.
  The hook adds the agent's pid, tty and terminal identity, strips tool output, and sends the event.
  Of a finished `gh pr create` it keeps the pull request links `gh` printed, and no other output.
- It also spools the latest event per session, so Bellhop restores state when it
  starts after your agents did. Sessions whose process exits are dropped automatically.
- **Jump**: Terminal.app and iTerm2 select the exact tab by tty (macOS asks once for
  Automation permission). VS Code / Cursor / Zed focus the window for the repo. tmux,
  WezTerm and kitty panes are selected through their CLIs; anything else is activated.

## Known limits

- After you approve a permission prompt, the session stays "needs you" until that
  tool finishes; Claude Code sends no event at the moment of approval.
- Without the [local signing identity](CONTRIBUTING.md#stable-code-signing), macOS may re-ask for Automation permission after a rebuild.
- Claude Code, Codex and Antigravity CLI report today. Other agents can join by sending the same
  envelope to the socket (see `Sources/BellhopHook/main.swift`). The top-level
  `schema` field is reserved, and envelopes carrying a `schema` key are ignored on
  `bellhop.sock`.

## Contributing

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers
building and testing Bellhop, the pull request flow and how maintainers cut a release. Everyone
taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md). [MAINTAINERS.md](MAINTAINERS.md)
lists who looks after the project.

## Security

Report a vulnerability privately through the repository's **Security** tab, **Report a
vulnerability**, and not in a public issue. [SECURITY.md](SECURITY.md) says what to include and
what to expect.

## Architecture

The tech stack, every dependency and how the pieces fit: [ARCHITECTURE.md](ARCHITECTURE.md).

## License

MIT. See [LICENSE](LICENSE).

Bellhop uses Sparkle for release updates.
See [Sparkle’s MIT license and third-party notices](Resources/ThirdPartyLicenses/Sparkle.txt).
