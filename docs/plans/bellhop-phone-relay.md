# Bellhop: phone alerts and remote approve/deny (the phone relay)

Security design and build plan. Builds **after** `docs/plans/bellhop-codex-and-hardening.md` and
`docs/plans/bellhop-sound-settings.md` have landed; it reuses their types (`SoundMoment`,
`SoundAgent.bucket`, the settings routes, `Paths.support`, `TestEnv`) and edits files they wrote
only in the last package. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds every builder:
stage only, never commit, no files outside the package, positive and negative tests.

Every decision in the original plan is made, and it had no `needs Hunter` items. The only human
actions are the physical one-time setup steps in section 9.

**Re-planned on 2026-12-06 after #32 (main `7bd7f37`).** Pairing, alert delivery, the owner of the
Keychain record and the Phone settings page merged as `PhonePairing`, `PhoneNotifications` and the
`PhoneSettings*` files. WP-R6 is now the approval path only, and WP-R7 is the "Approve from phone"
switch. Section 5.1 records what merged, what it changes and what was decided; where an older
section disagrees with 5.1, 5.1 wins. Its one `needs Hunter` item (H1) is resolved: spikes S2
and S5 ran on 2026-12-07, and their results and the two design changes they force (a local answer
does not end the hook, so the coordinator must end the request; Codex's own prompt is hidden
while a hook holds) are recorded under WP-R0 and in WP-R7.

## 0. Summary

- **Alerts:** ntfy push (stock iOS and Android apps), with lock-screen text that says only
  "Claude needs you". Details are end-to-end encrypted and readable only on the paired phone.
- **Replies:** approve or deny only, from a small static web page ("Bellhop Remote") that holds a
  signing key on the phone. The Mac verifies an ECDSA signature bound to the exact request. The
  relay can drop or delay messages; it cannot forge, alter or replay a decision.
- **Posture:** alerts on once paired; remote approval off until switched on per agent; shell
  commands are never remotely approvable in v1 (answer on the Mac); nothing is ever auto-allowed.
- **Dropped:** iMessage (both directions), ntfy action buttons, free-text replies, Stop-hook
  injection, tmux send-keys.
- **The lead's proposal, challenged:** the "ntfy action button carries a MAC" idea is not
  end-to-end authenticated. The button's URL, headers and body are part of the notification, so
  the relay (and on ntfy.sh, Google FCM and Apple APNs) sees the exact bytes that mean "approve"
  and can post them itself. The stock ntfy app holds no secret. Section 3.2 replaces it.

## 1. Facts this design rests on

Each fact carries its source. "Binary" means read-only `strings`/byte-context inspection.
Unverified facts have a spike (WP-R0) and a fallback; the design is safe whichever way they fall.

### 1.1 Claude Code hooks (docs fetched 2026-12-05; binary `~/.local/share/claude/versions/2.1.337`)

| # | Fact | Source | Status |
|---|---|---|---|
| C1 | `PermissionRequest` input: `session_id`, `cwd`, `permission_mode`, `tool_name`, `tool_input`, optional `permission_suggestions`; no `tool_use_id`. | https://code.claude.com/docs/en/hooks#permissionrequest | verified |
| C2 | Output: `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"\|"deny", …}}}`. `allow` may add `updatedInput`, `updatedPermissions`; `deny` may add `message`, `interrupt`. | same page; binary string `hookEventName:H("PermissionRequest"),decision:ct([u({behavior:H("allow"),updatedInput:…}),u({behavior:H("deny"),message:…,interrupt:…})])` | verified twice |
| C3 | Exit code 2 is not a decision on this event. Exit 0 with no output means "no decision": the normal permission flow continues. A hook cannot approve what a deny rule refuses. | same page ("Not read as a decision"; "The hook can't approve what a deny rule refuses") | verified |
| C4 | In an interactive session the terminal prompt is shown **while** the hook runs; the first to decide wins. | docs: "the hooks run alongside your host, and whichever decides first applies" (stated for `--permission-prompt-tool`/`canUseTool`); binary @357956692: the interactive handler starts `s.runHooks(…)` inside an un-awaited `(async()=>{…})()` and applies its result only `if(!z\|\|!_())return` (a claim-once guard) | verified in the binary and **on device** (spike S2, Claude Code 2.1.337, 2026-12-07): the prompt stayed visible for the whole 20 s hook, the hook's `allow` then ran the command with no keypress and the pane read "Allowed by PermissionRequest hook". The 300 s wait stands. **Correction:** answering at the prompt does not signal or kill the hook. It runs to its own end under Claude, its late `allow` is ignored, and the turn is not blocked (3.7, WP-R7). |
| C5 | Command hooks default to a 600 s timeout; a timed-out hook is cancelled and its output discarded, "so on most events a timed-out hook renders no decision". No maximum is documented. | https://code.claude.com/docs/en/hooks (hook handler fields, `timeout`) | verified |
| C6 | Matching hooks for one event run in parallel. | same page ("its matching hooks run in parallel") | verified |
| C7 | `Notification` with `notification_type: "permission_prompt"` fires only after the prompt has waited about six seconds; Notification hooks cannot block. | same page (#notification) | verified |
| C8 | `Stop`: `{"decision":"block","reason":"…"}` continues the turn; input has `stop_hook_active`; Claude Code overrides after 8 consecutive continuations (`CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`). | same page (#stop); binary string `A hook blocked the turn from ending ${e} consecutive times` | verified (not used: section 3.9) |
| C9 | Async hooks cannot return decisions. | same page (#run-hooks-in-the-background) | verified |
| C10 | Some asks never consult hooks for an allow (`personOnly`, tools with `requiresUserInteraction`). | binary @357945018 (`runHooks`: `!U.updatedInput&&e.requiresUserInteraction?.()` returns null) | verified in the binary |

### 1.2 Codex hooks (bundled `codex`, VS Code extension 26.1201.41126; captured payloads in `ws-codex/hook.d/`)

| # | Fact | Source | Status |
|---|---|---|---|
| X1 | `PermissionRequest` payload: `session_id`, `turn_id`, `cwd`, `permission_mode`, `tool_name`, `tool_input`. | `ws-codex/hook.d/115447-35099-PermissionRequest.json` | verified |
| X2 | Output schema `PermissionRequestDecisionWire`: `behavior` is `allow` or `deny`; `message` allowed; `updatedInput`, `updatedPermissions` and `interrupt: true` make the hook **fail closed**. | binary @226216755 (embedded JSON schema: "PermissionRequest hooks currently fail closed if this field is present") | verified |
| X3 | `continue:false`, `suppressOutput`, `stopReason` are rejected on PermissionRequest; a deny surfaces as "PermissionRequest hook denied approval". | binary @226208606-226209748 | verified |
| X4 | `Stop` accepts `decision:block` with a non-empty `reason`; `stop_hook_active` is in the payload. | binary string "hook returned decision:block without a non-empty reason"; `hook.d/115453-35171-Stop.json` | verified (not used) |
| X5 | Interactive Codex (CLI 0.174.0, spike S5, 2026-12-07): `allow` runs the command with no click; `deny` with a message shows "Blocked by hook"; a hook that outlives its timeout is killed (SIGKILL) after "hook timed out after 60s", then Codex shows its own prompt; empty stdout with exit 0 gives Codex's own prompt within 1 s with no error. **Codex's own approval prompt is hidden while the hook runs** (the pane shows "Running hook"), so it cannot be answered at the terminal until the hook ends. In `hooks.json` the timeout key is `timeout`; the longer spelling that `hooks/list` reports it back as (`timeoutSec`) is silently ignored in the file, leaving the 600 s default. | spike S5 | verified on device. The Codex switch is offered (3.10); the 120 s wait stands; a return to the Mac must end the hold (WP-R7). |

### 1.3 ntfy (docs.ntfy.sh and the `binwiederhier/ntfy` repo at `main`, fetched 2026-12-05)

| # | Fact | Source | Status |
|---|---|---|---|
| N1 | A topic name is the only secret on an open server: "the topic is essentially a password". Names are `[A-Za-z0-9_-]`, up to 64 characters. | https://docs.ntfy.sh/publish/ | verified |
| N2 | No end-to-end encryption exists in the stock apps or protocol. | no mention in `docs/publish.md`, `docs/config.md`, `docs/faq.md`, `docs/known-issues.md`; privacy page: "Message metadata and content may be transmitted through Google's FCM infrastructure" (https://docs.ntfy.sh/privacy/) | verified by absence |
| N3 | On ntfy.sh, iOS delivery is server -> Firebase -> APNs with the message content. Self-hosted servers send ntfy.sh only a poll request: "contains only the message ID (in the `X-Poll-ID` header), and the SHA256 checksum of the topic URL"; the phone then fetches the content from the self-hosted server. Without `upstream-base-url`, iOS delivery "can take hours". | `docs/config.md:1660-1695` (iOS instant notifications) | verified |
| N4 | Action buttons: at most three; `view` and `http` are listed for Android, iOS and web; `http` sends method, headers and body **from the phone**; the whole action definition travels inside the notification. | `docs/publish.md:1161-1185`, `:1515`, `:2048` | verified (not used: section 3.2) |
| N5 | Click action (tap opens a URL) is supported on iOS. Updating and deleting delivered notifications is **not** supported on iOS. | `docs/publish.md:769`, `:3848` | verified |
| N6 | Limits: message 4,096 bytes; title 1 KB; default 60-request burst then one per 5 s; ntfy.sh allows 250 messages a day per visitor; messages are cached 12 hours; 30 open subscriptions per visitor. | `docs/publish.md:4943-4965` (Limitations) | verified |
| N7 | Subscribe by HTTP JSON stream (`/<topic>/json`), `poll=1` to read the cache and close, `since=<id\|duration>` to replay; events `open`, `keepalive`, `message`. | https://docs.ntfy.sh/subscribe/api/ | verified |
| N8 | Auth: bearer access tokens (`tk_…`), `auth-default-access: deny-all`, per-topic ACLs; self-hostable. | https://docs.ntfy.sh/config/ (access control), https://docs.ntfy.sh/publish/ (authentication) | verified |
| N9 | The server answers cross-origin requests: `Access-Control-Allow-Origin` defaults to `*`, methods `GET, PUT, POST, PATCH, DELETE`, headers `*`. | `server/config.go:370`, `server/server.go:2123-2125` | verified in source; ntfy.sh's live config **unverified**: spike S3 |
| N10 | iOS: a tapped notification opens the click URL in the default browser with its `#fragment` intact, and that browser shares storage with the one that scanned the QR. | none | **unverified**: spike S1. Fallback: the page's "pending requests" list, opened from a bookmark (section 3.6). |
| N11 | iOS: the ntfy app accepts an `ntfy://<host>/<topic>` subscribe link (documented for Android only). | https://docs.ntfy.sh/subscribe/phone/ | **unverified**: spike S1. Fallback: the page's "Copy topic" button. |

### 1.4 Alternatives

| Option | Finding | Verdict |
|---|---|---|
| iMessage via Messages.app | A message to your own handle is a sent message on every device; whether the phone alerts is unverified. Needs Automation control of Messages (which can message anyone as you). Text lands in iCloud Messages history indefinitely. Replies need Full Disk Access to read `chat.db`. No Android. | **Dropped entirely** (architect decided: because the alert half is unverified and over-privileged, the reply half is unacceptable, and ntfy covers both platforms). |
| Pushover | Proprietary hosted service, paid per platform, 10,000 messages a month, one supplementary URL, no HTTP action buttons, acknowledgement only for emergency priority through a public callback or receipt polling (https://pushover.net/api). | Not chosen: closed, paid, and no better reply path. |
| Bark | iOS only; self-hostable server; pushes can be AES-encrypted with a key set in the app so "the push content will not be obtained or leaked by Bark server and Apple APNs server" (`Finb/Bark` `docs/en-us/encryption.md`). | Better lock-screen confidentiality than ntfy, but iOS only and no reply path. Not chosen; the `AlertTransport` seam (section 4) leaves room for it. |
| First-party iOS app + APNs | Needs a paid developer account and a push relay per OSS distributor. | Rejected, as the lead said. |
| Web Push straight from the Mac | Encrypted by design, but on iOS it needs a Home Screen web app and still needs a mailbox for replies. | Not chosen: more moving parts than ntfy plus a page, and more unverified iOS behaviour. |
| Claude Code Remote Control | Runs the session locally and lets claude.ai/code or the Claude mobile app drive it: messages, files, forwarded permission prompts and `AskUserQuestion`, plus its own mobile push ("Push when actions required"). Outbound HTTPS only. Needs a claude.ai subscription (no API keys) and is per session unless "Enable Remote Control for all sessions" is on (https://code.claude.com/docs/en/remote-control). | **The answer for free-text replies to Claude.** Bellhop does not duplicate it. It does not cover Codex, API-key users, or sessions where it is off; Bellhop's alerts and approve/deny cover those. |

## 2. Threat model

### 2.1 Assets

| Asset | Why it matters |
|---|---|
| A1 The decision returned to an agent | An unauthorised "allow" runs a command or writes a file on the Mac. This is the asset everything else protects. |
| A2 Session content | Commands, paths, prompts and output often contain secrets and private work. |
| A3 Pairing material | The pairing secret `S`, the phone's private key, the topic names. |
| A4 The agents' normal behaviour | Bellhop must not slow, hang or change Claude or Codex when the relay is off, broken or under attack. |
| A5 The user's attention | Notification floods and misleading prompts. |
| A6 Relay posture | Whether approval is on, for what, to which server. |

### 2.2 Actors

| Actor | Capability assumed |
|---|---|
| T1 Relay operator (ntfy.sh, or anyone who compromises it), plus Google FCM and Apple APNs | Reads, drops, delays, reorders, replays and injects any message on any topic. Sees IP addresses and timing. |
| T2 Network attacker | Same as T1 minus content, while TLS holds. |
| T3 Someone who learns a topic or the whole QR | From a screenshot, screen share, log, backup or shoulder-surf. |
| T4 A malicious repository or web page | Prompt-injects the agent so that it *asks* for a dangerous action and words it innocently. |
| T5 A compromised or misbehaving agent | Runs arbitrary commands as the user inside whatever the user has approved; can run `bellhop-hook` itself and write to Bellhop's sockets. |
| T6 Another local process as the same user | Can read `defaults`, write to `~/Library/Application Support/Bellhop`, connect to 0600 sockets. Cannot read a Keychain item owned by Bellhop without a system prompt. |
| T7 Another local user | Blocked by file modes; no access to the user's Keychain. |
| T8 Phone thief or borrower | Holds the phone, locked or unlocked. |
| T9 Whoever controls the Remote page's host | Can serve different JavaScript to the phone. |

Out of scope: root on the Mac, malware already running as the user with code injection into
Bellhop (it can already edit `~/.claude/settings.json` and approve everything), and a compromised
phone OS or browser.

### 2.3 Trust boundaries

1. Agent process -> `bellhop-hook` (stdin JSON is attacker-influenced data: T4, T5).
2. `bellhop-hook` -> Bellhop app (two Unix sockets, same user).
3. Bellhop app -> relay (HTTPS; everything past this point is hostile: T1).
4. Relay -> ntfy phone app (through FCM/APNs on ntfy.sh).
5. Relay <-> Remote page in the phone browser (HTTPS, CORS).
6. Remote page's host -> phone browser (the code that holds the key: T9).
7. Mac screen -> phone camera (the QR; the only channel the relay never sees).

### 2.4 STRIDE per component

S spoofing, T tampering, R repudiation, I information disclosure, D denial of service,
E elevation of privilege. "->" gives the control and where it is specified.

**`bellhop-hook` fast path (every event; unchanged)**
- T/E: output changing agent behaviour -> still exits 0 with empty stdout for every event,
  including `PermissionRequest`; a test asserts it (3.7).
- D: hanging the agent -> existing 3 s alarm and 5 s hook timeout, untouched.
- S: T5 forging events -> they only move the island and can raise alerts, which are rate-limited
  (3.8). A forged event can never produce a decision, because decisions only travel back down
  the connection that asked (below).

**`bellhop-hook await` (new; `PermissionRequest` only; installed only when approval is on)**
- S: a fake app answering "allow" on the socket path while Bellhop is not running -> the waiter
  checks the peer's uid and executable path before believing any answer (3.7). The kernel's
  `LOCAL_PEERPID` and `LOCAL_PEERTOKEN` name whoever called `listen()`, not whoever calls
  `accept()`, so a same-user process can listen, fork, and `exec` the expected binary in the
  parent while the child answers: pid, path, uid and pid version all pass. The waiter therefore
  also requires that the only process holding a listening socket bound to `decide.sock` is the
  token's process (checked before the request is sent and again before the reply is believed),
  that the token is unchanged by the lookup, and that nothing follows the reply line.
  This stops impersonation by a stale socket, another user, and the exec trick. A same-user
  process can already edit the agent's hook config, so same-user malware stays out of scope (2.2).
- T/E: emitting more than a bare allow or deny -> the output is one of two fixed byte strings;
  never `updatedInput`, `updatedPermissions` or `interrupt` (3.7).
- D: hanging the agent -> the local prompt stays live while the hook waits (C4); hard self-alarm;
  Claude cancels at the entry's timeout (C5); every failure path prints nothing (3.7).
- I: none; it logs nothing and writes no files.

**Event socket `bellhop.sock` (existing)**
- S/T: T6 or T5 writes fake events -> display and alert spam only; rate limits (3.8).
- I: mode 0600 in a 0700 directory; other users (T7) are excluded.

**Decision socket `decide.sock` (new)**
- S: fake requests from T5/T6 -> each request's answer goes only to its own connection, so a
  fake request cannot yield a decision for a real one. It can only cause an alert; rate limits.
- T: none across connections; one request, one reply line, then close.
- D: many connections -> at most 8 concurrent waiters, then "none" (3.7).
- E: the app checks the peer uid (3.7).

**Relay coordinator and policy (in the app)**
- S: forged reply -> ECDSA P-256 verification against the pinned phone key (3.5).
- T: reply moved to another request or session, or a changed command -> the signature covers
  request id, decision, session id, a SHA-256 of the exact tool input, and the expiry (3.5).
- R: -> append-only audit log (3.11).
- I: secrets in alerts -> lock-screen text never contains session content; details are
  encrypted; requests containing a detected secret are never sent (3.4).
- D: reply floods, relay down, stream stalls -> parser limits, flood cut-out, 5 s publish
  timeout, always fall through to the local prompt (3.5, 3.8).
- E: approving more than intended -> category policy, project containment, no remote
  shell, show-all-or-nothing (3.8).

**Keychain item (pairing and posture)**
- T: T6 flipping approval on or repointing the server with `defaults write` -> posture is not in
  defaults; it lives in the Keychain item (3.3).
- I: T6/T7 reading `S` -> login Keychain ACL bound to Bellhop's code signature; `S` is never in
  defaults, files, logs, argv or environment.

**Relay server, FCM, APNs (T1)**
- S/T: forge or alter a decision -> impossible without the phone's private key (3.5).
- Replay: -> every request id is single-use and expires on the Mac's own clock (3.5).
- I: reads alert text -> the text is "Claude needs you" (3.4). Reads details -> AES-256-GCM
  ciphertext only. Learns timing, IPs, message counts and that this is Bellhop -> **accepted**
  (section 10).
- D: drops or delays everything -> the agent falls through to its local prompt; alerts are
  best-effort. **Accepted.**

**ntfy phone app**
- I: lock-screen and notification history -> generic text only.
- S: anyone who learns the alert topic can send fake "needs you" pushes -> they carry no
  authority; the Remote page only shows requests that decrypt under `K_enc`.

**Remote page and its host (T9)**
- T/E: malicious JavaScript uses the key to sign approvals -> the host is the same party that
  ships the Bellhop binary, so no new trusted party; the page is two static files with a strict
  CSP and no third-party code; the key is non-extractable so it cannot be copied off the phone;
  the URL is pinned in the Keychain item and self-hosters can point at their own copy. Residual
  risk 2 in section 10.
- I: the pairing secret travels in the URL fragment, which browsers do not send to the host; the
  page erases it from the address bar and history at once (3.3).

**Phone (T8)**
- Locked: lock screen shows no content; opening the page needs an unlocked browser.
- Unlocked: can approve pending, policy-eligible requests until unpaired from the Mac. Residual
  risk 3 in section 10.

**Pairing QR (T3)**
- I: QR capture -> shown for at most 120 s, only inside the pairing sheet, window excluded from
  capture, never written to disk, never in snapshots. After pairing completes, a captured QR
  cannot approve anything: approvals need the phone's private key, which was never in the QR
  (3.3). It still exposes alert details until re-pairing.
- S: a second device pairing from a captured QR in the 120 s window -> six-digit comparison code
  confirmed on the Mac; a second hello aborts pairing (3.3).

**Audit log**
- I: -> no commands, paths, prompts, topics, keys or signatures (3.11). T/R by T6 is out of
  scope (same-user write access).

**OSS distribution**
- No shared secret, server credential or topic in the repo or the binary. Every install
  generates its own `S` and pins its own phone key. The default server (ntfy.sh, anonymous) and
  default page URL are public constants a user can change.

### 2.5 The named threats, in one line each

| Threat | Outcome under this design |
|---|---|
| Relay reads messages | Sees "Claude needs you" and ciphertext. |
| Relay forges or alters a decision | Fails signature verification; audited; five failures cancel the request. |
| Topic leaks | Attacker can read ciphertext and send junk; junk is ignored or cut off as a flood. |
| QR leaks after pairing | Attacker can decrypt request details until re-pairing; cannot approve. |
| Replay | A request id is consumed by its first valid reply and dies at expiry. |
| Phishing-style approval | No remote shell; network off by default; project containment; full text or no remote approval; risk label on the page; rate limit. Residual risk 1. |
| Lost or stolen phone | Unpair on the Mac kills it instantly; exposure is limited to pending eligible requests. |
| Local user or process | 0600/0700 files, peer checks, posture and secrets in the Keychain. |
| Compromised agent forging events | Alerts only, rate-limited; cannot obtain a decision for a real request. |
| Notification flood | Token buckets, coalescing, daily cap. |
| Hook hanging Claude | Fast path untouched; waiter is bounded three ways and the local prompt stays live. |
| Secrets in notification text | Never in clear text; a detected secret makes the request Mac-only. |
| OSS distribution | Independent pairing per install; nothing shared. |

## 3. Design

### 3.1 Channel and defaults

architect decided: **ntfy is the only push channel in v1, default server `https://ntfy.sh`,
anonymous**, because it is open source, free, on both platforms, self-hostable, and its weakness
(no encryption, N2) is covered by keeping content out of the push and putting authority in a
signature the relay never holds.

| Setting | Default | Stored in |
|---|---|---|
| Phone relay | off until paired | Keychain item |
| Server | `https://ntfy.sh` (must be `https`) | Keychain item |
| Access token (self-hosted, optional) | none | Keychain item |
| Remote page URL | `https://hmetcalfew.github.io/bellhop/remote/` | Keychain item |
| Alerts per agent x moment | attention on, error on, finished on | Keychain item |
| Alert only when away | on | Keychain item |
| Away threshold | 3 minutes idle, or screen locked, or display asleep | Keychain item |
| Session name on lock screen | off | Keychain item |
| Remote approval, per agent | off | Keychain item |
| Categories when approval is on | edits inside the project: on; reads inside the project: on; network (`WebFetch`, `WebSearch`): off; no shell switch; MCP tools are never remote | Keychain item |
| Paused (kill switch) | false | Keychain item |

Nothing about the relay is stored in `UserDefaults` or a file (2.4, Keychain item).

### 3.2 Why replies do not use ntfy action buttons

An `http` action is a URL, headers and body stored in the notification (N4). Any token or MAC in
it is visible to T1 before the user sees it. The stock app adds nothing secret when the button
is tapped. So a button-borne MAC authenticates "the Mac created this button", not "the user
tapped it". architect decided: **no action buttons; decisions are signed in the phone's browser
by a key the relay never sees**, because that is the only way to authenticate replies end to
end without shipping a native app.

### 3.3 Pairing

**Keys (all generated on the Mac with CryptoKit).**

- `S` = 32 random bytes (`SymmetricKey(size: .bits256)`).
- Everything else is `HKDF<SHA256>.deriveKey(inputKeyMaterial: S, salt: "bellhop-relay-v1",
  info: <label>, outputByteCount: n)`:

| Label | Bytes | Use |
|---|---|---|
| `pid` | 8 | Pairing id, 16 hex characters. Not secret. |
| `topic-alert` | 20 | Topic the ntfy app subscribes to. Name = `"bh"` + lowercase RFC 4648 base32, no padding (34 characters). |
| `topic-data` | 20 | Mac -> page: encrypted request details and acknowledgements. Nobody subscribes in the ntfy app, so it never notifies. |
| `topic-reply` | 20 | Page -> Mac: hello and signed replies. |
| `enc` | 32 | `K_enc`, AES-256-GCM, Mac -> page. |
| `ack` | 32 | `K_ack`, HMAC-SHA256, Mac -> page acknowledgements. |

- The phone generates an ECDSA P-256 key pair in the page with WebCrypto, `extractable: false`,
  and keeps the `CryptoKey` in IndexedDB. The Mac stores only the public key (X9.63, 65 bytes).

architect decided: **asymmetric reply authentication**, because then neither a leaked QR, nor
the Mac's Keychain contents, nor the relay can produce an approval; only the paired browser can.

**The QR** encodes one URL, about 110 characters:

```
<page URL>#v=1&s=<base64url(S)>[&u=<server URL>][&t=<access token>]
```

`u` and `t` appear only when they differ from the defaults. The fragment is never sent to the
page's host. It is rendered with `CIQRCodeGenerator` into the pairing sheet in the island.

**Flow.**

1. User chooses Settings > Phone > Pair. The Mac generates `S` and a 32-byte nonce `nMac`, holds
   both **in memory only**, subscribes to `topic-reply`, posts a **commitment** to `topic-data`
   (below), and shows the QR. While the QR is visible the panel's
   `sharingType` is `.none`. The sheet closes itself after 120 s; closing discards `S`.
2. The phone's camera opens the URL. The page derives the keys and topic names, generates the
   key pair, and immediately calls `history.replaceState` to remove the fragment. Nothing is
   stored yet: the keys stay in memory until step 5. If a record for the same `pid` already
   exists the page stops with "This Mac is already paired. Remove it first" and never overwrites it.
3. **Commit, hello, reveal.** The six-digit code must not be something either side can search
   for, because whoever holds the QR (and controls the relay) knows every key the Mac and the
   page use to talk. So neither side chooses its half after seeing the other's:
   - The Mac, at step 1, posts a commitment box (kind `commit`, bare box on `topic-data`):
     `{"c":hex(SHA256("bellhop-commit-v1" || nMac))}`.
   - The page reads exactly one commitment from `topic-data` (none: it waits and offers
     "Try again"; more than one distinct value: it stops with "More than one Mac answered").
     It then posts its hello to `topic-reply` with a fresh 32-byte `nPhone`:
     `{"v":1,"t":"hello","p":<pid>,"box":<AES-GCM(K_enc, {"n":<base64url nPhone>,"pub":<base64url X9.63>}, aad "bellhop-v1|<pid>|hello")>}`.
   - The Mac, on the first valid hello, posts the reveal (kind `reveal`, bare box on `topic-data`):
     `{"n":<base64url nMac>}`. The page checks `SHA256("bellhop-commit-v1" || nMac)` against the
     commitment it saw first and stops with "did not check out" on any mismatch.
4. Both sides compute the code from the four values: the first four bytes, big-endian, of
   `SHA256("bellhop-sas-v2" || nMac || nPhone || pub)`, modulo 1,000,000, zero-padded. The page
   shows it and two buttons, "They match" and "They differ". The Mac shows "Does your phone show
   576 511?" with Confirm and Cancel. **The page stores the pairing record only after "They
   match"** (a `put` that cannot replace an existing `pid`).
   **No retry after the hello.** Once the page has sent its hello, the relay knows its key and
   nonce. If the reveal never comes and the person were offered "try again" with the same values,
   an attacker who withheld it could by then have searched for a commitment that makes both codes
   agree. So after the hello any failure ends pairing ("Pairing interrupted. Start again from
   your Mac."), the page wipes its nonce and key, and the next attempt is a new QR, a new key pair
   and a new nonce. Only the wait for the commitment may be retried, and a second, different
   commitment for the same QR ends pairing too.
5. On Confirm the Mac writes the Keychain item and sends a test alert. A second, different hello
   before Confirm aborts pairing with "More than one device answered. Start again." Cancel or
   timeout discards `S` and `nMac`.
6. The page then shows two steps: install ntfy; "Subscribe in ntfy" (an `ntfy://` link) with a
   "Copy topic" fallback (N11).

**Storage.** One generic-password item in the login Keychain: service `dev.bellhop.app.relay`,
account `pairing`, value = JSON `RelayConfig` (`S`, phone public key, and every setting in 3.1).
The app reads it once at launch and after each of its own writes, and holds it in memory, so a
locked screen never blocks a read. Unit tests use an in-memory `SecretStore`; no test touches a
Keychain. The item is written with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and no iCloud
sync. On the file-based login keychain that accessibility class has limited effect; the
data-protection keychain (`kSecUseDataProtectionKeychain`) would enforce it but needs entitlements
an ad-hoc build lacks. Accepted residual (section 10, item 8).

**Manual pairing (alerts only).** If the page host is unreachable, the sheet's "Set up by hand"
shows the server and alert topic as text. No phone key exists, so approval stays unavailable.

**Re-pair** rotates `S`, every topic and the phone key. **Unpair** deletes the Keychain item,
answers every waiter "none", removes the `await` hook entries, and wipes memory. Old topics on
the relay die with its 12-hour cache (N6).

### 3.4 What is sent, and the content policy

**Alert (clear text; visible to T1, on the lock screen and in notification history).**
Published as ntfy JSON to the server root:

```json
{"topic":"<topic-alert>","title":"Bellhop","message":"Claude needs you","priority":4,
 "click":"<page URL>#r=<rid>"}
```

- `message` is exactly one of: `<Agent> needs you`, `<Agent> finished`, `<Agent> hit an error`,
  `<Agent> needs you at the Mac`, or `<n> sessions need you` (coalesced). `<Agent>` is
  `SoundAgent.label`.
- With "Session name on lock screen" on, ` · <title>` is appended, where the title is the
  session's display title passed through the redactor and cut to 40 characters. The setting's
  caption says: "ntfy, Google and Apple can read this."
- Priority 4 for attention, 3 otherwise. No tags, no attachments, no actions, no icon.
- `click` is present only for approval requests. It carries the request id and nothing else.
- Never in an alert: commands, paths, prompts, assistant text, session ids, the project folder
  (unless the opt-in above), topics, or anything derived from `tool_input`.

**Request detail (encrypted; `topic-data`).** For an approval request only:

```
body = base64url( nonce(12) || AES-256-GCM(K_enc, plaintext, aad "bellhop-v1|<pid>|req") || tag(16) )
plaintext = {"v":1,"t":"req","rid":…,"sid":…,"agent":…,"title":…,"where":…,
             "tool":…,"cat":"edit|read|net","show":…,"digest":…,"exp":…}
```

A request on topic-data is the bare base64url box only; any `{`-prefixed body on topic-data is an ack or is ignored.

- `show` is the **complete** decision-relevant text: for an edit,
  the resolved path, the operation, and the whole new text; for a read, the path or pattern.
- **Show all or nothing** (architect decided, because a user must never approve text they were
  not shown): if the plaintext would exceed 2,600 bytes, the request is not remotely approvable.
- `digest` is the SHA-256, lowercase hex, of `tool_input` re-serialised with
  `JSONSerialization` options `[.sortedKeys, .withoutEscapingSlashes]`.
- `exp` is the Mac's expiry as Unix seconds (display only on the phone).
- **`ct`** is not sent: it is the SHA-256, lowercase hex, of the **exact plaintext bytes** above,
  computed by whoever holds them. The Mac computes it when it seals and stores it in the pending
  table; the page computes it from the bytes it decrypts. The reply signature covers it (3.5), so
  an approval is valid only for the text the Mac sealed. Everyone holding the QR can seal a box,
  so without `ct` a re-sealed request with harmless `show` text, the same `rid`, `sid`, `digest`
  and `exp`, would have carried a real approval for a different command.
- A page that opens two boxes with the **same `rid` and different plaintexts** shows neither and
  marks the request "Conflicting request. Answer it on your Mac." It cannot be answered.

**Redaction (`Redactor`, pure).** Applied to anything that may leave the Mac. Patterns, in order:
PEM blocks; `Authorization:` headers; URL userinfo (`://user:pass@`); `key=value` or `key: value`
where the key matches `pass(word)?|secret|token|api[_-]?key|auth|credential|private[_-]?key`;
known token shapes (`sk-`, `sk-ant-`, `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`, `github_pat_`, `glpat-`,
`AKIA`, `ASIA`, `xox[abprs]-`, `AIza`, `tk_`, three-part `eyJ…` JWTs); Slack and Discord webhook
URLs; command-line credentials (`-u user:pass`, `--user user:pass`, `--password value`,
`-p<password>`); any pure-hex run of 64 or more characters, with or without `0x` (hex tops out
at 4.0 bits per character, so the entropy rule cannot see it); and any run of 32 or more
characters from `[A-Za-z0-9+/=_-]` whose Shannon entropy is at least 4.0 bits per character.

architect decided: **a redaction hit makes the request Mac-only** (alert text "needs you at the
Mac", no detail sent), because sending it would leak the secret and masking it would break
show-all-or-nothing. False positives cost a walk to the Mac, never a leak.

**Transport hygiene.** One ephemeral `URLSession`: no cookies, no cache, 5 s request timeout,
redirects refused (a redirect could carry a topic to another host), `https` only, default TLS
validation, `User-Agent: Bellhop`. Topics, tokens and URLs are never logged; any `Logger` call
that could include one uses `.private`.

### 3.5 Reply protocol

**Reply (`topic-reply`, from the page):**

```json
{"v":1,"t":"reply","p":"<pid>","rid":"<base64url 16 bytes>","d":"allow","sig":"<base64url 64 bytes>"}
```

`sig` = ECDSA P-256 with SHA-256, raw `r||s`, over the UTF-8 bytes of:

```
bellhop-reply-v2\n<pid>\n<rid>\n<d>\n<sid>\n<digest>\n<exp>\n<ct>
```

`sid`, `digest`, `exp` and `ct` (3.4) are not transmitted in the reply. The page takes them from
the decrypted request (`ct` from the exact bytes it decrypted); the Mac takes them from its own
pending table (`ct` from the plaintext it sealed). A reply therefore verifies only for this
pairing, this request, this decision, this session, this exact tool input, this expiry and this
exact displayed text.

**Verification on the Mac, in this order; the first failure rejects and audits with that reason:**

1. Line is at most 4,096 bytes; ntfy `event == "message"`; message body at most 512 bytes; strict
   JSON with exactly the fields above and the right types (`malformed`).
2. `p` equals the current pairing id (`wrong_pairing`).
3. `rid` is in the pending table (`unknown_rid`), in state `waiting` (`replay` if consumed,
   `expired` if past expiry).
4. `d` is `allow` or `deny` (`malformed`).
5. Signature verifies with `P256.Signing.PublicKey.isValidSignature` (`bad_sig`).
6. The request is still eligible: not paused, waiter connection still open (`cancelled`).

On success the entry becomes `consumed` **before** the answer is written to the waiter. An
acknowledgement goes to `topic-data`:
`{"v":1,"t":"ack","p":…,"rid":…,"r":"applied|late|rejected","mac":<HMAC-SHA256(K_ack, "bellhop-ack-v1\n<pid>\n<rid>\n<r>")>}`.
The page polls `topic-data` three times over six seconds and shows "Applied on your Mac",
"Too late: answered or expired", or "No confirmation from your Mac".

**Properties.**

- **Single use:** one valid reply per `rid`; later ones are `replay`.
- **Expiry and clock skew:** expiry is judged only by the Mac's monotonic clock from the moment
  the request was created. The phone's clock is never trusted; its countdown is cosmetic.
- **Pending table:** in memory only. Quitting or crashing Bellhop drops every pending request;
  the waiters see the socket close and fall through.
- **Guessing and floods:** five rejected replies for one `rid` cancel it (falls through). More
  than 30 lines in 10 s on the reply stream closes the stream, cancels everything pending,
  audits `flood`, and blocks remote approval for 5 minutes.
- **Subscription on demand:** the Mac holds the `topic-reply` stream (`/json?since=30s`) only
  while a request is pending or pairing is in progress, plus 30 s. Alerts-only users never hold
  a connection. If the stream cannot be opened within 5 s, the request is answered "none".
  "Opened" means the transport yielded ntfy's `open` event line (`keepalive` lines are dropped by
  the transport; `open` is not). The coordinator treats an `open` line as the signal and never
  parses it as a reply. The transport buffers at most the newest 64 lines for a slow consumer.

**As built in R6 (5.1).** The coordinator subscribes first, waits for `open`, then publishes the
detail and only then the alert, so a phone is never told about a request the Mac cannot yet hear
an answer to. The Mac publishes at most one acknowledgement per `rid`: `applied` when the decision
reached the waiter, `late` for the first reply that names a request already expired or cancelled,
`rejected` when five bad signatures cancel it. A reply for an unknown `rid` and a malformed line
get none. The page keeps the last acknowledgement it reads for a `rid`
(`docs/remote/relay.mjs:514`), so a second one could turn "Applied" into "Too late". If the reply
stream ends or fails while requests are waiting, they are all cancelled; the stream is not
reopened for them.

architect decided: **yes, replies are authenticated end to end with the relay untrusted**; the
relay is trusted for availability and sees metadata, nothing more.

### 3.6 The Remote page

Two static files, `docs/remote/index.html` and `docs/remote/relay.mjs`, served by GitHub Pages
from the repo's `/docs` folder (setup step 9.1). No build step, no dependencies, no analytics.

- CSP (meta tag): `default-src 'none'; script-src 'self'; style-src 'self'; connect-src https:;
  base-uri 'none'; form-action 'none'`. `<meta name="referrer" content="no-referrer">`.
- Routes, all by fragment: `#v=1&s=…` pair; `#r=<rid>` show one request; no fragment: list.
- **List mode** polls `GET <server>/<topic-data>/json?poll=1&since=10m`, decrypts every `req`,
  hides expired and acknowledged ones, and lists the rest. `#r=` just selects one. So the page
  works from a bookmark even if a tap does not deliver the fragment (N10).
- Request view: agent, session title, folder, a category label ("Edits a file in the project",
  "Reads a file in the project"), the full `show` text in a scrolling monospaced block, a countdown,
  and two buttons. **Approve is disabled until the text block has been scrolled to its end**
  and for the first 1.5 s (architect decided: because the realistic failure is approving without
  reading).
- "Forget this Mac" deletes the pairing from the phone. Several Macs can be paired; each is a
  record keyed by `pid`.
- No key: the page says "This phone isn't paired. Pair again from Bellhop on your Mac." Nothing
  can be sent. iOS may evict storage for sites not visited in a while; that only ever costs a
  re-pair.
- The page never shows or logs `S`, and holds no secret it can read back: derived keys and the
  private key are non-extractable `CryptoKey`s.

### 3.7 Hooks: fast path and the waiter

**Fast path: unchanged.** `bellhop-hook` and `bellhop-hook codex` keep their code, their 3 s
alarm, their 5 s (Codex 3 s) timeouts and their contract: exit 0, empty stdout, for every event.

**The waiter** is a second, separate hook entry on `PermissionRequest` only:

| Agent | Command | Entry timeout | Expiry | Waiter self-alarm |
|---|---|---|---|---|
| Claude | `'<path>/bellhop-hook' await` | 320 s | 300 s | 310 s |
| Codex | `'<path>/bellhop-hook' codex-await` | 140 s | 120 s | 130 s |

- Installed by `bellhop-hook approve-install claude|codex`, removed by `approve-uninstall
  claude|codex`, both run by the app when the per-agent switch changes and on unpair. They add or
  strip only the `await` entry (matched by the command ending in ` await` or ` codex-await`),
  back up first, and leave the fast-path entries byte-identical. The Codex variant re-runs the
  existing trust flow. `install`/`codex-install` keep any existing `await` entry;
  `uninstall`/`codex-uninstall` remove it too.
- architect decided: **a second entry, not a slower first entry**, because hooks run in parallel
  (C6), so the fast path's timing and guarantee are untouched and removing the feature is
  deleting one entry.

**Waiter behaviour (`Await.swift`).**

1. `alarm(<self-alarm>)` with a handler that `_exit(0)`s. Ignore `SIGPIPE`.
2. Read stdin. Not JSON, or not a `PermissionRequest` -> exit 0.
3. Connect to `decide.sock`. Failure -> exit 0 (Bellhop not running).
4. Check the peer: `getpeereid` uid equals `getuid()`; the `LOCAL_PEERTOKEN` audit token has
   euid `getuid()`, the same pid as `LOCAL_PEERPID`, and `proc_pidpath_audittoken` equals the
   `Bellhop` executable beside this binary (symlinks resolved; the call fails on a reused or
   exec'd pid); the token is unchanged afterwards; and the token's process is the only one
   holding a listening socket bound to `decide.sock` (the token names the listener, not the
   answerer, see 2.4). Repeated before the reply is believed. Mismatch -> exit 0.
5. Send one line: `{"v":1,"agent":…,"pid":…,"tty":…,"event":{session_id, cwd, permission_mode,
   tool_name, tool_input, agent_id}}`. `tool_input` is sent whole if its JSON is at most 64 KB;
   otherwise `"oversize":true` replaces it (never eligible).
6. Read one line. Only these two outputs exist:
   - `{"d":"allow"}` -> print
     `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`
   - `{"d":"deny"}` -> print
     `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied from your phone (Bellhop)"}}}`
   - anything else, EOF, error, or any byte after the reply line -> print nothing.
   The reply counts only if it is exactly one line and the app then closes the connection: after
   the newline the waiter reads until EOF. Any byte before EOF, a read error, or no EOF within
   2 s (total deadline) -> print nothing. The app writes one reply line and closes at once, so
   the answer is not delayed.
7. Exit 0 always.

**`decide.sock` in the app (`DecisionServer.swift`).** Same directory, mode 0600, created after
`unlink`, and present only while approval is armed (5.1.4, D2). Per connection: check peer uid;
read one line (at most 128 KB, 2 s); hand to the coordinator; write at most one reply line; close
at once. The app can write exactly two things, `{"d":"allow"}\n` and `{"d":"deny"}\n`. "No
answer" is closing the connection without writing a byte; there is no `none` line. The listening
socket and every accepted connection are close-on-exec and are never passed to another process:
the waiter believes only a listener that no other process holds (step 4), and a connection held
open by a child would withhold the EOF that makes a reply count (step 6). A read source watches
for EOF: if the waiter goes away (the agent killed it at its timeout, or it hit its own alarm)
the coordinator cancels the request and audits `local_answer`. **A local answer does not kill the
waiter** (S2 run B): Claude lets the hook run to its end and ignores its late `allow`, so the
connection stays open and EOF never comes. The coordinator therefore also ends a waiting request,
with no decision and audit `local_answer`, when its session moves on, and on a return to the Mac
for Codex (WP-R7, "End conditions added after S2 and S5"). At most 8 connections; the ninth is
closed unanswered.

**Never auto-allow.** Every path other than a verified, signed `allow` produces no output:
relay off, paused, not paired, not away, ineligible, rate-limited, publish failed, stream
failed, flood, expired, bad signature, app quit, waiter killed.

### 3.8 When remote approval is allowed

The coordinator gives no answer (it closes the waiter's connection unanswered) at once unless
**every** rule passes:

1. Paired with a phone key, not paused, approval on for this agent.
2. **Away:** screen locked (`CGSessionCopyCurrentDictionary` `CGSSessionScreenIsLocked`), or
   display asleep, or `CGEventSource.secondsSinceLastEventType(.combinedSessionState, …)` at
   least the threshold. No Accessibility or Input Monitoring permission is used.
3. `permission_mode` is `default` or `acceptEdits`.
4. The tool maps to an enabled category (a command-running tool never does; see rule 7):

| Category | Tools | Default | Extra rule |
|---|---|---|---|
| `edit` | `Edit`, `Write`, `MultiEdit`, `NotebookEdit`, Codex `apply_patch` | on | every target path inside the project and not protected |
| `read` | `Read`, `Glob`, `Grep` | on | path inside the project and not protected; a `Grep` with no path, a directory or a file; a `Glob` of any pattern that does not aim at a protected path (rule 6) |
| `net` | `WebFetch`, `WebSearch` | **off** | none |
| none | everything else, including every `mcp__*` tool (unknown semantics: `mcp__ide__executeCode` runs code), `AskUserQuestion`, `ExitPlanMode`, `Agent`/`Task` | never | not configurable |

5. **Project containment (not configurable):** each path is made absolute against `cwd`,
   standardised, symlinks resolved, and must lie inside the resolved `cwd`. `cwd` itself must not
   be the home directory, **any ancestor of it** (`/`, `/Users`), or a direct child of the home
   directory; this is checked on the path as written and as it resolves, for `cwd` and for home.
6. **Protected paths (not configurable), never remotely approvable:** any component named
   `.git`, `.claude`, `.codex`, `.ssh`, `.aws`, `.gnupg`, `.github`, `.vscode`, `.idea`,
   `.husky`, `.cargo`, `.bundle`, `node_modules/.bin`; file names `.env*`, `.envrc`, `.npmrc`,
   `.netrc`, `*.pem`, `*.key`, `id_*`, `CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`, `.mcp.json`,
   `.yarnrc.yml`, `.pre-commit-config.yaml`, `build.rs`, `.mise.toml`, shell rc files (the last group
   are files something runs later); and **everything under `~/Library`, `~/.ssh`,
   `~/.claude` and `~/.codex`** whatever the project is. A `Grep` `glob` is
   refused when it: names any of these (including inside `{a,b}` alternatives); contains `\`, `?`
   or `[`; has a segment that starts with `.` and contains `*`, `?`, `[` or `{` (`.e*`, `.gi*/config`,
   `**/.ss*/*`); has any segment that, read as an `fnmatch` pattern with a leading dot not
   special, matches a protected name (`*.pe*` matches `.pem`; a bare `*` matches everything, so it
   is refused; so are `*.json`, `*.rs`, `*.toml`, `*.yml`, `*.yaml` and `*.md`); or is made only of
   `**` segments. A bare `**` segment only recurses and is skipped, so `*.swift` and
   `Sources/**/*.swift` stay eligible.
   **A `Glob` `pattern` exposes file names only, never contents, so any pattern is eligible,
   including bare `**`, `*` and `*.md`.** It is refused only when it aims at a protected path: it
   names one (including inside `{a,b}` alternatives: `**/.env`, `**/*.pem`, `id_*`, `.ssh/**`);
   contains `\`; has a segment that starts with `.` and contains `*`, `?`, `[` or `{` (`.e*`, `.*`);
   spells a protected name through `?` or `[` (`*.?em`, `id_rs?`); or starts outside the project.
   **A `Grep` is remotely eligible with no `path` (the whole project), a directory `path`, or a
   file `path`.** Its `path` must be inside the project and not protected (`~/.ssh`, `.env`,
   `.claude/settings.json` are refused), and its `glob` follows the `Grep` rules above. Its `glob`,
   `type` and `path` are all part of the text the phone shows.
   *2026-12-07, owner: allow whatever search is required to make progress; protected paths stay
   refused.* This replaces the rule that a `Grep` was remote only on one existing regular file
   (reason `directory_search`, now removed) and that a `Glob` of only `**` forms or a name such as
   `*.md` was refused. A project-wide `Grep` with no `glob` can read a protected file inside the
   project, such as a `.env`, while the phone shows the pattern and the project folder: that
   exposure is accepted for search. An
   `Edit`'s text includes whether it replaces every occurrence (`replace_all`). Codex
   `apply_patch` is read line by line on `\n` alone, each line trimmed of whitespace and `\r`;
   any line containing `***` that is not exactly `*** Begin Patch`, `*** End Patch`,
   `*** End of File` or an `*** Add File:`/`*** Update File:`/`*** Delete File:`/`*** Move to:`
   header makes the request ineligible, and every header's target is checked. A `workdir` or `cwd`
   in the payload must resolve to the session's own directory, or the request is ineligible.
7. **Shell commands are never remotely approvable in v1; answer on the Mac.** Any tool that
   runs or drives a command (Claude `Bash`, `BashOutput`, `KillShell`; Codex `shell`,
   `shell_command`, `exec_command`, `local_shell`, `write_stdin`, unified exec; and any other
   tool whose name says it runs a command) is ineligible with reason `shell_not_remote`, whatever
   its input and whatever the settings. The phone never sees it, there is no shell switch, and
   the user answers at the Mac. Decided after three security reviews of a command checker, each of
   which found a new way past it: the first needed a denylist, the second replaced it with an
   allowlist, the third ran code with `echo [core] >> .gi?/config` (a shell glob spells a
   protected path without writing it), and further holes were open in abbreviated long options
   (`--exec` as `--ex`), combined short flags and `go -toolexec`. Globs, option abbreviation and
   flag combining defeat any static check of a command line, and a project's `make` or `npm run`
   runs whatever its files say, so a checker can only be a guess. Not building one removes the
   class. A stored `shell` key in an older record still decodes and is never read.
8. No redaction hit (3.4) and the detail fits (3.4).
9. **Rate limits:** at most 4 pending at once; 6 per session per 10 minutes; 30 per hour in
   total; not blocked by a flood (3.5).

An ineligible request still produces the normal "needs you" alert, sent by `PhoneNotifications`
under its own rules. The "needs you at the Mac" wording is not sent (5.1.4, D6).

**Alert rate limits.** Per session and moment: one per 30 s. Global: bucket of 10, refilling one
per 30 s; when empty, the next alert after refill is coalesced ("3 sessions need you"). Daily
cap 200 publishes (N6 allows 250), with 50 reserved for approval traffic. Dropped alerts are
audited, never queued.

**Behaviour while waiting.** The local prompt stays live (C4). Returning to the Mac does not
cancel the request; whichever answer lands first wins, and the other is a no-op.

### 3.9 Out of scope, deliberately

- **Free-text replies of any kind**, including `tmux send-keys` and the `Stop` hook's
  `decision: block` + `reason`. architect decided: because typed text is unlimited authority (it
  can answer any prompt or issue any instruction) and so cannot be held to the category policy;
  and blocking `Stop` would hold every turn-end open while waiting. For Claude, Remote Control is
  the supported way to type from a phone (1.4); the README says so.
- "Always allow" from the phone, `updatedPermissions`, `updatedInput`, `interrupt`.
- Answering `AskUserQuestion` or plan approval.
- Action buttons, attachments, iMessage, Pushover, Bark, Web Push, a native phone app.
- Certificate pinning (self-hosters and ntfy.sh certificate rotation make it brittle).
- Biometric gating in the page (residual risk 3).

### 3.10 Codex support level

architect decided:

- **Alerts: full support** in v1. Codex events already reach the store.
- **Remote approve/deny: built, off by default, and its switch is offered.** Spike S5 passed
  on 2026-12-07 (X5): `allow` and `deny` are honoured, an expired hook falls back to Codex's own
  prompt, and so does an empty answer. Codex is no longer alerts-only once R7 lands.
- Codex waits 120 s, not 300 s. S5 showed the cost of a long wait: **Codex's own approval prompt
  is hidden while the hook runs**, so for the whole wait the terminal cannot be answered. The 120 s
  stands, and the coordinator ends every waiting Codex request with no decision the moment
  presence flips from away to present, so Codex shows its own prompt within 1 s (S5 run D).
  This is WP-R7's requirement 4.
- The output is the bare `allow`/`deny` shape (a `message` on deny is allowed), which is the only
  shape Codex does not fail closed on (X2). `interrupt`, `updatedInput` and `updatedPermissions`
  are rejected.
- The Codex hook entry's timeout is written as `timeout` in `hooks.json`; the spelling `hooks/list`
  reports back is ignored in the file and would leave the 600 s default. The installer already
  writes `timeout`.

### 3.11 Audit log

`~/Library/Application Support/Bellhop/relay-audit.jsonl`, mode 0600, one JSON object per line,
appended and flushed per entry. At 1 MB it is renamed to `relay-audit.1.jsonl` (replacing any
older one).

Fields: `ts` (ISO 8601), `event`, `agent`, `sid` (first 8 characters), `rid`, `tool`, `cat`,
`digest` (first 8 hex characters), `decision`, `reason`, `ms`.

Events: `paired`, `unpaired`, `paused`, `resumed`, `approval_on`, `approval_off`, `alert_sent`,
`alert_dropped`, `approval_requested`, `approval_skipped`, `reply_accepted`, `reply_rejected`,
`decision_delivered`, `expired`, `local_answer`, `relay_error`, `flood`.

Never written: command text, file paths, prompts, session titles, topic names, server URLs,
tokens, keys, signatures, the phone's public key. The menu gains "Show Phone Relay Log".

### 3.12 Kill switch and unpairing

- **Pause Phone Relay** (right-click menu and Settings > Phone): sets `paused` in the Keychain
  item; stops publishing; closes the reply stream; answers every waiter "none". One click to
  resume. Takes effect before the menu closes.
- **Unpair** (3.3): irreversible; removes hook entries, keys and topics.
- Quitting Bellhop is also a kill switch: with no app, every waiter exits silently.
- On the phone: "Forget this Mac" removes the key from that browser.

As merged in #32, pause and disconnect are `PhoneNotifications.setPaused` and `unpair`, on the
Phone page. Both take effect in memory before the Keychain write and stay in effect if it fails.
The coordinator follows them through the seam in 5.1: every waiter is closed unanswered, the reply
stream is closed and `decide.sock` stops listening. Removing the `await` hook entries on disconnect
is WP-R7's.

## 4. Interfaces between packages

All in `Sources/Bellhop/RelaySeams.swift` (WP-R1), so later packages compile against them alone.

```swift
protocol SecretStore { func load() throws -> Data?; func save(_: Data) throws; func delete() throws }
protocol AlertTransport {            // ntfy today; another push service later
    func publish(topic: String, json: [String: Any]) async throws
    func stream(topic: String, since: String) -> AsyncThrowingStream<Data, Error>   // one line per element
}
protocol PresenceSource { func isAway(threshold: TimeInterval) -> Bool }
protocol RelayClock { var now: Date { get }; var uptime: TimeInterval { get } }
```

| Provider | Contract | Consumer |
|---|---|---|
| R1 | the seams above; `RelayKeys` (derivations in 3.3), `RelayBox.seal/open`, `ReplyVerifier`, `Base32`, `Base64URL`; `RelayConfig` (Codable, 3.1 + `S` + phone key); message types and strict parsers (`AlertMessage`, `RequestDetail`, `Hello`, `Reply`, `Ack`), `canonicalDigest(_:)`, `sas(_:_:)` | R3 (by test vector), R5, R6, R7 |
| R2 | `Redactor.scrub(_:) -> (text: String, hits: Int)`; `ApprovalPolicy.evaluate(request:config:away:) -> Eligibility` (`.eligible(category, show)` or `.no(reason)`); `RateLimiter`; `RelayAudit` | R6 |
| R3 | the page; it must reproduce every vector in section 6.1 | R0 spikes, users |
| R4 | `bellhop-hook await`, `codex-await`, `approve-install`, `approve-uninstall`; the wire format in 3.7 | R6, R7 |
| R5 | `KeychainSecretStore`, `NtfyTransport`, `SystemPresence`, `SystemRelayClock` | #32, R6 |
| #32 | `PhonePairing` (QR and manual pairing; hands back a `RelayConfig`); `PhoneNotifications` (owns the Keychain record, alerts, pause, disconnect); the Phone settings page | R6, R7 |
| R6 | `DecisionServer` (`decide.sock`); `ApprovalCoordinator`; on `PhoneNotifications`: `approvalLink`, `onApprovalLinkChange`, `sendApprovalAlert`, `setApprovalEnabled`, `Preferences.canApprove` and `approvalEnabled(bucket:)` (5.1). The `RelayCoordinator` interface this row used to list was replaced by #32 | R7 |

## 5. Work packages

Execution notes (architect decided), as in the earlier plans: a private copy of the tree per
builder; Swift Testing; suites that touch `Paths.support` start with
`init() { _ = TestEnv.support }`. **No test may make a network request, touch a Keychain, post a
notification, open a URL, or write outside the test support directory and the system temp
directory.**

Every Swift package's acceptance is: `scripts/test.sh unit` green, and
`swift package clean && swift build -c release 2>&1 | grep -c "warning:"` prints `0`. Extra
acceptance is listed per package. Each builder reports line coverage of the pure files it owns
(target 85%).

| Wave | Packages | Builders |
|---|---|---|
| 0 | R0 (spikes; a human with the phone, plus one agent to prepare scratch files) | 1 |
| 1 | R1, R2, R3, R4 | 4 |
| 2 | R5 (merged); then R6a and R6b in parallel; then R6c (5.1) | 2, then 1 |
| 3 | R7 | 1 |

R0 gates only the items it names: S2 gated Claude's 300 s wait; S5 gated the Codex switch (both ran on
2026-12-07; results below the table); S1 and
S3 gate nothing (their fallbacks are built in) but decide README wording. Waves 1 and 2 may start
before R0 finishes.

### WP-R0 - Spikes (no production code; scratchpad only; results reported in the handoff)

Each spike uses throwaway topics and a throwaway key, never the user's pairing. Nothing is
installed into the real `~/.claude` or `~/.codex`; S2 and S5 use a scratch project directory and
a project-local settings file or a temporary `CODEX_HOME`.

| # | Question | Procedure | Pass | If it fails |
|---|---|---|---|---|
| S1 | Does an iOS tap deliver the fragment to the browser that was paired? Does `ntfy://` subscribe? | Serve a scratch copy of the page from GitHub Pages (or any HTTPS static host). Scan a QR for it with the iPhone camera; let it store a marker in IndexedDB. Subscribe the ntfy iOS app to a throwaway topic. Publish one message whose `click` is the page URL plus `#r=test123`. Tap the notification. Then tap an `ntfy://ntfy.sh/<topic>` link on the page. | The page opens showing the marker **and** `test123`; the link opens ntfy subscribed. | README tells iOS users to bookmark the page and open it after an alert (list mode); "Copy topic" becomes the primary subscribe step. No code change. |
| S2 | Claude: is `allow` honoured while the terminal prompt is showing, and does a local answer end the hook? | Scratch project with `.claude/settings.local.json` holding one `PermissionRequest` hook: a script that sleeps 20 s then prints the bare allow JSON, logging start, signals and exit to a scratch file. Start `claude` there, ask for `touch spike.txt`. Run A: wait. Run B: answer the prompt by hand within 5 s. | A: the prompt is visible during the sleep and the command runs at about 20 s with no keypress. B: the log shows what happened to the script (this row assumed it was signalled or orphaned) and the command ran once. | If the prompt is hidden while the hook runs: Claude's expiry becomes 120 s (table in 3.7). If `allow` is not honoured: Claude approval is not offered; alerts only. |
| S3 | Does ntfy.sh accept the page's cross-origin calls? | From the scratch page's console on the phone: `fetch` POST a 100-byte body to a throwaway topic, then `fetch` `…/json?poll=1&since=1m`. | Both succeed and the posted body is read back. | The default server cannot carry replies; approval requires a self-hosted server with CORS open, and the README says so. Alerts are unaffected. |
| S4 | Does an IndexedDB `CryptoKey` survive a day on iOS, and can it still sign? | After S1, leave the phone 24 hours without visiting the page, then open it and sign a test string. | Key present and signs. | README notes that iOS may ask for re-pairing after idle periods. No code change. |
| S5 | Codex: is `allow`/`deny` honoured, is Codex's own approval UI usable while the hook runs, and what does the hook timeout do? | Temporary `CODEX_HOME` with one trusted `PermissionRequest` hook (same sleep-then-allow script, `timeout` 60), using the mock model setup in `ws-codex/`. Trigger a command that needs approval. Run A: wait. Run B: script prints deny. Run C: script sleeps 90 s. | A: command runs with no click. B: Codex reports the denial. C: Codex falls back to its own prompt after 60 s. Record whether the UI was usable during the sleep. | Any of A-C failing: Codex is alerts-only (3.10). Run D (added): the script exits 0 with empty stdout. |
| S6 | Do the presence APIs work unsigned and while locked, and does `sharingType = .none` hide the pairing sheet? | A 30-line scratch Swift script prints lock state and idle seconds once a second; lock the screen; read the output afterwards. Show a scratch window with `.none` and take a screenshot and a screen recording. | Lock state flips and idle seconds grow; the window is absent from both captures. | Presence: fall back to idle time plus the `com.apple.screenIsLocked` distributed notification. Capture: README states the QR is not capture-proof; the 120 s limit and the phone-key design still hold. |

**Results of S2 and S5 (2026-12-07; Claude Code 2.1.337, Codex CLI 0.174.0).** Both ran in a scratch
project or a temporary `CODEX_HOME`; neither touched a real home. S1, S3, S4 and S6 have no recorded
result yet.

| Run | Result |
|---|---|
| S2 A (Claude, wait) | **Pass.** The terminal prompt was visible for the whole 20 s hook. The hook's `allow` ran the command at 20.5 s with no keypress, and the pane read "Allowed by PermissionRequest hook". Output shape used: `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`. |
| S2 B (Claude, answer by hand at 1.7 s) | The command ran once. The hook was **not** signalled or orphaned: it ran to its own end under Claude, its late `allow` was ignored, and the turn was not blocked. This differs from what the row assumed. |
| S2 D (Claude, exit 0 with empty stdout) | Claude's own prompt stays up and usable. |
| S5 A (Codex, `allow`) | **Pass.** The command ran with no click. |
| S5 B (Codex, `deny` with a message) | **Pass.** Codex showed "Blocked by hook". |
| S5 C (Codex, hook outlives its 60 s timeout) | **Pass.** At 60 s Codex showed "hook timed out after 60s", then its own prompt. The hook received SIGKILL. |
| S5 D (Codex, exit 0 with empty stdout) | Codex's own prompt within 1 s, with no error. |

S5 ran in the interactive TUI with a mock model, `approval_policy` `on-request` and workspace-write,
and a command that asks for escalation (`approval_policy` `untrusted` is rejected by 0.174). It also
found: Codex's own approval prompt is **hidden** while the hook runs (the pane shows "Running hook");
the `hooks.json` key is `timeout`, and the longer spelling is silently ignored (the default is 600 s;
only `hooks/list` reports the value back as `timeoutSec`); and the only accepted decision fields are
`behavior` (`allow` or `deny`) and, on deny, an optional `message`.

Decisions that follow (architect decided):

1. Claude's approval switch is offered, and its 300 s wait stands (C4).
2. Codex's approval switch is offered (3.10), and its 120 s wait stands.
3. **A local answer does not end the hook** (S2 B), so the coordinator must end a waiting request
   itself (WP-R7, requirement 3).
4. **Codex's prompt is hidden while held** (S5), so a return to the Mac must end every waiting Codex
   request (WP-R7, requirement 4).
5. Every reference to the hook timeout in `hooks.json` reads `timeout`.

### Wave 1 (new files only; none depends on another's code)

#### WP-R1 - Crypto, protocol types, seams

- **Owns:** `Sources/Bellhop/RelaySeams.swift`, `RelayCrypto.swift`, `RelayProtocol.swift`;
  `Tests/BellhopTests/RelayCryptoTests.swift`, `RelayProtocolTests.swift`.
- **Spec:** sections 3.3 (derivations, SAS), 3.4 (box format, digest), 3.5 (reply and ack formats,
  parser limits, verification steps 1-5 as a pure `ReplyVerifier.check(line:pending:config:)`
  returning `.accept(rid, decision)` or `.reject(reason)`), section 4. CryptoKit only; no new
  dependencies.
- **Acceptance:** every vector in 6.1 passes; the parser table in 6.2 passes.

#### WP-R2 - Policy, redaction, rate limits, audit

- **Owns:** `Sources/Bellhop/RelayPolicy.swift`, `Redactor.swift`, `RelayAudit.swift`;
  `Tests/BellhopTests/RelayPolicyTests.swift`, `RedactorTests.swift`, `RelayAuditTests.swift`.
- **Spec:** sections 3.4 (redactor), 3.8 (every rule; pure, with `home` and a symlink resolver
  injected), 3.11. `RateLimiter` takes a `RelayClock`.
- **Acceptance:** the tables in 6.3 pass; the audit test greps the written file for a planted
  command, path and topic and finds none.

#### WP-R3 - The Remote page

- **Owns:** `docs/remote/index.html`, `docs/remote/relay.mjs`, `docs/remote/relay.css`,
  `docs/remote/relay.test.mjs`, `docs/.nojekyll`.
- **Spec:** section 3.6; pairing steps 2-4 and 6 of 3.3; the reply and ack handling of 3.5.
  `relay.mjs` exports pure functions over `globalThis.crypto.subtle` (`deriveAll`, `openBox`,
  `sealHello`, `signReply`, `verifyAck`, `sas`, `parseFragment`); `index.html` holds only DOM
  wiring. No inline script or style (the CSP forbids it). No third-party code.
- **Acceptance:** `node --test docs/remote/` green (Node 20 or later; `/opt/homebrew/bin/node`
  is present on the build machine), covering every vector in 6.1 plus: a tampered box fails to
  open; a tampered ack fails; `parseFragment` rejects unknown versions and wrong-length `s`.
  `grep -cE "(src|href)=\"(https?:)?//" docs/remote/index.html` prints `0` (no external resources).

#### WP-R4 - Hook waiter and installers

- **Owns:** `Sources/BellhopHook/Await.swift` (new), `main.swift`, `Installer.swift`,
  `CodexInstaller.swift`, `scripts/test-hook.sh`.
- **Spec:** section 3.7. `main.swift` gains four `case`s only; hook mode is not edited. The peer
  check takes the expected app path from `Bundle.main.executableURL`'s sibling `Bellhop`,
  overridable by `BELLHOP_APP_PATH` **only when `BELLHOP_HOME` is set** (tests).
- **Acceptance:** `scripts/test.sh hook` green, including the cases in 6.4. Claude's
  `settings.json` after `install` is byte-identical to today's output.

### Wave 2

#### WP-R5 - System edges

- **Owns:** `Sources/Bellhop/KeychainSecretStore.swift`, `NtfyTransport.swift`,
  `SystemPresence.swift`; `Tests/BellhopTests/NtfyTransportTests.swift`.
- **Spec:** 3.3 storage; 3.4 transport hygiene; 3.5 stream handling (line splitting, 4,096-byte
  line cap, `keepalive` skipped, `open` passed through as the "stream is up" signal for the 5 s
  open check, reconnect not attempted: the coordinator decides);
  3.8 rule 2. `NtfyTransport` takes a `URLSessionConfiguration` so tests install a `URLProtocol`
  stub; it refuses non-`https` URLs and redirects.
- **Acceptance:** stubbed tests for publish body shape, bearer header only when a token is set,
  redirect refused, `http://` refused, over-long line dropped, timeout surfaced as an error.
  `KeychainSecretStore` and `SystemPresence` are thin and untested by unit tests; the final gate
  checks them by hand (section 7).

### 5.1 Re-plan after #32: what merged, what it changes, what was decided

Main is `7bd7f37`. #32 merged the parts of R6 and R7 that alerts needed, written by Codex. WP-R6
is now the approval path only: the `decide.sock` server, the pending table, and the coordinator
that sends an approval request to the paired phone and turns its signed reply into allow or deny
for the waiting hook. This section is the source of truth for WP-R6 and for what WP-R7 builds on.
It overrides 3.3, 3.5, 3.7, 3.8, 3.12 and section 4 where they differ. Where an older section says
a waiter "gets none" or is "answered none", read: its connection is closed with no reply line.
File and line references are to `7bd7f37`.

#### 5.1.1 What merged, and how R6 uses it

| Concern | Merged as | R6 uses it by |
|---|---|---|
| Pairing: QR, commitment, hello, reveal, six-digit code, manual setup | `PhonePairing.swift`. `confirm()` returns a `RelayConfig` and never stores it (`:156-165`) | nothing: R6 has no pairing code |
| The record | `RelayConfig` (`RelayProtocol.swift:12-72`): `secret`, `phoneKey` (nil for manual, `:21`), `approval` (empty means off, `:31`, `:68`), `categories`, `paused`, `canApprove` (`:65`) | reading it through the seam in WP-R6b |
| Owner of the record, alert publisher, pause, disconnect | `PhoneNotifications.swift`: the only reader and writer of the Keychain item (`:223-236`); holds the transport (`:68-72`) and the limiter (`:97`, `:121`); `setPaused` (`:148`), `unpair` (`:189`) | a seam added to this file (WP-R6b) |
| Keychain item | `KeychainSecretStore.swift:12-57`, service `dev.bellhop.app.relay`, account `pairing` | unchanged; R6 never touches it |
| Transport | `NtfyTransport.swift`: `publish` with a 5 s deadline (`:20`, `:44`); `stream` hands on ntfy's `open` line and drops only `keepalive` (`:97-98`, `:171-177`); newest 64 lines kept (`:24`, `:89`) | the transport instance `PhoneNotifications` already holds |
| Verification and messages | `ReplyVerifier.check` (`RelayProtocol.swift:373-399`), `PendingRequest` (`:361-371`), `RequestDetail.sealed` (`:189-193`), `Ack.make` (`:303-306`), `AlertMessage` with `requestId` (`:111-150`) | called as they are; R6 re-implements no verification step |
| Policy and limits | `ApprovalPolicy.evaluate` (`RelayPolicy.swift:120-142`), `ApprovalPolicyConfig(RelayConfig)` (`:54-63`), `RateLimiter` (`:613-737`) | called as they are |
| Audit | `RelayAudit` and its events (`RelayAudit.swift:4-19`), built in `App.swift:63` | the same closure is passed to the coordinator |
| Hook | `Await.swift`; `approve-install` and `approve-uninstall` (`main.swift:33-36`) | the wire contract in 5.1.3 |
| Settings page, pairing sheet, snapshots, README "Phone alerts" | `PhoneSettingsModel.swift`, `PhoneSettingsView.swift`, `PhonePairingView.swift`, routes in `SettingsTypes.swift:17-20` | R7 adds rows only |
| App wiring | `App.swift:62-68` builds `PhoneNotifications`; `IslandController.swift:355-356` forwards phase changes to it | WP-R6c adds the server and coordinator beside it |

#### 5.1.2 What #32 did differently from this plan, and what R6 does about it

1. **There is no all-in-one `RelayCoordinator`.** The interface in section 4 (`moment`,
   `beginPairing`, `pause`, `resume`, `unpair`, `state`) no longer exists to build. `PhoneNotifications`
   owns the record and keeps it private (`:100`, `:223`). R6's coordinator handles approvals only
   and is named `ApprovalCoordinator`. It never opens the Keychain itself (D1).
2. **Alerts follow phase changes, not the coordinator** (`IslandController.swift:355` calls
   `PhoneNotifications.transition`, `:297`). The fast-path hook and the waiter run in parallel (C6),
   so one permission prompt would produce two pushes: the plain "needs you" and the approval alert.
   R6 adds a short wait and a claim inside `PhoneNotifications` (D5).
3. **Pause has an in-memory state.** When the Keychain write fails, `pendingStop` keeps alerts
   stopped for this run (`:111`, `:279-283`). The seam returns nothing while it is set, so approval
   stops with alerts.
4. **There is no re-pair.** `installPairing` refuses while a record exists (`:135`): the user
   disconnects and pairs again. Every change of record cancels what is waiting (D11).
5. **Disconnect leaves the hook entries alone** (`unpair`, `:189-198`). With no listener an `await`
   entry exits silently, so this is tidy-up, and it is WP-R7's.
6. **Manual setup is a complete pairing with no phone key** (`PhonePairing.swift:137-149`, `:280`).
   Approval is unavailable for it in four places: the seam returns nothing, so the socket never
   listens; `setApprovalEnabled(true, …)` throws and writes nothing; the policy answers `not_paired`
   (`RelayPolicy.swift:146`); the verifier refuses a record without a key
   (`RelayProtocol.swift:391-392`).
7. **The `{"d":"none"}` line is gone** (D3). The waiter accepts two exact lines and treats
   everything else as no answer (`Await.swift:115-121`).
8. **The `open`-line check is private to pairing** (`PhonePairing.swift:269-272`). The coordinator
   carries its own copy of the same rule: a line of at most 4,096 bytes that is a JSON object whose
   `event` is `open`. Pairing is not edited.
9. **The limiter is private to `PhoneNotifications`.** The coordinator owns a second `RateLimiter`
   for approval admission only (pending count, per session, per hour, flood block). The publish
   budget stays in the first one, reached through `sendApprovalAlert`.
10. **The rule for a title that may leave the Mac is private** (`alertTitle`, `:308-317`). R6b makes
    it internal so the request detail uses the same rule.
11. **Test fakes are private to each test file.** Shared already: `RelayTestClock`, `RelayTestPhone`
    (`RelayProtocolTests.swift:6-22`) and `RelayVectors` (`RelayCryptoTests.swift:7`). R6b adds one
    shared fixtures file for the approval tests.

#### 5.1.3 Contracts R6 must hold, each checked against the code

| # | Contract | Code that requires it | What R6 does; where it is tested |
|---|---|---|---|
| K1 | The reply on `decide.sock` is exactly `{"d":"allow"}\n` or `{"d":"deny"}\n`, and the app closes right after | `Await.swift:115-121` compares the line byte for byte; `:282-295` accepts it only when the newline is the last byte read and EOF follows within 2 s (`:24`, `:298-313`) | `DecisionServer` owns the two byte strings and closes in the same step; it has no other write. 6.5.2, 6.5.5 |
| K2 | The hook verifies the peer; the app is the only process holding the listener and hands the socket to no helper | `Await.swift:204-216` (uid, audit token, pid, token unchanged); `:219-229` (executable path from the token; `:228`: every holder of a listening socket bound to `decide.sock` must be that pid); the scan `:232-257`; run before the request (`:44`) and again after the reply (`:51`) | close-on-exec on the listening socket and on every accepted one; no fd passing; `stop()` closes the listener. 6.5.2, 6.5.5 |
| K3 | ntfy's `open` line is the "opened" signal; the 5 s open check of 3.5 applies | `NtfyTransport.swift:171-177` drops only `keepalive`, `:97-98` yields the rest; the reference check is `PhonePairing.swift:269-272` | each line is tested for `open` before anything is verified; a request fails when 5 s pass without it. 6.5.3 |
| K4 | Shell and MCP are never remote (a folder-wide Grep and a bare `**` Glob became remote on 2026-12-07) | `RelayPolicy.swift:127`, `:169-173` (shell, before any category); `:128`, `:154-161`, `:170` (an MCP tool has no category); `ProtectedPaths.globTargetsProtected` (a Glob is refused only when it aims at a protected path) | the coordinator calls `ApprovalPolicy.evaluate` for every request and has no other route to a publish. 6.5.3, 6.5.5 |
| K5 | Approval is off by default and never auto-allows; a timeout, error or ambiguity is no answer | `RelayProtocol.swift:31`, `:68` (an absent agent is off); `RelayPolicy.swift:148`; the hook prints only for an exact reply (`Await.swift:47-56`) | an allow or deny is written only for a verified reply to that waiter's own `rid`; every other end closes unanswered. 6.5.1, 6.5.3 |
| K6 | The pairing record carries what approvals need; a manual pairing does not | `RelayProtocol.swift:21`, `:65`; the key comes from the hello (`PhonePairing.swift:234`) and the record is handed over only after the code is shown (`:156-165`); manual setup builds a record with no key (`:137-149`, `:280`) | approval is unavailable for a manual pairing (5.1.2 item 6). 6.5.3, 6.5.4, 6.5.5 |

#### 5.1.4 Decisions

| # | Decision | Marked |
|---|---|---|
| D1 | The coordinator reaches the record only through a read-only seam on `PhoneNotifications` and never opens the Keychain. | architect decided: a second reader would miss the in-memory pause and keep a second copy of the phone key |
| D2 | `decide.sock` listens only while approval is armed: paired by QR, not paused, and switched on for at least one agent. | architect decided: off by default should mean no listener at all, and a failed connect is the waiter's fastest silent exit (`Await.swift:42`) |
| D3 | "No answer" is closing with no bytes. The app writes no `none` line. | architect decided: the waiter treats every other line as no answer anyway, so the app needs two byte strings and cannot send a third by mistake |
| D4 | The listening socket and every accepted one are close-on-exec. | architect decided: any other holder of the listener fails the waiter's scan, and a child holding an accepted connection would withhold EOF and turn a real approval into no answer after 2 s |
| D5 | The approval alert is published by `PhoneNotifications.sendApprovalAlert`. For an agent with approval on, the plain attention alert waits 3 s and is dropped if the approval alert went out for that session; an approval alert sent first suppresses the plain one for 3 s. | architect decided: one publisher on the alert topic keeps the limiter and audit in one place, and without the wait one prompt gives two pushes. Alerts-only users never take the wait |
| D6 | The "needs you at the Mac" wording is not sent. | architect decided: it needs a second hand-off between the coordinator and the alert path for a wording change, and a push without a link already means "answer on the Mac" |
| D7 | The approval alert is always the bare `<Agent> needs you`, whatever "Session name on lock screen" says. | architect decided: the title is on the page, encrypted; less clear text at no loss |
| D8 | Subscribe, wait for `open`, publish the detail, then the alert. | architect decided: the phone is never told about a request the Mac cannot yet hear an answer to |
| D9 | At most one acknowledgement per `rid` (3.5). | architect decided: the page keeps the last one it reads for a `rid` |
| D10 | A reply stream that ends or fails cancels every waiting request; it is not reopened for them. | architect decided: an error means no answer, and a reconnect is a second state machine for a case that already falls back to the terminal |
| D11 | Any change to the stored record cancels every waiting request. | architect decided: the user is at the Mac changing settings; telling relevant changes from irrelevant ones is more code than the lost request is worth |
| D12 | A `session_id` that is not 1 to 128 characters of `[A-Za-z0-9_-]` gets no answer. | architect decided: it goes into the newline-separated text the phone signs, and a session id is attacker-influenced (T5) |
| D13 | WP-R6c wires the server and coordinator into `App.swift`. Until R7 adds the switch nothing can turn approval on, so the socket never listens. | architect decided: R6 ends as a working approval path with a real end-to-end test, and R7 is a settings change |
| D14 | Categories stay at their stored defaults (edits and reads inside the project on, network off). R7 adds no category switches. | architect decided: the smallest switch that turns the feature on; the stored keys exist, so adding switches later needs no migration |
| D15 | Expiry stays Claude 300 s, Codex 120 s (3.7). | architect decided: unchanged, and below the waiter's self-alarms (`Await.swift:26`) |
| D16 | Detail and acknowledgement publishes are not counted against the daily publish cap; the alert is. | architect decided: rule 9 already bounds approvals to 30 an hour, and a relay that refuses a publish yields no answer |
| D17 | The hook end-to-end test is a Swift test that runs the built `bellhop-hook`. No `Package.swift` change and no new script. | architect decided: the app binary may not be run in tests, so the real server can meet the real hook only inside the test process |
| H1 | Spikes S2 (Claude honours an allow while its prompt is showing) and S5 (Codex honours allow and deny) have no recorded result in the workstream items or the docs. R6 does not wait for them. S2 decides whether Claude's switch is offered and whether 300 s stands; S5 decides whether a Codex switch exists (3.10). | **resolved 2026-12-07**: S2 and S5 ran and passed (results under WP-R0). Claude's switch is offered with the 300 s wait; the Codex switch is offered with the 120 s wait. Both bring requirements for the coordinator (WP-R7, requirements 3 and 4): a local answer does not end the hook, and Codex's own prompt is hidden while it is held |

#### 5.1.5 How one request flows

The coordinator runs on the main actor. Every deadline is judged by `RelayClock.uptime`; the
injected `sleep` only wakes it up.

1. `DecisionServer` hands over one request line and a `finish` closure. The coordinator returns a
   closure the server calls if the waiter goes away.
2. Parse, strictly: a JSON object with `v` 1, `agent` `claude` or `codex`, and an `event` object
   holding non-empty strings `session_id` (D12), `cwd`, `permission_mode` and `tool_name`, and
   either `tool_input` as an object or `"oversize": true` (the wire format of `Await.swift:84-111`).
   Anything else ends unanswered.
3. Read `notifications.approvalLink`. Nil ends unanswered.
4. `ApprovalPolicy.evaluate` with `ApprovalPolicyConfig(link.config)` and
   `presence.isAway(threshold:)` at the record's `awayMinutes` (at least one minute). The title is
   the injected `title(sessionID)`. Ineligible: audit `approval_skipped` with the reason and end
   unanswered. Nothing is published and no stream is opened.
5. `limiter.admitApproval(session:)`. Refused: audit `approval_skipped` and end unanswered. From
   here every end calls `finishApproval()` exactly once.
6. Build the request: `rid` is 16 random bytes in base64url; `digest` is
   `canonicalDigest(tool_input)`; `exp` is the wall clock plus the expiry; the detail carries
   `SoundAgent.label` as the agent, the title cut to 40 characters, the last component of the
   resolved `cwd` as the place, the tool, the category and the policy's `show`.
   `RequestDetail.sealed` gives the box and `ct`. A throw ends unanswered.
7. Insert it into the pending table with a deadline of `uptime` plus the expiry (D15) and start
   its expiry timer.
8. Make sure the reply stream is up. If there is none, call
   `transport.stream(topic: replyTopic, since: "30s")` and start a 5 s open timer. Wait for the
   `open` line. When 5 s pass without it, end every request waiting for it, close the stream and
   audit `relay_error`.
9. Publish the box to the data topic as `["message": box]`. A throw: end, audit `relay_error`.
10. `await notifications.sendApprovalAlert(…)`. False: end, audit `relay_error`.
11. Audit `approval_requested` and wait. Between steps 8 and 11 the request may already have ended;
    each step checks that it is still waiting and publishes nothing for one that is not.
12. The ends. Each closes the waiter exactly once.

| End | Waiter gets | Also |
|---|---|---|
| Verified reply for this `rid` | the allow or deny line | the table marks it consumed first; audit `reply_accepted`, `decision_delivered`; ack `applied` |
| Deadline reached | nothing | audit `expired` |
| Waiter went away | (already gone) | audit `local_answer` |
| Five bad signatures for this `rid` | nothing | ack `rejected` |
| Record changed, paused or disconnected | nothing, for all | close the stream, empty the table |
| Reply stream ended or failed | nothing, for all | close the stream, empty the table, audit `relay_error` |
| Flood: more than 30 lines in 10 s | nothing, for all | close the stream, empty the table, block approvals for 5 minutes, audit `flood` |

13. Each stream line, in this order: count it for the flood window; if it is the `open` line mark
    the stream open and stop there; otherwise read `approvalLink` again (nil: drop the line) and
    give the line to the pending table with that link's record. The table calls
    `ReplyVerifier.check`. A cached key is never used.
14. When the last waiting request ends a 30 s timer starts. If nothing is waiting when it fires,
    the stream is closed and the table emptied. Until then ended requests stay in the table, so a
    late reply gets its one `late` acknowledgement.
15. Armed means `approvalLink` is not nil and some agent's `approval` is on. The coordinator works
    it out once at start and on every `onApprovalLinkChange`, and calls `setListening` when it
    changes.

#### 5.1.6 Risks

| # | Risk | Handling |
|---|---|---|
| 1 | Main-actor tests starve in the full parallel run. #32's first review found nine pairing tests timing out that way. | R6 tests wait on events, never on wall time, and carry a one-minute suite limit; the gate is the full `scripts/test.sh`, not a filtered run |
| 2 | The socket tests need `bind`. Sandboxes that deny it failed the hook gate during #32. | builders and the checker run the gate on the Mac host; hosted CI already binds sockets in `scripts/test-hook.sh` |
| 3 | WP-R6b edits `PhoneNotifications.swift`, which codex-astra wrote and may still be touching while device delivery is verified. | the lead notes the edit on the `phone-notifications` item before R6b starts; R6b adds members and one delay path and leaves existing behaviour byte-identical when approval is off, which the untouched existing tests prove |
| 4 | With approval on, an attention alert that is not phone-approvable arrives up to 3 s later. An approval path slower than 3 s still gives two pushes. | accepted: alerts go out only after minutes away, and a duplicate is harmless |
| 5 | A relay drop during the wait loses that approval (D10). | accepted: the terminal prompt is still live |
| 6 | Each approval costs three publishes (detail, alert, ack); ntfy.sh allows 250 a day (N6). | rule 9 caps approvals at 30 an hour; past the relay's limit a publish fails and the request gets no answer |
| 7 | The transport keeps only the newest 64 lines for a slow reader, so a real reply inside a burst can be lost. | the same burst trips the flood cut-out; the result is no answer |
| 8 | An old Bellhop still running during a relaunch holds a second listener bound to the same name, so the waiter's scan fails for a moment. | no answer for that moment; `scripts/relaunch.sh` already waits for the old process to exit. Tested in 6.5.5 |
| 9 | `swift test` must have built `bellhop-hook` for the end-to-end test. | the test requires the binary beside the test bundle and fails, never skips, without it; if a toolchain stops building it, that goes back to the architect |
| 10 | End to end on a real phone needs the Remote page served (setup step 9.1). Spike S2 has passed. | not needed for any R6 gate |

### Wave 2 (continued): the approval path

R6a and R6b own disjoint files, need nothing from each other and build in parallel. R6c follows
both. All three ship as one pull request. Every package's acceptance is the same pair of
commands, run on the Mac host (5.1.6 risk 2):

```
swift package clean && swift build -c release 2>&1 | grep -c "warning:"   # prints 0
scripts/test.sh                                                          # exits 0: Swift tests, hook tests, packaging
```

Each builder also reports line coverage of the source files it owns (target 85%).

#### WP-R6a - Decision server

- **Owns (new):** `Sources/Bellhop/DecisionServer.swift`;
  `Tests/BellhopTests/DecisionServerTests.swift`.
- **Depends on:** main only. Must not reference `ApprovalCoordinator` or `PhoneNotifications`.
- **Spec.** Section 3.7 as amended, K1, K2, D3, D4. Read `EventServer.swift` first and match its
  socket setup (`:20-46`), not its read loop.
  - `final class DecisionServer`:
    `init(path: String, limits: Limits = Limits(), peerAllowed: @escaping (uid_t) -> Bool = { $0 == getuid() }, handler: @escaping (Data, Connection) -> Void)`,
    `static var socketPath: String` (`decide.sock` inside `Paths.support`), `start() throws`,
    `stop()`. `Limits` holds the line cap (128 KB), the read timeout (2 s) and the connection cap
    (8), so tests can shorten the timeout.
  - `final class Connection`: `func finish(_ decision: ReplyDecision?)` and
    `var onGone: (() -> Void)?`. `ReplyDecision` is the merged type (`RelayProtocol.swift:348`).
  - `start()`: create the socket, set close-on-exec before anything else, `unlink` the path, bind,
    `chmod` 0600, listen, accept on a private queue. A path too long for `sockaddr_un` throws.
    `start()` while listening does nothing.
  - Each accepted connection: set close-on-exec and `SO_NOSIGPIPE` at once; refuse it unless
    `peerAllowed(uid from getpeereid)`; refuse it when the cap is reached; read one line within
    the read timeout. The line ends at the first newline, which must be the last byte received. No
    newline within the cap, a byte after the newline, or the timeout: close.
  - A good line goes to `handler` on the main queue, without its newline. `onGone` is set by the
    handler and is called on the main queue, once, if the peer closes or sends any further byte
    before `finish`.
  - `finish(.allow)` writes `{"d":"allow"}\n`, `finish(.deny)` writes `{"d":"deny"}\n`, and both
    then close immediately. `finish(nil)` closes without writing. Only the first call does
    anything; it is safe from any thread and after the peer has gone. Every refusal above also
    closes without writing. The type has no other write to a connection.
  - `stop()`: stop accepting, close the listening socket, `unlink` the path, and close every open
    connection without writing. `deinit` stops.
  - It starts no process, passes no descriptor anywhere and logs nothing from a request.
- **Acceptance:** the two commands above; the cases in 6.5.2.

#### WP-R6b - Pending table, coordinator, and the seam on `PhoneNotifications`

- **Owns (new):** `Sources/Bellhop/ApprovalPending.swift`,
  `Sources/Bellhop/ApprovalCoordinator.swift`; `Tests/BellhopTests/ApprovalPendingTests.swift`,
  `Tests/BellhopTests/ApprovalCoordinatorTests.swift`, `Tests/BellhopTests/ApprovalFixtures.swift`.
  **Edits:** `Sources/Bellhop/PhoneNotifications.swift`,
  `Tests/BellhopTests/PhoneNotificationsTests.swift` (new tests only; no existing test changes).
- **Depends on:** main only. Must not reference `DecisionServer`.
- **Spec, the seam on `PhoneNotifications`** (D1, D5, D7, 5.1.2 items 3, 6 and 10):
  - `struct ApprovalLink { let config: RelayConfig; let keys: RelayKeys; let transport: AlertTransport }`
    and `var approvalLink: ApprovalLink?`: nil unless a record is loaded, it has a phone key, it is
    not paused and `pendingStop` is nil.
  - `var onApprovalLinkChange: (() -> Void)?`, not observed. Called on the main actor after
    anything that can change what `approvalLink` returns: every `apply`, `stopPublishing`, and the
    clearing of `pendingStop`. Calling it when nothing changed is allowed; the coordinator compares.
  - `func sendApprovalAlert(sessionID: String, bucket: String, requestID: String) async -> Bool`.
    Needs a link. Admits through the existing limiter with `approval: true`; publishes
    `AlertMessage(kind: .needsYou, agentLabel: SoundAgent.label(bucket), requestId: requestID)` to
    the alert topic with no session title; audits `alert_sent` or `relay_error`. On success it
    cancels a waiting plain alert for that session and notes the claim time. It is not tracked
    under the session's own pending slot, because `transition` cancels that slot on every phase
    change (`:299`); pause, disconnect and a record change still cancel it.
  - The wait: in `transition`, an attention alert for an agent whose approval is on in a record
    with a phone key first sleeps `approvalGrace` (3 s) through a new injected
    `sleep: (TimeInterval) async throws -> Void` (default `Task.sleep`, as `PhonePairing.init` has,
    `PhonePairing.swift:83`), inside the session's existing pending task so every existing cancel
    still applies. An attention transition within `approvalGrace` of a claim for that session sends
    nothing. Other moments, and agents with approval off, behave exactly as before.
  - `func setApprovalEnabled(_ enabled: Bool, bucket: String) throws`: `claude` or `codex` only;
    turning on throws the new `Failure.approvalUnavailable` and writes nothing when the record has
    no phone key; otherwise saves through the existing `update` path and audits `approval_on` or
    `approval_off`.
  - `Preferences` gains `canApprove: Bool` and `approvalEnabled(bucket:) -> Bool`, for R7's row.
  - `alertTitle` becomes internal (it is `private static` today).
- **Spec, the pending table** (`ApprovalPending.swift`): a value type with no I/O and no tasks; the
  clock is a parameter. It holds, per `rid`, the `PendingRequest`, what the audit needs (agent,
  tool, category), a bad-signature count, whether an acknowledgement was sent, and how it ended.
  It also keeps the arrival times of the last 10 s of lines.

| Call | Does |
|---|---|
| insert | adds a waiting entry; a `rid` already present is refused |
| handle a line with a record and a clock | calls `ReplyVerifier.check` on its `PendingRequest`s and maps the result (next table); never re-implements a step |
| expire at a time | returns each `rid` that was waiting and is past its deadline, once; the coordinator calls it before every handle and on every timer wake |
| cancel one, cancel all | marks waiting entries ended and consumed; returns their `rid`s |
| note a line at a time | true when more than 30 lines arrived in the last 10 s |
| remove all | empties the table |

| Verifier says | The table | Result for the coordinator |
|---|---|---|
| accept | marks the entry consumed and delivered, acknowledgement sent | deliver this decision to this `rid` |
| `bad_sig` | counts it for the `rid` the line names; on the fifth marks the entry consumed and ended | rejected; on the fifth also "struck out", acknowledge `rejected` |
| `expired` (past the deadline, not yet delivered) | marks it ended | late; acknowledge `late` the first time only |
| `replay` for an entry that ended without a delivery | nothing | late; acknowledge `late` the first time only |
| `replay` for a delivered or struck-out entry | nothing | late; no acknowledgement |
| `unknown_rid`, `wrong_pairing`, `malformed` | nothing | rejected with that reason; no acknowledgement |

- **Spec, the coordinator** (`ApprovalCoordinator.swift`): `@MainActor final class`, built from
  `notifications: PhoneNotifications`, `presence: PresenceSource`, `clock: RelayClock`, an
  injected `sleep`, an injected source of random bytes, `title: (String) -> String`,
  `audit: (RelayAuditEntry) -> Void` and `setListening: (Bool) -> Void`. One entry point:
  `func receive(_ line: Data, finish: @escaping (ReplyDecision?) -> Void) -> () -> Void`. It
  follows 5.1.5 step for step. Its invariants, each tested:
  - `finish(.allow)` and `finish(.deny)` are called only for a verified reply to that waiter's own
    `rid`. Every other path calls `finish(nil)`. Each waiter gets exactly one `finish`.
  - Verification always uses `approvalLink` as read at that moment.
  - Every admitted request calls `finishApproval()` exactly once.
  - All I/O goes through the link's transport, `PhoneNotifications`, the presence source and the
    audit closure. No `UserDefaults`, no files, no `Logger` call with a topic, key or request text.
  - Acknowledgements are published after the waiter is answered and never delay it; a failed one
    is audited and dropped.
- **Shared fixtures** (`ApprovalFixtures.swift`, internal so R6c can use them): a manual scheduler
  that backs both the fake clock and the injected `sleep` (advancing it moves `uptime` and wakes
  the sleepers that are due, in order); a fake transport that records publishes, exposes the
  stream it handed out, can fail a chosen publish, can fail or end the stream, and signals each
  change; an in-memory secret store; a settable presence; a waiter probe that records every
  `finish`; a "phone" that opens the published box, computes `ct` from the exact plaintext and
  signs with `RelayTestPhone`.
- **Acceptance:** the two commands above; the cases in 6.5.1, 6.5.3 and 6.5.4. Every test of
  `PhoneNotificationsTests` that exists today passes unchanged.

#### WP-R6c - Wiring and the hook end to end

- **Edits:** `Sources/Bellhop/App.swift`. **Owns (new):**
  `Tests/BellhopTests/ApprovalEndToEndTests.swift`.
- **Depends on:** R6a and R6b, both merged into its worktree (merge, never rebase).
- **Spec.**
  - One internal function in `App.swift` builds the pair from its edges and a socket path: a
    `DecisionServer` whose handler passes the line to `ApprovalCoordinator.receive` and stores the
    returned closure in `connection.onGone`, and a coordinator whose `setListening` starts or stops
    that server. A failed `start()` is logged with `NSLog`, as for `EventServer` (`App.swift:49-53`),
    and leaves approval unavailable.
  - `AppDelegate` calls it after `PhoneNotifications` is built (`App.swift:64-66`) with
    `SystemPresence()`, the same clock and audit closure, `DecisionServer.socketPath`, and a title
    closure that looks the session up in the store and applies `PhoneNotifications.alertTitle`
    (empty when there is none). It keeps both alive.
  - Snapshot mode returns before the delegate exists (`App.swift:10-14`), so it never listens.
  - Nothing else changes: no settings row, no hook install, no `UserDefaults`.
  - The end-to-end test calls the same function with the R6b fixtures and a socket under a temp
    home, then runs the built `bellhop-hook` against it (6.5.5).
- **Acceptance:** the two commands above; the cases in 6.5.5. After it, with a default record,
  `decide.sock` does not exist in the support directory.

### Wave 3

#### WP-R7 - The "Approve from phone" switch, hook entries, docs

#32 delivered most of the original R7: the Phone page, the pairing sheet, the routes, the
snapshots, the app wiring for alerts and the README's "Phone alerts". What is left is small and
depends on R6 for everything that makes the switch safe to add. R7 gets its own planning pass
(its workstream item says so); this is what that pass can rely on.

- **What R6 gives R7.**
  - `PhoneNotifications.setApprovalEnabled(_:bucket:)`: the only writer of the switch. It refuses
    a pairing with no phone key.
  - `Preferences.canApprove` and `Preferences.approvalEnabled(bucket:)`: what the row shows.
  - A coordinator that arms and disarms itself from the record. R7 calls nothing on it and starts
    no server: saving the switch is enough for `decide.sock` to appear or disappear.
- **What R7 adds.**
  - A switch row "Approve from phone" on the Phone page, per agent, **off by default**, shown only
    when `canApprove`. With a manual pairing there is no switch, only a line saying approval needs
    QR pairing. The Codex switch is offered too, since spike S5 passed (H1, 3.10). No category or
    shell switch (D14).
  - `PhoneSettingsAction` gains the toggle; `PhoneSettingsModel` calls `setApprovalEnabled`.
  - Hook entries. On: save the switch, then run `bellhop-hook approve-install <agent>`; if that
    fails, switch back off and say so. Off: save the switch first (the socket stops at once), then
    `approve-uninstall <agent>`. Disconnect: `approve-uninstall` for both agents. `Hooks.run`
    passes one argument today (`IslandController.swift:1489-1494`); these commands take two.
  - A footer under the switch in plain words: what can be approved (edits and reads inside the
    project), what never can (shell commands, anything outside the project), and that a request
    you do not answer stays at the terminal.
  - A way to open `relay-audit.jsonl` ("Show Phone Relay Log"), snapshots of the new row in both
    states and for a manual pairing, the README's approval section with the residual risks of
    section 10, and the `docs/TODO.md` pointer.
- **End conditions added after S2 and S5.** These change `ApprovalCoordinator`, so they ride with
  the R7 package that owns it (in the approvals UX plan, WP-R7-3). They are requirements 3 and 4 of
  the spike decisions under WP-R0. Both end a waiting request the way every other non-answer ends
  it: the waiter gets `finish(nil)` exactly once, `finishApproval()` is called once, the reply
  stream is closed when no request is left, and the audit reads `local_answer`.
  - **Requirement 3 (both agents): a local answer does not end the hook** (S2 B), so no EOF
    arrives and the request would sit until its expiry. The coordinator ends a waiting request,
    with no decision, when its session moves on: the matching `PostToolUse` (same session, same
    tool; also the same canonical `tool_input` digest when the event carries the input, because a
    `PermissionRequest` has no `tool_use_id`, C1), the `PermissionDenied` or denial event for it,
    `Stop`, `UserPromptSubmit` or `SessionEnd` for that session. The coordinator learns of these from
    the events the store already receives; the wiring is a new entry on it that takes the agent,
    the session id and the event name. The phone must then see the request as answered on the Mac:
    the acknowledgement for a request ended this way is `late`, and a reply that arrives after it
    is acknowledged `late` once, as today (6.5.3 row 21).
  - **Requirement 4 (Codex only): return to the Mac.** Codex's own prompt is hidden while its hook
    runs (X5), so the coordinator ends every waiting Codex request with no decision when presence
    flips from away to present. Codex then shows its own prompt within 1 s (S5 run D). Claude's
    requests are not ended by presence: its prompt is live throughout (C4), and a later local
    answer is requirement 3. This needs the coordinator to see presence change, not only to ask
    `isAway` at admission; it reuses the presence source it already holds.
  - Tests: for requirement 3, each listed event ends a waiting request unanswered with audit
    `local_answer`; an event for another session, or a `PostToolUse` for another tool, ends
    nothing; a request ended this way gets exactly one `finish` and one `finishApproval`; a valid
    reply afterwards gives no decision and one `late` acknowledgement. For requirement 4: a
    flip from away to present ends every waiting Codex request and no Claude request; a flip from
    present to away ends nothing; a Codex request admitted while present is still impossible
    (the away rule).
- **Files (indicative; all outside R6's):** `PhoneSettingsView.swift`, `PhoneSettingsModel.swift`,
  `SettingsTypes.swift`, `SettingsModel.swift`, `IslandController.swift`, `Snapshot.swift`,
  `Tests/BellhopTests/PhoneSettingsModelTests.swift`, `README.md`, `docs/TODO.md`.
- **Acceptance:** the two commands above; `.build/release/Bellhop --snapshot <dir>` renders the new
  shots and they are looked at; a model test shows the switch off after pairing, absent for a
  manual pairing, and back off when `approve-install` fails;
  `grep -rn "UserDefaults" Sources/Bellhop/Relay*.swift Sources/Bellhop/Phone*.swift Sources/Bellhop/Approval*.swift Sources/Bellhop/DecisionServer.swift`
  prints nothing.

### After the last package

One reviewer (Opus) gets the diff, this plan and the playbook, with a security brief: try to
obtain an `allow` without a valid signature; try to make the fast path print anything; try to get
a secret into `relay-audit.jsonl`, `UserDefaults`, a log line or a snapshot. For R6 also: try to
make the app write anything to `decide.sock` other than the two reply lines; try to get an allow
after a pause, a disconnect or the expiry, with a manual pairing, or for a shell, MCP or
folder-wide search request; try to leave a second holder on the listening socket.

## 6. Test plan

### 6.1 Cross-implementation vectors (Swift in R1, JavaScript in R3)

Test input only: `S` = the 32 bytes `00 01 02 … 1f`. These are published test values, not
secrets.

| Item | Expected |
|---|---|
| `pid` | `2f250188ab592766` |
| alert topic | `bh4tghqz6hchxoiqbbpajhdcgsm57hxvgb` |
| data topic | `bhmhnrvqry27342t5gfm5zqer344etqywq` |
| reply topic | `bhs3hqweztwu5b5fxfauxvveh4xdoox5xj` |
| Box: plaintext `{"v":1,"t":"req","rid":"AAECAwQFBgcICQoLDA0ODw"}`, nonce `000102030405060708090a0b`, aad `bellhop-v1|2f250188ab592766|req` | `AAECAwQFBgcICQoLX9Cs9i7SPLxs3dl08iwDlxF7iwTrw8BO34Xf9LvyFY87EVCl3mY9AYDRSXiFrvj2VHaHqSLhmXb5Ymm0FVR-nA` |
| Ack MAC over `bellhop-ack-v1\n2f250188ab592766\nAAECAwQFBgcICQoLDA0ODw\napplied` | `kj2tK4yTxNC6R2SgQXMmddLlo5GRz980iG4pvU1QoCo` |
| Digest of `{"command":"swift build"}` | `fd1c157696e244f51fc014c5adb8facb307c83a62d0eeee2b3bce56804f02473` |
| `ct` of the box plaintext above (SHA-256 hex of its bytes) | `0153e2d843de64488a0fafa5f0223e96142fb5ba2b456fa86a29159e98b2bfbb` |
| Phone public key (X9.63, base64url) | `BKj7e2OSpZh7jVtS6X-gFBBwdp7YMtmR7DbC9B8NUnRBF_mtQ6pXEz69SEEfANb0SAwGRGHfg7QPHQIpwPsVAA4` |
| Signature over `bellhop-reply-v2\n2f250188ab592766\nAAECAwQFBgcICQoLDA0ODw\nallow\n01a24721-2116-74f2-9ae4-2f61b5d05648\n<digest above>\n1796472000\n<ct above>` | `4hcCNxq4H5labadV7Fmws6obgkRmS2b9EeuZZI3Bhq7DRmiIU08AKgSZ8ArzaVJI6GVT9keQOPbB7rWPD6W_4g` must **verify**, and must fail if `ct` is any other value |
| `nMac` = bytes `20 21 … 3f`; commitment `hex(SHA256("bellhop-commit-v1" \|\| nMac))` | `fe9503d62f1f2788680b2a092d63da88f14992c1a16ed469fcf8f7639eabe41e` |
| Comparison code for `nMac`, `nPhone` = bytes `40 41 … 5f`, and the public key above | `576511` |
| Commit box (`{"c":<commitment>}`, kind `commit`, same nonce as the box row) | `AAECAwQFBgcICQoLX9C59i7BdvshytNl5H9A0ww_y1q32cxUrqao1sq8dq1PRVeNpQ80fPCpQAWi6Lu6fYyJfHayQhSMxriuAJAgMHcEMIWyDb8UqdG3nf0ZHHXQS69UYMVg0Q` |
| Reveal box (`{"n":<base64url nMac>}`, kind `reveal`, same nonce) | `AAECAwQFBgcICQoLX9C09i7BWd1dlqov0SU43F42sj7gk7YvrrHWzbv9CaM0Rn24xAQdCa-mNk224Irhc8uQvyk_WyA6K5lh5ghuNP1P3Q` |
| Hello box (`{"n":<base64url nPhone>,"pub":<public key above>}`, kind `hello`, same nonce) | `AAECAwQFBgcICQoLX9C09i7BQdtevLJm0g8g3lkQqjj_ra4pr4vOhrjXEaU3I2W6x28FC6jxLga5vYLnc8vBajD-RlXQ3JzSXJR8Z1k1JevrX_c_yzy1VatcYg98_KGLDJl2_G_Unar25iJZN9P_oO0p_MYXpABGvOkdS4joCeXRLpQUpofDyRJdFU7OMKPFDpI6Sf9rGzIJtKa0KYp3bzVXACqGa6c0QAGkfkLjGg` |

Swift verifies the signature vector; JavaScript also signs with a fresh key and verifies its own
output, and the two suites share every other row.

### 6.2 Reply verification (R1), one row per case

| Case | Expect |
|---|---|
| valid `allow`, valid `deny` | accept |
| **forged signature** (one bit flipped; signature by another key; all zeros; 63 and 65 bytes) | `bad_sig` / `malformed` |
| signature valid for `deny`, field says `allow` | `bad_sig` |
| **wrong session**: valid signature made with another `sid` | `bad_sig` |
| **changed command**: same `rid`, pending entry has a different digest | `bad_sig` |
| **re-sealed text**: same `rid`, `sid`, digest and `exp`, but the phone signed a different `ct` than the pending entry holds | `bad_sig` |
| **replayed reply**: same line twice | second is `replay` |
| **expired**: clock one second past expiry | `expired` |
| unknown `rid`; other pairing's `p` | `unknown_rid`; `wrong_pairing` |
| extra field, missing field, wrong types, `d` = `"always"`, body over 512 bytes, line over 4,096 bytes, invalid UTF-8, ntfy `event` not `message` | `malformed` |

### 6.3 Policy and redaction (R2)

- Positive: an `Edit` inside the project while away with approval on is eligible; a `Read` too.
- Negative, each with its reason: not away; approval off; paused; no phone key; `WebFetch`; `mcp__ide__executeCode`, `mcp__shell__run`, `mcp__github__create_issue` and a benign `mcp__x__y`, each `unsupported_tool` even with net on; `AskUserQuestion`; `permission_mode` `plan`; oversize input;
  detail over 2,600 bytes.
- Adversarial paths: `../outside`; absolute path outside; a symlink inside the project pointing
  out; `cwd` equal to home; `./.git/hooks/pre-commit`; `.env.local`; `.github/workflows/ci.yml`;
  `CLAUDE.md`; a path with `..` that lands back inside (eligible).
- Shell is never remote: every command-running tool name (`Bash`, `BashOutput`, `KillShell`,
  `shell`, `shell_command`, `exec_command`, `local_shell`, `unified_exec`, `write_stdin`) gives
  `shell_not_remote` for any input, oversize or missing input, and any config, after the gates; the
  glob-in-a-path command that ran code in review three; names that merely look close are not shell
  tools; there is no `shell` category, default or audit value; an old
  stored `shell` key decodes and is ignored; the page refuses a request whose `cat` is `shell`.
- Globs, for a `Grep` `glob`: refused: `.e*`, `*.pe*`, `.gi*/config`, `.en*`, `.git/**`, `**/.ss*/*`,
  `*`, `*.md`, `*rc`, any `\`, `?` or `[`, a glob of only `**` forms; eligible: `*.swift`,
  `Sources/**/*.swift`, `src/**/*.{swift,m}`, `*.html`.
- Globs, for a `Glob` `pattern` (2026-12-07, owner): eligible: `**`, `**/**`, `*`, `*.md`, `*.json`,
  `*rc`, `src/*`, `file?.swift`; refused: `**/.env`, `**/*.pem`, `id_*`, `.ssh/**`, `.git/**`, `.e*`,
  `.*`, `*.?em`, any `\`, a pattern or `path` that starts outside the project.
- `Grep` (2026-12-07, owner): no `path`, a directory and a file are all eligible, and the phone is
  shown the folder; a `path` that is protected (`.envrc`, `.env`, `.npmrc`, `~/.ssh`,
  `.claude/settings.json`) or outside the project is refused; a protected or broad `glob` is refused.
  Bash and every `mcp__` tool stay refused, and so does a missing or non-object `tool_input`.
- Newly protected, each refused for `Edit`, `Write`, `Read`, `Grep`, `Glob` and `apply_patch`,
  in any case: `.mcp.json`, `.husky/*`, `.cargo/*`, `.yarnrc.yml`, `.pre-commit-config.yaml`,
  `build.rs`, `CLAUDE.local.md`, `.mise.toml`, `.bundle/*`; look-alikes stay eligible.
- Patch and path hardening: `apply_patch` with CRLF, indented, mis-spaced and run-together headers,
  and with a `workdir` or `cwd` other than the session's; a `cwd` of `/Users`; a project or path under
  `~/Library`; `Grep` with a protected `glob` (also spelled with `?`, `[` or a wildcard dot segment); `Edit` with `replace_all`.
- Redactor: one positive per pattern in 3.4; negatives: a 40-character English sentence, a UUID,
  a short hex colour, a file path. A hit makes the request ineligible with reason `secret`.
- Rate limiter: 5th concurrent, 7th in 10 minutes for one session, 31st in an hour are refused;
  time passing restores them. Alert bucket: the 11th alert in a burst is held and the next is
  coalesced; the 201st publish in a day is dropped.

### 6.4 Hook end to end (R4, `scripts/test-hook.sh`, hermetic under `BELLHOP_HOME`)

A small fake app (a script listening on `decide.sock`) stands in for Bellhop. `bellhop-hook` is an
executable target, so the unit-test target cannot import `Await.swift`; its pure parts (reply
parsing, the request line, the alarm and path rules) are covered only through this script, and
the BELLHOP_HOME-gated override (`BELLHOP_APP_PATH`, `BELLHOP_AWAIT_ALARM` ignored without
`BELLHOP_HOME`) cannot be driven without touching the real home. Accepted gap, no refactor.
Extra cases: a reply followed by any further byte (`allow` then `deny`) gives no output; a process
that listens, forks and execs the expected binary while the child answers gives no output
(listener inherited by the exec or not); `codex-install` trusts an existing `codex-await` entry.

| Case | Expect |
|---|---|
| Fast path, every event name including `PermissionRequest`, app up and app down | exit 0, stdout empty (unchanged contract) |
| `await`, fake answers `allow` | exact allow JSON, exit 0 |
| `await`, fake answers `deny` | exact deny JSON, exit 0 |
| `await`, fake answers `none`, garbage, `{"d":"allow","x":1}` twice, or closes | stdout empty, exit 0 |
| `await` and `codex-await`: a reply line followed by any byte before EOF (`allow` then `deny`, `allow` twice, `allow` then junk, `allow` then a byte 500 ms later), or a reply line with no EOF within 2 s | stdout empty, exit 0; the held case gives up at about 2 s, not at the alarm |
| `await` and `codex-await`: a reply line, then the app shuts down its write side | exact allow JSON |
| `await`, no socket (**relay/app down**) | stdout empty, exit 0, under 100 ms |
| `await`, peer is not the expected executable | stdout empty, exit 0 |
| `await`, fake never answers (**hook timeout**; self-alarm shortened by a test-only env var honoured only with `BELLHOP_HOME`) | stdout empty, exit 0 at the alarm |
| `await` with non-JSON stdin, and with a `Stop` event | stdout empty, exit 0, no connection made |
| `approve-install claude` then `status`, then `approve-uninstall claude` | one extra `PermissionRequest` entry with timeout 320; removal restores the previous bytes |
| `uninstall` with an `await` entry present | both entries gone; other hooks untouched |
| `approve-install codex` | entry with timeout 140; exit code follows the existing Codex table |

### 6.5 Approval path (R6a, R6b, R6c)

Rules for every test here:

- **Fake clock.** Time is the manual scheduler in `ApprovalFixtures.swift`: it is the `RelayClock`
  and the injected `sleep`. Expiry (300 s, 120 s), the 5 s open check, the 3 s alert wait, the 30 s
  stream linger, the 10 s flood window and the 5 minute block are all crossed by advancing it.
- **No sleeps over 100 ms.** No test sleeps to let something happen. Tests wait on events: the
  fake transport's change signal, the waiter probe, a process exit. The only real waits are the
  server's read timeout, shortened to 50 ms through `Limits`, and 10 ms polls for a helper's socket
  file. A blocking client read carries a 2 s receive timeout as a failure bound; it elapses only
  when the test fails.
- **Fake transport.** Nothing makes a network request. No test touches a Keychain, posts a
  notification or opens a URL.
- Suites that drive the main actor carry `.timeLimit(.minutes(1))`, as `PhonePairingTests` does.
- Sockets live under a short temp directory made with `mkdtemp` in `/tmp` (a socket path holds 103
  bytes; `scripts/test-hook.sh` does the same) and are removed afterwards. The real home, the real
  `~/.claude` and the real support directory are never used.

Where each required case lives:

| Case | Tests |
|---|---|
| A replay attack | 6.5.1 rows 3 and 4; 6.5.3 rows 6 and 7 |
| An expired request | 6.5.1 rows 5 and 6; 6.5.3 rows 9 and 10; 6.5.5 row 3 |
| A second reply | 6.5.1 row 3; 6.5.3 row 8 |
| A reply for an unknown id | 6.5.1 row 7; 6.5.3 row 11 |
| The flood limit | 6.5.1 row 10; 6.5.3 row 13 |
| Socket peer checks | 6.5.2 rows 10 to 12; 6.5.5 rows 5 to 7 |
| Phone disconnected mid-request | 6.5.3 rows 17 to 20 |
| Approvals unavailable with manual pairing | 6.5.3 row 22; 6.5.4 rows 7 and 9; 6.5.5 row 4 |
| The hook end to end over a temp `BELLHOP_HOME` | 6.5.5 |

#### 6.5.1 Pending table (R6b, `ApprovalPendingTests`; pure, with `RelayTestClock` and `RelayTestPhone`)

| # | Case | Expect |
|---|---|---|
| 1 | Signed `allow`; signed `deny` | deliver with that decision; the entry is consumed before the call returns |
| 2 | Two entries, replies arrive crossed | each `rid` gets its own decision |
| 3 | **Second reply**: the accepted line again; then a signed `deny` for the same `rid` | both are late with reason `replay`; no decision, no acknowledgement |
| 4 | **Replay across requests**: A delivered, B waiting, A's line again; B's `rid` with a signature made over A's fields | the first is late; the second is `bad_sig`; B is still waiting |
| 5 | **Expired**: clock at the deadline, `expire` called | returns the `rid` once; a second call returns nothing |
| 6 | **Expired, timer not yet run**: clock one second past the deadline, a valid reply handled without calling `expire` | late with reason `expired`, acknowledge once; a second such reply: no acknowledgement; never a decision |
| 7 | **Unknown id**: a correctly signed reply for a `rid` never inserted; another pairing's `p`; a malformed line | rejected `unknown_rid`, `wrong_pairing`, `malformed`; nothing changes |
| 8 | Four bad signatures, then a valid reply | four rejections, then deliver |
| 9 | Five bad signatures, then a valid reply | the fifth strikes the entry out; the valid reply is late with no acknowledgement |
| 10 | **Flood**: 30 lines within 10 s, then a 31st; 31 lines spread over 11 s | true only on the 31st inside the window; false when spread |
| 11 | Cancel one, then its valid reply; cancel all | late, acknowledge once; every waiting `rid` returned |
| 12 | Insert a `rid` already present | refused; the first entry is untouched |

#### 6.5.2 Decision server (R6a, `DecisionServerTests`; real sockets under a temp directory)

| # | Case | Expect |
|---|---|---|
| 1 | Client sends one line; handler calls `finish(.allow)`; the same with `.deny` | the handler gets the line without its newline, on the main queue; the client reads exactly `{"d":"allow"}\n` (or the deny line) and then EOF |
| 2 | `finish(nil)` | the client reads EOF and no byte |
| 3 | `finish` twice: allow then deny; nil then allow | only the first takes effect; the client never sees a second byte |
| 4 | A 120 KB line (the hook's own ceiling, `Await.swift:18`); a line with no newline past 128 KB | the first is handled; the second is closed unanswered and the handler never runs |
| 5 | A request followed by a byte in the same write; two lines | closed unanswered; the handler never runs |
| 6 | A client that connects and sends nothing (read timeout set to 50 ms) | closed unanswered; the handler never runs |
| 7 | The client closes before `finish` | `onGone` runs once on the main queue; a later `finish(.allow)` writes nothing and nothing crashes |
| 8 | The client sends a byte while it waits | closed unanswered; `onGone` runs once |
| 9 | Eight connections held, a ninth arrives; one of the eight finishes, a tenth arrives | the ninth is closed unanswered and never reaches the handler; the tenth is handled |
| 10 | **Peer check**: `peerAllowed` returns false | closed unanswered; the handler never runs |
| 11 | **No helper holds a connection**: with a connection waiting, the test starts `/bin/sleep` with plain `posix_spawn` (which inherits anything not close-on-exec), then calls `finish(.allow)` | the client reads the line and then EOF while the child is still alive |
| 12 | The socket file's mode; a stale socket file at the path; a path over 103 bytes | 0600; `start()` replaces the stale file; the long path throws |
| 13 | `stop()` with a connection waiting, then `start()` again | the waiting client reads EOF and no byte; the path is gone and a connect fails; after the restart a new client is served |

#### 6.5.3 Coordinator (R6b, `ApprovalCoordinatorTests`; a real `PhoneNotifications` over the fixtures)

The record is a QR-style one (phone key from `RelayTestPhone`) with approval on for Claude, the
presence says away, and the request is an `Edit` inside a temp project, unless a row says otherwise.
"Unanswered" means the probe saw `finish(nil)` exactly once.

| # | Scenario | Expect |
|---|---|---|
| 1 | Happy path, signed `allow` | one `stream` call on the reply topic with `since` `30s`; nothing published before `open`; then one publish on the data topic whose box opens to the expected detail (22-character `rid`, the session id, `Claude`, tool, `edit`, the policy's `show`, `digest` equal to `canonicalDigest`, `exp` 300 s ahead); then one on the alert topic reading `Claude needs you` with `click` ending `#r=<rid>`; the waiter gets `.allow` once; an `applied` acknowledgement that verifies under `K_ack`; audit `approval_requested`, `reply_accepted`, `decision_delivered` |
| 2 | Signed `deny` | the waiter gets `.deny` once |
| 3 | Codex request | `exp` 120 s ahead; unanswered when the scheduler reaches 120 s |
| 4 | The `open` line | never audited as a rejected reply |
| 5 | Two sessions waiting, replies crossed | each waiter gets its own decision; one `stream` call serves both |
| 6 | **Replay attack**: the accepted line fed again | no second `finish`, no second acknowledgement; audit `reply_rejected` with `replay` |
| 7 | **Replay against another request**: A answered, B waiting, A's line again; a reply naming B signed over A's fields | B's waiter is untouched both times |
| 8 | **Second reply**: a signed `deny` after the `allow` was delivered | nothing further reaches the waiter or the data topic |
| 9 | **Expired**: the scheduler reaches the deadline; then a valid reply; then another | unanswered; audit `expired`; one `late` acknowledgement, not two |
| 10 | **Expired, timer not yet run**: the clock is moved past the deadline without waking the timer, then a valid reply | never `.allow`; unanswered |
| 11 | **Unknown id**: a correctly signed reply for a `rid` that was never issued | the waiting request is untouched; no acknowledgement; audit `unknown_rid` |
| 12 | Five bad signatures for one `rid`, then a valid reply | unanswered at the fifth; one `rejected` acknowledgement; the valid reply changes nothing |
| 13 | **Flood**: 31 lines inside 10 s with two requests waiting; a new request 4 minutes later; another after 5 minutes | the stream is ended; both unanswered; audit `flood`; the request inside the block is unanswered with nothing published; the one after it is published |
| 14 | The stream never opens: 5 s pass with no `open` | unanswered; nothing on the data or alert topics; audit `relay_error` |
| 15 | The detail publish throws; the alert publish fails | unanswered each time; in the first case no alert is published |
| 16 | **Relay drops mid-request**: the stream throws, and separately ends, while a request waits | unanswered; no second `stream` call for it |
| 17 | **Phone disconnected mid-request**: `unpair()` while a request waits; then a reply signed by the old key arrives on the old stream | unanswered; the stream is ended; `setListening(false)`; the late reply changes nothing and is never verified against a kept key |
| 18 | Disconnect, pair a different phone, then the old phone's reply for a new request's `rid` | `bad_sig`; that reply does not answer the waiter |
| 19 | Pause mid-request, with the Keychain save succeeding and with it failing (`pendingStop`) | unanswered; stream ended; `setListening(false)` in both |
| 20 | Any other change to the record mid-request (an alert switch) | unanswered |
| 21 | The waiter goes away first (local answer); then a valid reply | audit `local_answer`; no `finish` with a decision; one `late` acknowledgement |
| 22 | **Manual pairing**: a record with no phone key, also with `approval` planted on for Claude | `setListening` is never called with true; a request handed in anyway is unanswered with no `stream` call and no publish |
| 23 | Approval off (the record as pairing leaves it); then `setApprovalEnabled(true, "claude")`; then false | not listening and a request is unanswered with nothing published; `setListening(true)`; `setListening(false)` |
| 24 | **Never remote**, one row each: `Bash`; `mcp__x__y`; `Grep` on `~/.ssh`; `Glob` of `**/.env`; `WebFetch`; `permission_mode` `plan`; oversize input; a path outside the project; not away | unanswered; no `stream` call; nothing published; audit `approval_skipped` with the policy's reason |
| 25 | A bad waiter line, one row each: not JSON; `v` 2; `agent` `other`; no `session_id`; a `session_id` holding a newline; `tool_input` that is a string | unanswered; nothing published |
| 26 | Five requests at once | the fifth is unanswered with nothing published; after the four end, a new one is admitted (`finishApproval` balanced on every end in this table) |
| 27 | Stream lifetime: a second request while the stream is open; 30 s after the last one ends; a request after that | no new `stream` call; the stream is ended; a new `stream` call |
| 28 | What leaves in clear text: a planted command, file path, session title and session id | in no published field outside the sealed box, and in no audit entry beyond the 8-character session prefix |

#### 6.5.4 The seam on `PhoneNotifications` (R6b, new tests in `PhoneNotificationsTests`)

| # | Case | Expect |
|---|---|---|
| 1 | Approval off: an attention transition | published at once; no sleep is requested (today's behaviour) |
| 2 | Approval on for the agent: an attention transition | a 3 s sleep is requested; nothing is published until the scheduler passes it; then the plain alert goes out |
| 3 | During that wait, `sendApprovalAlert` succeeds | exactly one publish: `Claude needs you`, priority 4, fields `topic`, `title`, `message`, `priority`, `click`, with `click` ending `#r=<rid>` and no session title even with "Session name on lock screen" on; passing the 3 s publishes nothing more |
| 4 | `sendApprovalAlert` first, then the attention transition within 3 s; again after 3 s | the first transition publishes nothing; the later one does |
| 5 | `sendApprovalAlert` when the publish fails | false; the waiting plain alert still goes out |
| 6 | Finished and error transitions with approval on | never delayed |
| 7 | **Manual pairing** (no phone key), also with `approval` planted on | `approvalLink` is nil; attention alerts are not delayed; `sendApprovalAlert` is false with nothing published |
| 8 | Paused; pause with the save failing; disconnect; the stored record unreadable | `approvalLink` is nil and `onApprovalLinkChange` ran each time |
| 9 | `setApprovalEnabled(true, "claude")` on a manual pairing; on a QR pairing; then false; with bucket `other` | throws `approvalUnavailable` and the stored record is unchanged; stored `approval["claude"]` is true and audit has `approval_on`; false and `approval_off`; refused |
| 10 | A record as pairing leaves it | `Preferences.approvalEnabled` is false for both agents; `canApprove` matches the phone key |
| 11 | A phase change away from attention during the wait | the waiting alert is cancelled, as any pending alert is today |

#### 6.5.5 Hook end to end (R6c, `ApprovalEndToEndTests`)

The test builds the server and coordinator with the function `App.swift` uses, over the R6b
fixtures, listening at `<home>/Library/Application Support/Bellhop/decide.sock` for a temp home.
It then runs the built `bellhop-hook await` (found beside the test bundle, not through the working
directory) with `BELLHOP_HOME` set to that home, `BELLHOP_APP_PATH` set to the test process's own
executable (`Await.swift:74-81` honours it only with `BELLHOP_HOME`), `BELLHOP_AWAIT_ALARM` set to
20 so a broken run cannot hang, and a `PermissionRequest` on stdin. It waits for the process to
exit. The test plays the phone: it opens the published box and signs the reply. The hook's own
checks all run for real: the audit token, the executable path and the sole-holder scan.

| # | Case | Hook stdout, exit code |
|---|---|---|
| 1 | Eligible `Edit`, the phone signs `allow` | exactly the allow JSON of `Await.swift:10-11`; 0 |
| 2 | The phone signs `deny` | exactly the deny JSON of `Await.swift:12-13`; 0 |
| 3 | No reply; the scheduler passes the expiry | empty; 0 |
| 4 | **Manual pairing** | empty; 0; the socket file never existed |
| 5 | **Peer check, wrong executable**: `BELLHOP_APP_PATH` names another program | empty; 0; the coordinator never sees a request |
| 6 | **Peer check, second holder**: a helper process (`/usr/bin/nc -lU`, or `python3 -I` as `scripts/test-hook.sh` uses) is already listening on the path when the server starts and replaces it | empty; 0; the coordinator never sees a request |
| 7 | **Peer check, live child**: a `/bin/sleep` started through `Run.detached` after the server is listening is still alive during the run | the allow JSON; 0 |
| 8 | A `Bash` request | empty; 0; nothing published |
| 9 | `codex-await` with approval on for Codex, the phone signs `allow` | the allow JSON; 0 |
| 10 | Approval switched off while the hook waits | empty; 0 |

## 7. Final gates

1. `swift package clean && swift build -c release` prints zero warnings.
2. `scripts/test.sh` green (unit and hook).
3. `node --test docs/remote/` green.
4. Snapshot renders the Phone settings and pairing shots with the placeholder QR.
5. By hand, on the real machine, after pairing with a throwaway phone pairing:
   `defaults read dev.bellhop.app | grep -ci -E "relay|topic|ntfy"` prints `0`; the support
   directory contains no file holding the alert topic (`grep -rc` over it prints zeros);
   locking the screen with a request pending still delivers a decision; "Pause Phone Relay"
   makes the next `await` exit silently.
6. The reviewer's high-severity findings are resolved.

## 8. Risks and decisions

| # | Item | Decision |
|---|---|---|
| 1 | Reply authenticity with an untrusted relay | architect decided: ECDSA from a phone-held key, because button tokens are visible to the relay (3.2). |
| 2 | Where the phone-side code lives | architect decided: a static page on the project's GitHub Pages, because it adds no trusted party beyond the one shipping the binary and needs no app store (3.6). |
| 3 | Lock-screen content | architect decided: fixed generic strings; session name opt-in, because ntfy has no encryption (N2). |
| 4 | Posture storage | architect decided: Keychain, because same-user processes can write `defaults` (2.4). |
| 5 | Shell commands | architect decided: never remotely approvable in v1, because no denylist or allowlist can make an arbitrary command safe to approve on a phone (three review rounds each found a bypass). |
| 6 | Wait length | architect decided: 300 s Claude, 120 s Codex, because Claude's prompt stays live (C4, confirmed by S2). Codex's own prompt is hidden while held (X5, S5), so its wait stays short and ends when the user returns (WP-R7, requirement 4). |
| 7 | Reply stream lifetime | architect decided: on demand, because an always-open stream is a standing parser of hostile input and standing metadata. |
| 8 | Deny from the lock screen | architect decided: no, because a relay-forgeable deny is a second, weaker decision path for little gain. |
| 9 | iMessage | architect decided: dropped (1.4). |
| 10 | Free text | architect decided: out of scope; Remote Control for Claude (3.9). |
| 11 | Codex approval | architect decided: gated on spike S5 (3.10); S5 passed on 2026-12-07, so the switch is offered. |
| 12 | Certificate pinning, biometric gate | architect decided: not in v1 (3.9); listed as residual risks. |
| 13 | A second push service | architect decided: not now; `AlertTransport` is the seam. |
| 14 | The re-plan of WP-R6 after #32 | D1 to D17 in 5.1.4 are each marked architect decided, with the reason. Risks are in 5.1.6. |
| 15 | Spikes S2 and S5 | **resolved 2026-12-07** (H1 in 5.1.4): both passed; results under WP-R0. R7 offers the switch for Claude and for Codex, and adds the coordinator end conditions of requirements 3 and 4. |

## 9. One-time human setup (physical actions, not questions)

1. **Project owner, once:** in the GitHub repository settings, Pages -> "Deploy from a branch",
   branch `main`, folder `/docs`. This serves the Remote page at the default URL in 3.1.
2. **Each user, once per phone:** install the ntfy app; in Bellhop choose Settings > Phone >
   Pair; scan the QR with the phone camera; check that the six digits match and click Confirm on
   the Mac; tap "Subscribe in ntfy" on the phone.
3. **Each user, optional:** switch on "Approve from phone" for an agent, which installs that
   agent's `await` hook entry; restart running sessions of that agent.
4. **WP-R0:** the person running the spikes needs the phone in hand.

## 10. Is it secure?

**Verdict.** Yes, for what it claims: with remote approval off (the default) the phone relay can
only tell you that a session wants you, in words that reveal nothing, and nothing a phone, a
relay or a network attacker does can change what an agent does. With remote approval on, an
"allow" reaches an agent only if the one paired browser signed that exact request, once, before
it expired, while you were away, for a category you enabled; every other outcome is the ordinary
prompt on the Mac. What remains is mostly the human risk that no protocol removes: approving
something on a phone that you would have refused at your desk.

**Residual risks, worst first.**

1. **Approving a harmful request because it looks harmless** (a malicious repo steering the
   agent). Reduced by: off by default; edits and reads inside the project only by default; shell
   never remote and network behind its own switch; protected paths; full text or no remote approval; the
   read-to-the-end gate; rate limits. Not removed: an edit to an ordinary project file can still
   plant something that runs later. If in doubt, deny and look at the Mac.
2. **The Remote page's host serving bad code.** It could sign approvals for eligible pending
   requests on phones that open it. It cannot copy the key, cannot create requests, and cannot
   exceed the category policy. You are trusting the Bellhop project's GitHub account, as you
   already do for the app itself. Self-hosters can serve their own copy.
3. **An unlocked phone in someone else's hands.** They can approve eligible pending requests
   until you unpair on the Mac. There is no biometric gate in v1.
4. **Malware running as you on the Mac.** Out of scope: it can already approve anything without
   Bellhop (it can edit the agent's hook config, 2.2). The design avoids making it easier
   (posture and keys in the Keychain, peer checks). The waiter's peer check (3.7, 2.4) stops
   impersonation by a stale socket or another user and the listen-fork-exec trick; it is not a
   defence against code that already runs as you.
5. **The QR being captured during the two-minute pairing window by someone who also controls
   the relay.** They could try to pair their own device; the six-digit check is the defence.
   Because they hold `S` they can read and forge every box, so the code is built so that no one
   can search for it: the Mac commits to `nMac` before it sees the phone's key, the phone picks
   `nPhone` after seeing the commitment, and the Mac reveals `nMac` last. Whoever sits between
   them has one try at a one-in-a-million match, and a wrong guess is a visible mismatch. The page
   stores nothing until you press "They match". A QR captured later cannot approve anything,
   but can read request details until you re-pair, and can re-seal requests; it cannot make a
   re-sealed one approvable, because the signature covers the exact sealed text (`ct`).
6. **Metadata.** The relay operator (and Google and Apple when using ntfy.sh) learns that you
   use Bellhop, when sessions want you, how often you approve, and your IP addresses. Self-hosting
   ntfy reduces what ntfy.sh sees to a topic hash and a message id.
7. **Availability.** The relay, the push services, the page host or iOS storage eviction can each
   stop alerts or approvals. The result is always the same: the agent waits at its normal prompt.
8. **Keychain accessibility class.** `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` has
   limited effect on the file-based login keychain without `kSecUseDataProtectionKeychain`, which
   needs entitlements an ad-hoc build lacks. The item is still protected by the login keychain's
   own lock and per-app access control. Accepted.

**What you are trusting.**

| Party | Trusted for | Not trusted for |
|---|---|---|
| ntfy operator, Google FCM, Apple APNs | delivering alerts; not flooding you | confidentiality of details; integrity or authenticity of decisions |
| The Remote page's host (the Bellhop project) | serving honest code to your phone | holding any secret (it never receives one) |
| Your phone's browser and lock | keeping the signing key and requiring your unlock | - |
| Your Mac's login Keychain | keeping the pairing secret and the posture | - |
| Claude Code and Codex | honouring a hook's allow/deny as documented (C2, X2) and their own deny rules (C3) | - |
| Bellhop | applying the policy in 3.8 and never emitting an allow without a verified signature | - |

## Approval

Approved by Hunter on 2026-12-05, as written. Builds after the hardening and sound-settings plans, starting with the R0 on-device spikes.

The re-plan of 2026-12-06 (5.1, WP-R6a to R6c, WP-R7, 6.5 and the notes it added to 3.5, 3.7, 3.8,
3.12 and section 4) was written after that approval.
