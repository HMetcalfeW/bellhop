# Bellhop user guide

New to Bellhop? Start with the [README](../README.md) to install it and connect your agents.

> [!NOTE]
> This guide describes `main`. Version 0.2.0, the one Homebrew installs, is missing many of these
> features, including Antigravity CLI, Appearance, Allow and Deny, Agent settings, Smart Titles, the
> question reader, follow-ups, Share Counts Only, pull request check results, Usage & Costs, Doorman
> signals, While You Were Away and in-app updates (which only release builds have). The
> [0.2.0 README](https://github.com/HMetcalfeW/bellhop/blob/v0.2.0/README.md) describes that version.

**Everyday use:** [The island](#the-island) · [Sessions](#sessions) ·
[Jump to a session](#jump-to-a-session) · [Keyboard](#keyboard) · [Find a session](#find-a-session) ·
[Read open questions](#read-open-questions) · [Start a task](#start-a-task)

**Alerts and answers:** [Allow and Deny in the notch](#allow-and-deny-in-the-notch) ·
[Sounds](#sounds) · [Phone alerts](#phone-alerts) · [While You Were Away](#while-you-were-away)

**Extras:** [Pull requests](#pull-requests) · [Usage and costs](#usage-and-costs) ·
[Doorman signals](#doorman-signals)

**Setup:** [Settings](#settings) · [Appearance](#appearance) · [Agent settings](#agent-settings) ·
[Share counts only](#share-counts-only) · [Antigravity CLI](#antigravity-cli) ·
[Known limits](#known-limits)

## The island

Bellhop's window is called the island. Click the notch or press **Control-Option-B** to open it.
Hovering over the notch works too, unless you turn off **Open on hover**. So does opening Bellhop again
from Spotlight or Finder.

**Closed**, it shows two things:

![Closed island with 5 sessions on the left and a bell with 1 waiting on the right](screens/1-collapsed.png)

- On the left, how many sessions you have.
- On the right, a bell counts sessions waiting for you. When none are waiting, routine states
  appear as small symbols. **Failed** and **Check** appear as words.

| Mark      | Status         | Meaning                                                      |
|-----------|----------------|--------------------------------------------------------------|
| Waveform  | Working        | An agent is busy                                             |
| Checkmark | Ready          | An agent finished, or a new session is waiting for a prompt  |
| Clock     | Stale          | No working session has reported for five minutes             |
| Hourglass | Pending review | A Codex subagent asked for permission. Codex may handle it   |
| Failed    | Failed         | A session hit an error. This can also appear beside the bell |
| Check     | Check          | Open the island to see what a session needs                  |

The counts disappear when every session is new or finished more than 15 minutes ago. A
[grey ring](screens/16-collapsed-notice-sessions.png) means Bellhop has a notice for you. A ring with
a number counts [Doorman signals](#doorman-signals), and a download icon means an update is ready.

On a Mac without a notch, Bellhop is an icon in the menu bar. It shows up to four session dots, most
urgent first, and a count, or a bell when nothing is happening. Click it to open the island.

**Peek** is the short drop-down that appears when something happens. It stays for six seconds when a
session needs you or fails, and three seconds when one finishes. Hover over it to keep it open.

![Peek showing a question from a Claude Code session](screens/2-peek-question.png)

**Open**, it lists your sessions, with the ones that need you first. Rows keep their order while the
pointer is over the island.

## Sessions

Each session has a coloured dot. The colours depend on the [palette](#appearance) you choose. Classic is
the default.

| State          | Classic | Focus | Gradients         | Meaning                                                               |
|----------------|---------|-------|-------------------|-----------------------------------------------------------------------|
| Needs you      | Amber   | Amber | Amber             | It asked a question, or wants a permission or plan approved           |
| Pending review | Grey    | Grey  | Tinted to match   | A Codex subagent asked for permission, and Codex may handle it itself |
| Your turn      | Green   | Grey  | Tinted to match   | It finished and is waiting for your next prompt                       |
| Working        | Blue    | Grey  | Tinted to match   | It is thinking, running tools or waiting on subagents                 |
| Stale          | Grey    | Grey  | Tinted to match   | No news for five minutes. It may still be working                     |
| Error          | Red     | Red   | Red               | The turn failed                                                       |
| Ready          | Grey    | Grey  | Tinted to match   | It is new and waiting for its first prompt                            |

A pending review doesn't count as needing you. When nothing else needs you, the top of the open island
says **1 pending** instead. Open the session to check whether Codex is waiting for you.

**Unknown** means Bellhop can see the session but not what it's doing. **Possibly stale** on a request
means the Codex subagent that asked has been quiet for 30 minutes, so the request may no longer be open.

- Click the arrow beside a row for details such as the branch, [pull request](#pull-requests),
  question choices and shell activity.
- Click the agent count under a row to see its [subagents](screens/15-codex-agents-expanded.png), the
  helper agents a session starts.
- Right-click a row to copy its branch name, pull request link or worktree path (a worktree is a second
  checkout of the same repository), start a new task in the same folder, or mark it for follow-up.
- Click the **×** on a row, or right-click it and choose **Remove session**, to take it off the list. This
  doesn't stop the session, and the row comes back if you use the session again.

Click **History** to see past Claude Code and Codex sessions, newest first, and **Show more** for older
ones. Click one to resume it in Terminal. If a Codex session is still open in a terminal, Bellhop goes
there instead. Sessions that started in VS Code also resume in Terminal. If VS Code still has the
session open, you'll have it open in both places.

Bellhop uses the icons of the apps and editor extensions on your Mac. If it can't find one, it shows
an asterisk for Claude, `</>` for Codex, an atom for Antigravity and a terminal for anything else.

## Jump to a session

Click a session's title to go to it.

| Where it runs                  | What Bellhop opens             |
|--------------------------------|--------------------------------|
| Terminal, iTerm2               | The exact tab                  |
| tmux, WezTerm                  | The exact pane                 |
| VS Code, VS Code Insiders, VSCodium, Cursor, Windsurf, Zed | The window for that repository |
| Any other terminal or editor   | The app                        |

macOS asks once for permission to control Terminal or iTerm2.

## Keyboard

These work from anywhere, with no Accessibility permission:

| Shortcut             | What it does                                            |
|----------------------|---------------------------------------------------------|
| **Control-Option-B** | Open or close the island                                |
| **Control-Option-J** | Go to the next waiting session. New requests come first |

**Control-Option-J** goes to new requests first, then to new pending reviews. When you've seen
everything new, it goes round the sessions still waiting, starting with the one you visited longest ago.

You can change the second shortcut to **Control-Option-Shift-J** or turn it off in
**Settings → General → Jump to next waiting session**. If another app already uses a shortcut, Settings
says so.

These work when the island is open. If it opened because you hovered, close it and
click the notch or press **Control-Option-B**.

| Key                    | What it does                                                             |
|------------------------|--------------------------------------------------------------------------|
| **↑** **↓**            | Move through the list                                                    |
| **Return**             | Go to a live session or resume a past one                                |
| **1** to **9**         | Go straight to one of the first nine sessions                            |
| **→**                  | Show a session's subagents. Press again to select the first one          |
| **←**                  | Close the details, or go back to the parent                              |
| **Return**, **Space**  | On a subagent, show or hide its details                                  |
| **Delete**             | Take the selected session or [signal](#doorman-signals) off the list     |
| **Command-F**          | [Find a session](#find-a-session)                                        |
| **Command-Shift-P**    | [Share counts only](#share-counts-only)                                  |
| **Command-Return**     | Allow the selected request ([when this works](#answer-a-request))        |
| **Command-D**          | Deny the selected request ([when this works](#answer-a-request))         |
| **Esc**                | Go back, then close the island                                           |

In Settings, **↑** and **↓** move, **Return** opens a page or flips a switch, and **Esc** or **←** goes
back. **Space** does the same as **Return**, except on a sound, where it plays it.

## Find a session

Press **Command-F** or click the magnifying glass. You can search by title, project, worktree, branch,
pull request number (`#27` or `27`), check result (`checks failed`) or agent. Words combine, so
`relay codex` finds Codex sessions with "relay" in the title or folder.

Two filters work alongside other words:

- `is:question` shows live sessions with an unanswered question.
- `is:follow-up` shows sessions you marked with **Mark for Follow-up** in the right-click menu. Once
  you've marked one, you can also right-click an empty part of the island and choose **Show Follow-ups**.
  Marks last until you clear them, the session ends or
  you quit Bellhop.

## Read open questions

Click **Questions** under **Needs you** to read the open questions and see who asked each one and how
long ago. Long questions are shortened, and marked as an excerpt.

Use the arrows to move between questions, and **Open Session** to answer in the agent. Opening a
session doesn't answer the question. If a question ends while you're reading it, the reader tells you.

## Start a task

Click **+** in the open island. Choose a **Folder**, write a **Prompt**, pick Claude or Codex and click
**Launch task**. The task opens in a new Terminal window, with the agent's usual permissions.

To start in the same folder as a running session, right-click its row and choose **New Task Here…**.

- An empty prompt opens the agent ready for you to type. A prompt can be up to 8,000 characters and
  can't start with a dash.
- **Return** adds a line to the prompt. It doesn't launch the task.
- **Model** and **Effort** start at the agent's defaults for that folder. **Custom…** takes
  another model ID, unless your Claude settings limit the models. **Last used** brings back your previous
  choice.
- **Terminal style** picks a Terminal profile. Open Terminal first so Bellhop can list them.
- Your draft is cleared once Bellhop confirms the agent started. If it couldn't confirm, check
  Terminal before you try again.

Model lists follow your own configuration. For Claude, Bellhop leaves out models that
`availableModels` or `deniedModels` exclude. For Codex, it asks Codex which models your account has,
and uses Codex's built-in list if that fails.

## Allow and Deny in the notch

You can answer Claude Code and Codex permission requests from the island, shell commands included.
This is off until you turn it on.

![A permission request with the command, and Deny and Allow buttons](screens/17-approval-armed.png)

### Turn it on

1. Open **Settings → Agent connections** and find **Allow and Deny in Bellhop**. The agent has to be
   connected first.
2. Click the agent's switch, then click **Turn On** to confirm. The keyboard can open this question
   but can't confirm it.
3. Restart any sessions that are already open.

Bellhop adds one more hook to the agent's settings. Turning the switch off takes effect at once.
Disconnecting an agent also turns its switch off.

### Answer a request

The card shows the tool, the folder and the command or change. A Codex card also shows the description
sent with the request. A Claude Code card leaves the description out for most tools. The buttons work
once the card has been fully visible and still for one second.

- Click **Allow** or **Deny**.
- Or use the keyboard: after the island opens, move the pointer onto the card or select it with **↓**
  or **Tab**. Then press **Command-Return** to allow or **Command-D** to deny.
- Or click **Answer in Terminal** to answer in the agent's own prompt. Going to the session any other
  way does the same.

VoiceOver users can press the buttons, which are named for their request.

If you opened the island by hovering, click the card first. When several sessions ask at once, one card
shows and the others wait below it. A peek shows **Review in Bellhop**, which opens that request.

### What Bellhop won't do

- It never answers for you. There are no timers, rules, defaults or remembered choices.
- It never answers because you pressed **Return**, **Space** or a number, hovered, double-clicked or
  held a key down. **Esc** closes the island and answers nothing.
- It never changes a request, saves an "always allow" rule or interrupts an agent. It sends allow or
  deny and nothing else.
- If Bellhop can't show the whole request, for example because it doesn't fit on the card or uses the same
  field name twice, the card doesn't offer **Allow**. You can deny the request or answer it in the
  terminal.
- Characters that could hide something, such as invisible or right-to-left ones, appear as a small
  chip with their code.

If a request times out, or you quit Bellhop or turn the switch off, the agent asks in its own prompt
as usual.

### Good to know

- **Codex hides its own prompt** while a request waits in Bellhop, for up to two minutes. Then the
  prompt comes back in Codex, unanswered. If a subagent asked, Bellhop then shows **Pending review**,
  because Codex may pass the request to another agent instead of asking you.
- **A Claude Code card can stay after you've answered in the terminal.** If you allow a long command in the
  terminal, the card stays until the command ends or five minutes pass. Clicking **Deny** then doesn't stop
  the command. **Answer in Terminal** clears the card.
- **"Approval hook trust is unconfirmed"** means Codex may not run the hook yet. Click **Repair**.
- **No card for a request?** Questions and plans never get one, so answer those in the agent. A session
  can have four cards waiting at most. Otherwise, the session started before you turned the switch on, or
  its hook was removed by hand. Turn the switch off and on, then restart the session.

## Sounds

Open **Settings → Sounds** to choose a sound for each agent and event, set the volume or turn sounds off.

| Event     | Claude Code | Codex  | Antigravity CLI and others |
|-----------|-------------|--------|----------------------------|
| Needs you | Glass       | Ping   | Submarine                  |
| Finished  | Tink        | Pop    | Bottle                     |
| Error     | Basso       | Sosumi | Funk                       |

Antigravity CLI doesn't tell Bellhop when it needs you, so that sound never plays for it.

Sounds last three seconds at most, and **Finished** plays more quietly than the others. Choose **None**
to silence one alert. To mute everything, right-click the island, away from the session rows, and turn
off **Play Sounds**.

You can pick a sound from:

- **Built-in**: the sounds, alert tones and ringtones that come with macOS.
- **My files**: any audio file on your Mac, trimmed to three seconds in the clip editor. Files with DRM
  can't be used.
- **Apple Music**: songs in your library. macOS asks for permission the first time.
- **Search**: Apple's 30-second preview of any song in its catalogue.

To test a sound, hover over its row and click the play icon, or select the row and press **Space**.
Tests work even when sounds are off. If an alert was silent, **Last silent alert** says why.

**What Apple receives.** Bellhop sends your search when you press **Return**, with nothing that
identifies you. If a song in your library can't be read from its file, Bellhop looks up its title and
artist to find the preview. The rest of your library stays on your Mac.

Apple's terms for previews don't cover keeping one as an alert sound. Bellhop marks clips made from them
"Apple Music preview", and they are for personal use only.

Clips are saved in `~/Library/Application Support/Bellhop/Sounds`.

## Phone alerts

Bellhop can send alerts to your iPhone or Android phone through
[ntfy](https://docs.ntfy.sh/subscribe/phone/). They are off until you set them up, and they work even
when sounds are off.

1. Install the ntfy app on your phone and allow its notifications.
2. On your Mac, open **Settings → Phone → Set up phone alerts**.
3. Scan the QR code with your phone's camera. Check that both devices show the same six digits, then
   confirm on the Mac and choose **They match** on the phone.
4. Subscribe in ntfy. On Android, **Subscribe in ntfy on Android** can open the app for you. On iPhone, use
   **Copy topic** and add the server and topic in the app.
5. Click **Send test alert** on the Mac and check your phone.

If you'd rather not use the pairing page, choose **Set up by hand**, type the server and topic into ntfy
yourself, then click **Enable alerts** on the Mac. The server is `https://ntfy.sh`.

**No test alert?** "Test sent to ntfy" means the server accepted it. Check the server and topic under
**Subscription details**, then ntfy's notification permission on the phone.

### Choose what you get

- **Alert me when** picks the events for each agent. Claude Code and Codex start with all of them on.
  Antigravity CLI starts with them off, and can only tell you about finishing and errors.
- **Only when I'm away** is on at first. Bellhop then sends an alert only if your Mac has been idle for
  three minutes, is locked or its display is asleep. You can change the three minutes. Alerts from while
  you were at the Mac aren't sent later. Test alerts ignore this setting.
- A [pending review](#sessions) still sends the usual alert to the phone, and there is no second alert if
  it then becomes a question for you.
- Bellhop limits how many alerts it sends. When many come close together you get fewer alerts, and on a
  very busy day some are dropped.
- **Pause phone alerts** stops everything, tests included, and keeps your choices.
- **Disconnect** removes the pairing from your Mac. Unsubscribe in the ntfy app as well.
- **External signals** also sends [Doorman signals](#doorman-signals), at most 30 in 24 hours.

### What ntfy can see

An alert says which agent it is and what kind of event happened. If several sessions need you at once, it
only says how many. Prompts, commands, paths and session
IDs stay on your Mac. The ntfy server can see the topic, the alert text and when it was sent.

Anyone who knows a topic's name can read it, so keep the topic and its QR code private.

When **External signals** is on, any program running under your Mac account can post a signal. The
phone only ever gets a fixed status line, with no titles, links or paths.

## While You Were Away

If you were away for five minutes, or your Mac was locked or its display asleep, you see a short recap
the next time you click the notch or menu bar icon, or press **Control-Option-B**. It lists new
questions, turns that finished or failed, and new [signals](#doorman-signals). It doesn't appear while a
permission request is waiting. Dismissing the recap doesn't dismiss the signals.
[See an example](screens/19-signals-return-brief-dune.png).

## Pull requests

If the [GitHub CLI](https://cli.github.com) (`gh`) is installed and signed in, Bellhop shows the pull
request for each session's branch, such as `#27` or `#27 draft`. It also lists pull requests the
session opened with `gh pr create`. Bellhop looks for `gh` in the Homebrew folders and `/usr/local/bin`,
so a copy installed elsewhere may not be found.

Where there's room, you also see **Checks passed**, **Checks pending** or **Checks failed**. With
several pull requests, the result covers all of them. A result disappears if GitHub hasn't confirmed it
for a little over two minutes. No result means GitHub's answer was missing, unclear or out of date.

Right-click a session to open the pull request or copy its link.

**What Bellhop runs.** It runs `gh pr list` once per repository, at most every two minutes, while the
island is open or when a new session appears. It gives `gh` only the repository's folder, never titles or
prompts, and doesn't read your `gh` login. If GitHub doesn't answer, the check result goes first. If it
fails again, the number goes too.

**What can look odd.** A merged or closed pull request can stay on a row until the next look. Pull
requests from forks don't count as a branch's own.

To stop all of this, turn off **Settings → General → Show pull requests (uses GitHub CLI)**.

## Usage and costs

The open island has two controls at the bottom. Click the provider readings on the left, such as
`Codex 64% 5h`, to open **Plan Usage**. It shows each allowance window and when it resets, plus any
plans, credits or estimated costs you've turned on. When all providers are off, the control only
appears if there's a setup problem or a cost to show. Click **This Mac** on the right to see system
and agent activity.

### Allowances

Turn each agent on or off in **Settings → Usage & Costs**. Until a first reading arrives you see
**Waiting for usage**, and old readings show their age.

- **Codex**: Bellhop reads the limits Codex saves in its own session files.
- **Claude**: turn on **Show Claude usage** and start a new session. Bellhop adds a status line to
  Claude Code. If you already have your own, Bellhop leaves it alone, tells you and can't show Claude's
  usage.
- **Antigravity CLI**: **Show Antigravity usage** works the same way. The switch appears once
  Antigravity is connected.

Three more switches start off:

- **Refresh usage while idle** asks the agent's own CLI when a reading is missing, more than 11 minutes
  old or past its reset. It only checks agents you've turned on above. It needs Claude Code 2.1.353 or
  Antigravity CLI 1.5.22, or later. The CLI may contact its provider. Bellhop looks for each CLI in the
  Homebrew folders, `/usr/local/bin`, `~/.local/bin`, `~/.npm-global/bin` and `~/.bun/bin`.
- **Show plans and credits** adds your Codex plan and credit balance, and your Antigravity plan, when
  the CLIs report them. The Codex details also need **Refresh usage while idle**.
- **Show estimated Claude session cost** shows Claude Code's own estimate in US dollars. It needs
  **Show Claude usage**, and it
  [can differ from your bill](https://code.claude.com/docs/en/statusline).

Costs, plans and credits stay in memory on your Mac and never go to your phone.

### This Mac

**This Mac** shows CPU, memory and startup disk use, followed by a row for each agent. The
numbers update every two seconds while the page is open and Bellhop keeps them in memory.

- **CPU** and **Memory** are shares of the whole Mac. They count the agent and the tools it started, but
  can miss a tool that runs only for a moment. Memory is an estimate.
- **Disk I/O** is the agent's share of what all the agents read and wrote. **Idle** means none of
  them read or wrote anything.
- **—** means Bellhop has no reading yet, or can't get one.
- **Not detected** means Bellhop found no such agent running. It can miss one started through a wrapper.

### Storage

Open **This Mac → Storage** and turn on **Monitor This Mac** to check CPU use, memory pressure and
free disk space in the background. Warnings appear on the **This Mac** control while the provider
readings stay visible. Click a **Disk space low** or **Folder growth** warning to open Storage.

Use **Choose Folder…** or **Add Caches** to watch folders. Bellhop checks their sizes daily while your
Mac is idle and plugged in. Adding or removing a watched folder clears the size readings for the
whole list. Click **Check Now** to measure the folders again at any time. Storage shows sizes and
changes between the dates shown. If Bellhop can’t fully measure a watched folder, it skips size
comparisons for that folder and its subfolders. **Most growth** includes the elapsed time between
those checks, which can vary. Click a measured folder to show it in Finder.

The watch list and recent size readings stay on your Mac. Turning monitoring off clears both.

## Doorman signals

[Doorman](https://github.com/HMetcalfeW/doorman) is a separate, optional tool that watches your pull
requests without changing them. With it, Bellhop can show CI results, reviews and pull requests that are
ready to merge.

1. Turn on **Settings → General → Show external signals**.
2. Install [Go](https://go.dev/dl/) 1.24 or later, and GitHub CLI 2.106.0 or later. Sign in with
   `gh auth login`.
3. [Build Doorman](https://github.com/HMetcalfeW/doorman#build-from-source) on the same Mac, in a folder
   you'll keep:

   ```sh
   git clone https://github.com/HMetcalfeW/doorman.git
   cd doorman
   CGO_ENABLED=0 go build -o doorman ./cmd/doorman
   ./doorman doctor --require-bellhop
   ```

4. Track a pull request at its latest commit. Replace the repository, number and full 40-character commit
   with your own:

   ```sh
   ./doorman track add --repo OWNER/REPO --pr 42 --head PR_HEAD_SHA
   ./doorman sweep run
   ```

   `sweep run` stays in the foreground. `./doorman sweep install` runs it in the background.

Click the pin at the top of the island to see **Pinned Signals**. Click a signal for its details.
**Open** goes to the session for that worktree, or to GitHub if there isn't one. **Dismiss** removes it.

The closed island counts important signals, such as a failed check, separately from your sessions.
Turning the switch off stops listening and clears the signals.

Your own scripts can post signals too. For the options, run
`~/Applications/Bellhop.app/Contents/MacOS/bellhop-hook notify --help`.

## Settings

Click the gear in the open island. **Esc** or **←** goes back.

| Page                  | What's there                                                                      |
|-----------------------|-----------------------------------------------------------------------------------|
| **Appearance**        | [Colours, finish, light and how much each row shows](#appearance)                 |
| **Sounds**            | [Alert sounds and volume](#sounds)                                                |
| **Phone**             | [Phone alerts](#phone-alerts)                                                     |
| **Agent connections** | Connect, repair or disconnect agents, and [Allow and Deny](#allow-and-deny-in-the-notch) |
| **Agent settings**    | [How Claude Code and Codex are set up](#agent-settings)                           |
| **Smart Titles**      | [Titles and summaries written by a model](smart-titles.md). Off by default        |
| **General**           | Open at Login, Open on hover, Keep history open, pull requests, external signals and the waiting-session shortcut |
| **Usage & Costs**     | [Allowances and estimates](#usage-and-costs)                                      |
| **About**             | Version, [updates](install.md#update), feedback and Quit                          |

Right-click an empty part of the island for **Agent connections…**, **Share Counts Only**, **Play Sounds**,
**Open on Hover**, **Open at Login** and **Quit Bellhop**.

To report a bug or suggest something, choose **About → Feedback or Report an Issue**. It opens GitHub
in your browser. Bellhop attaches nothing, and issues are public, so check screenshots for private
details first.

## Appearance

Open **Settings → Appearance** to choose a palette. The preview updates as you change it.

- **Classic**, the default, is black with a colour for each state.
- **Focus** is black with grey dots for everything except **Needs you** and **Error**.
- **Glacier**, **Iris**, **Ember**, **Jade**, **Pearl** and **Dune** are gradients.
- **Custom** lets you make your own gradient.

<p align="center">
  <a href="screens/18-appearance-glacier-sessions.png"><img src="screens/18-appearance-glacier-sessions.png" width="48%" alt="Session list in Glacier, a blue and violet gradient"></a>
  <a href="screens/18-appearance-ember-sessions.png"><img src="screens/18-appearance-ember-sessions.png" width="48%" alt="Session list in Ember, a warm pink and purple gradient"></a><br>
  <em>Glacier and Ember.</em>
</p>

Gradients have a finish and a **Light** level from 10% to 100%:

- **Silk** is the smooth finish in the pictures above.
- [**Mist**](screens/18-appearance-mist-peek.png) is a softer one.
- [**Rim**](screens/18-appearance-rim-no-notch.png) moves a reflection around the edge of the island.
  It holds still with Reduce Motion or Share Counts Only.

**Session detail** sets how much each session row shows: **Brief**, **Standard** or **Detailed**.

**Reset** goes back to Classic. If you turn on Increase Contrast in macOS, the island turns black and
its text gets brighter. Your palette comes back when you turn it off.

## Agent settings

**Settings → Agent settings** shows how Claude Code and Codex are set up: default model and effort,
permissions, subagents, plugins and more. Each value says where it comes from, such as your own file, a
project or managed settings. Pick a folder to see what its project settings change.

Bellhop can change some of these for you. It asks first, changes only that setting, and keeps the
original file and the last three backups. If the file changed while the page was open, Bellhop writes
nothing.

Bellhop can't see Claude Code's managed settings, your shell's environment or flags such as `--model`.
Any of these can override what the page shows.

### Restart to apply

Open sessions keep the settings they started with. After a change, **Restart to apply** lists the ones
that may still use the old setting.

![Restart to apply lists two sessions. Restart is greyed out for the working one and available for the idle one](screens/settings-agents-restart.png)

Click **Restart** and confirm. Only a click or an accessibility press, such as VoiceOver's, can confirm
it. Bellhop asks that session's process to quit, waits for it, and resumes the session in a new Terminal
window. **Anything you typed but didn't send is lost.**

- Only idle sessions can restart. The others say what they're waiting for.
- Restart sessions in VS Code from VS Code.
- Codex sessions can restart only when Bellhop can prove which session the terminal is running. That may
  not be often. Otherwise the row says so and nothing is stopped.
- If a process doesn't quit, Bellhop leaves it alone and tells you.
- If Terminal takes more than 30 seconds, you can click **Resume Again**. You may end up with two windows.

## Share counts only

Before a presentation or screen share, right-click the island and choose **Share Counts Only**, or press
**Command-Shift-P** with the island open. Bellhop then shows only how many sessions are waiting and hides
titles, questions, requests and signals. The count includes pending reviews, because nothing else in this
mode would show them. On a Mac without a notch, right-click the menu bar icon.

It stays on when you restart Bellhop. To turn it off, open the island and click **Restore Details**. The
island closes, and your sessions are back when you open it again.
This only affects what Bellhop itself shows.

## Antigravity CLI

Bellhop shows Antigravity sessions, their commands after they finish, and alerts when they finish or
fail. A session stays **Working** until its background commands and subagents are done.

Answer Antigravity's questions and permission requests in `agy`. Bellhop can't show or answer them, start
or resume Antigravity sessions, list their subagents or change their settings.

## Known limits

- After you approve a permission prompt in the terminal, the session says **Needs you** until that tool
  finishes. Claude Code doesn't tell Bellhop when you approve. When a Codex subagent asked, the session
  says **Pending review** instead.
- Bellhop only sees sessions on this Mac.
- After you rebuild Bellhop from source, macOS may ask for Automation permission again. A
  [local signing identity](../CONTRIBUTING.md#stable-code-signing) prevents that.
- Other agents can report to Bellhop by sending the same messages as `bellhop-hook`
  (see `Sources/BellhopHook/main.swift`).
