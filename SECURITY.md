# Security Policy

## Supported versions

Only the latest release of Bellhop gets security fixes. Check the
[releases page](https://github.com/HMetcalfeW/bellhop/releases) and update before you report, in
case the problem is already fixed.

## Reporting a vulnerability

Report privately, not in a public issue, pull request or discussion:

1. Open the repository's **Security** tab.
2. Choose **Report a vulnerability** (GitHub private vulnerability reporting).
3. Fill in the form. Only the maintainer and GitHub can see it.

Please include:

- the Bellhop version (**Settings → About**) and your macOS version;
- which agent is involved (Claude Code or Codex) and how it was installed;
- what you did, what you expected and what happened, ideally with the smallest steps that
  reproduce it;
- the impact as you see it: what an attacker needs and what they gain;
- any logs or screenshots, with secrets, tokens, phone topics and pairing codes removed.

Do not test against accounts or machines you do not own, and do not include real credentials in a
report.

## What to expect

Bellhop is maintained by one person in their own time, so response is best effort. The aim is to
acknowledge a report within a week, to say whether it is accepted, and to ship a fix in a release
and credit you in the advisory if you want that. Please keep the details private until a fix is
out, or until we have agreed a date to disclose.

## Scope

In scope:

- **Hooks.** The `bellhop-hook` binary and the entries Bellhop adds to `~/.claude/settings.json`
  and `~/.codex/hooks.json`: anything that lets another process or user run code, read session
  data, or change another tool's configuration.
- **Phone relay.** Pairing, the ntfy topic and the signed phone approval flow: anything that
  lets a third party approve a request, read alert contents, or learn a topic. Phone approval
  never auto-allows, and shell commands are never approvable remotely.
- **Release signing and distribution.** The release workflow, the signed and notarized app, the
  Homebrew cask, and anything that would let an unreviewed build be published.
- **Updates.** The update feed and in-app updates (once shipped).
- Handling of local files, sockets and credentials. Bellhop is meant never to read agent
  credentials, so a path that does is a bug.

Out of scope: problems in Claude Code, Codex, ntfy, macOS or Homebrew themselves (report those to
their owners), and issues that need an attacker who already controls your account or has root.
