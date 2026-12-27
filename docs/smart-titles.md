# Smart Titles

Smart Titles lets a model write two things Bellhop would otherwise take from the agent or your first
prompt: a short **title** for a Codex session, and a one-line **summary** of an agent's last message
when it stops. Claude Code names its own sessions, so Bellhop never asks a model to title one. An
agent's question is always shown word for word. It is off until you turn it on in **Settings → Smart
Titles**.

Titles and summaries are marked as written by a model and the original text stays one hover away.
Permissions and plans are never summarised, option labels are never rewritten, and nothing a model
wrote reaches your phone or sits beside Allow or Deny.

## Turning it on

Open **Settings → Smart Titles**. To switch sources, press **Turn On** on the source you want to use.
Press **Turn Off** to return to Off. The **Data & Privacy** page explains what each source receives.

- **Off**: nothing is sent anywhere. Titles come from the agent or your first prompt.
- **Claude API**: Bellhop sends the text below to `api.anthropic.com` with your own API key.
- **On-Device**: Apple's on-device model, through the FoundationModels framework, names sessions on
  this Mac. It needs no key and makes no network connection, and it writes titles only.
- **Custom Command**: Bellhop runs a program you choose, on this Mac, and gives it the text.

For **Claude API**, copy an Anthropic API key and press **Paste Key**. Bellhop reads the clipboard
once, keeps the key in its own Keychain item (service `dev.bellhop.app.smart`) and shows only its
last four characters. It never reads a key from the environment, another app's Keychain item,
Claude Code's login or an `ant` profile. **Remove Key** deletes the item.

With another source selected, press **Turn On** in the Claude API row to use the saved key. If
Claude API is already selected, saving a key pauses requests until you press **Use Key**. The
**Model** page lists Haiku 5.5 (recommended), Sonnet 5.5 and Opus 5.5 with a rough cost per 1,000
titles, the models your key can use, and a Model ID field. **Send Test Request** writes one title
from a made-up prompt and shows it with the time it took, so you can see the setup works before a
real session needs it.

Bellhop calls only `POST /v1/messages` and `GET /v1/models`, and only while Claude API is on. The
model list is asked for when you open the Model page and sends the key and nothing else.

### On-Device

The model is the one behind Apple Intelligence, so it needs macOS 26 or later on a Mac that can run
it, with Apple Intelligence turned on and its model downloaded. It runs on this Mac: Bellhop sends
nothing anywhere, there is no key, and the only text it handles is what the table below lists for a
title. Its **Model** row reads "Apple on-device model"; there is nothing to pick. Apple changes the
model with macOS updates, so titles can read differently after one.

**It names sessions only.** On-Device never writes the one-line summary of an agent's last message,
so a finished turn shows the agent's own words. In testing its titles were good, while about a third
of its turn lines were wrong or misleading, and a wrong status line is worse than none.

Bellhop asks the system for the model's status each time it is about to send a request and when you
open the page, so there is nothing to refresh: when a download finishes or you turn Apple
Intelligence on, the next prompt is titled. The row says why it cannot write a title now:

| Row says | Meaning |
|---|---|
| Apple Intelligence · titles only · stays on this Mac | Ready |
| Apple Intelligence is off | Turn it on in System Settings; amber while On-Device is chosen |
| Model not ready | The model is still downloading; amber while chosen |
| This Mac is not eligible, Needs macOS 26, Not available in this build | It cannot run here. The row is dimmed and skipped by the click and the arrow keys unless a setting carried from another Mac already chose it |

A reply that talks instead of naming the session ("Sure! Here's a title: …", "I can't…", "Title: …")
is rejected, and so is any title over 60 characters or 8 words. **Send Test Request** says which:
"Answer wasn't a title" or "Answer over 60 characters or 8 words".

## What gets sent

Only the live events of a session trigger work; restoring sessions at launch never does.

| Sent | Size |
|---|---|
| Your first prompt, to name a Codex session | up to 600 characters |
| Your latest prompt, to rename one | up to 300 |
| The current Smart Title, when updating it with Claude API or Custom Command | up to 60 characters |
| The agent's last message when it stops, to summarise it (Claude API and Custom Command; never On-Device) | up to 1,200, code blocks removed |

Never sent: tool output, files, plans, and code blocks in the agent's messages. Code in your prompts,
including fenced blocks, and inline code in the agent's messages can be sent. Text that looks like a
secret (an API key, a token, a private key) is not sent at all and the request is skipped. Protected
paths (`.env`, `.ssh`, keys) are replaced with `[path]`. After that, the provider's own terms apply to what it
receives: Bellhop cannot control retention at Anthropic, and text sent to a command is handled by
that command. With On-Device the text stays on this Mac.

## Limits and failures

Two requests run at once (one for On-Device, where **Send Test Request** takes that slot like any
request) and at most eight wait, newest first for the same session. Bellhop sends at most 500 requests a day (counted since local midnight, shown as **Today**).
Three failures in a row, on any task, pause requests for five minutes; a successful request or a
passing **Send Test Request** ends the run, and a failed test counts toward it. A key that is
rejected, a model that is not found or cannot take the request, or a command that is missing or not
executable stops requests until you fix it: paste a new key, pick another model or command, or pass
**Send Test Request**. So does refusing Bellhop access to its key in Keychain: after that the key is read
again only by **Send Test Request**, after a settings change or after Bellhop restarts. A request that can't
read the key, as when Keychain is locked, or finds no usable key there, isn't sent and doesn't count toward
today. The root row shows what stopped, with a dot (amber needs you, red stopped). While paused it says
"Not responding", or "Couldn’t read Keychain key" when that is the cause. A pause for an unreadable key
ends early, as soon as Bellhop can read the key, for example when a test or the Model page reads it. A
skipped request is not a failure. A model that is busy, or an On-Device model that is rate limited, counts
as a failure and meets the same pause.

A Custom Command that handles titles but not turn lines (or the reverse) loses only the task it
fails. After three runs of that task that exit non-zero or return an `error`, with a request of the
other task having worked since the first of them, Bellhop stops sending that task and the row reads
"· titles only" or "· turn lines only". The other task's failures in between do not undo that, so a
sequence such as turn line fails, title works, turn line fails, title fails, turn line fails stops
the turn lines and also pauses everything for five minutes. A command that fails both tasks and
never works at all, such as one whose model is not running, is never stopped this way: it only
pauses. Timeouts and a missing file are not "the command said no" and never stop a task.

Those counts belong to one version of the command and to one run of failures. They start over when
a pause begins, when a hard stop or a passing **Send Test Request** ends the run, and when the
file changes. A test is not a request of the other task, so it never counts as that task working
and does not lift a stop. A stop ends when the file at the chosen path changes (a link and the file
behind it are both watched, and the file is checked before each send, when the page opens and when
a test runs), when you change the provider or any setting, or when Bellhop restarts.
A task that is stopped sends nothing and uses none of the day's 500.

## What is stored

`smart-titles.json` in Bellhop's Application Support folder (mode 0600) holds titles and the day's
request count, never prompts or keys. Entries older than 14 days are dropped. Choosing **Off** clears
every smart title and summary and deletes the file. Summaries are kept in memory only.

## Custom command

Use **Choose…** to save an executable file, then press **Turn On** to activate it. To replace an
active command, use **Change…** to save its replacement. The current command stays active until
you press **Use New Command**.

Bellhop runs the executable directly by absolute path, with no shell or arguments, a fresh temporary
working directory, and an environment of only `PATH` (`/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`),
`HOME`, `TMPDIR`, `LANG`, `LC_ALL`, `LC_CTYPE` (the last three when set) and `BELLHOP_CLASSIFIER=1`.
The file is checked at every run. It runs as you, so only choose a program you trust. The **Model**
field is optional text passed to it as `model`.

**Request.** One JSON object on stdin, then end of file:

```json
{
  "bellhop_classifier": 1,
  "task": "title",
  "agent": "claude",
  "model": "llama3.2",
  "instructions": "<the instructions Bellhop would give Claude for this task>",
  "limits": { "max_chars": 60, "max_words": 8 },
  "input": {
    "first_prompt": "can you look at why the island takes a moment to open when I hover",
    "latest_prompt": "also make the close animation match",
    "current_title": "Speed up island hover open"
  }
}
```

A turn-line request has `"task": "turn_summary"`, `"limits": { "max_chars": 120 }` and an `input` of
`kind` (`"last_message"`) and `text`: the end of the agent's last message, code blocks removed and
cut to 1,200 characters. A command that does not handle a task returns an empty `text` for it, or
exits non-zero; see the stop described under Limits and failures. Sessions the command itself starts
(`BELLHOP_CLASSIFIER=1`) are never titled or summarised.

| Key | Meaning |
|---|---|
| `bellhop_classifier` | The contract version, the integer 1. A command that does not know it exits non-zero. |
| `task` | `"title"` or `"turn_summary"`. A command that does not handle a task returns an empty `text` (no result, not an error) or exits non-zero. |
| `agent` | `"claude"` or `"codex"`. |
| `model` | The Model field; absent when it is empty. |
| `instructions` | The prompt Bellhop would give Claude. A command may use it or its own. |
| `limits` | What Bellhop accepts. Longer replies are rejected. |
| `input` | The task's data after the privacy pipeline. `latest_prompt`, `current_title` and `options` are absent when there is nothing to send. |

New keys may be added within version 1, so ignore keys you do not know.

**Reply.** One JSON object on stdout and exit status 0:

```json
{ "text": "Speed up island hover open" }
```

`text` is a string; empty means no result and is not an error. An optional `error` string makes the
run a failure, and its first 60 characters are shown next to Send Test Request only. Any non-zero
exit, stdout that is not one JSON object with a string `text`, more than 16 KB on stdout, or no exit
within 20 seconds is a failure. stderr is discarded. Bellhop checks `text` as it checks a model's
reply.

### Example: a local Ollama model

This needs `curl` and `jq`. It has not been run against a live Ollama here, only syntax-checked, so
treat it as a starting point.

```sh
#!/bin/sh
# Bellhop classifier: a local Ollama model. chmod +x, then choose it in Settings > Smart Titles.
set -eu
req=$(cat)
body=$(printf '%s' "$req" | jq '{
  model: (.model // "llama3.2"),
  stream: false,
  format: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
  messages: [
    { role: "system", content: (.instructions + "\nReply as JSON: {\"text\": \"...\"}") },
    { role: "user", content: (.input | tojson) }
  ]
}')
curl -sS --max-time 15 http://127.0.0.1:11434/api/chat -d "$body" | jq -c '.message.content | fromjson | { text: .text }'
```
