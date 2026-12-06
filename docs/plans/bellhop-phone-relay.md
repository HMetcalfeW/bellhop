# Bellhop: phone alerts and remote approve/deny (the phone relay)

Security design and build plan. Builds **after** `docs/plans/bellhop-codex-and-hardening.md` and
`docs/plans/bellhop-sound-settings.md` have landed; it reuses their types (`SoundMoment`,
`SoundAgent.bucket`, the settings routes, `Paths.support`, `TestEnv`) and edits files they wrote
only in the last package. The playbook (`~/.claude/skills/playbook/SKILL.md`) binds every builder:
stage only, never commit, no files outside the package, positive and negative tests.

Every decision here is made. There are no `needs Hunter` items. The only human actions are the
physical one-time setup steps in section 9.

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
| C4 | In an interactive session the terminal prompt is shown **while** the hook runs; the first to decide wins. | docs: "the hooks run alongside your host, and whichever decides first applies" (stated for `--permission-prompt-tool`/`canUseTool`); binary @357956692: the interactive handler starts `s.runHooks(…)` inside an un-awaited `(async()=>{…})()` and applies its result only `if(!z\|\|!_())return` (a claim-once guard) | verified in the binary, **unverified on device**: spike S2. Fallback: away gating means nobody is at the prompt anyway, and the wait drops to 120 s. |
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
| X5 | Whether `allow` is honoured end to end, whether Codex shows its own approval UI while the hook runs, and how `timeoutSec` applies to PermissionRequest. | none | **unverified**: spike S5. Fallback: Codex is alerts-only. |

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
`unlink`. Per connection: check peer uid; read one line (at most 128 KB, 2 s); hand to the
coordinator; write at most one reply line; close. A read source watches for EOF: when the agent
kills the waiter (the user answered locally, or the session ended) the coordinator cancels the
request and audits `local_answer`. At most 8 connections; the ninth gets `{"d":"none"}`.

**Never auto-allow.** Every path other than a verified, signed `allow` produces no output:
relay off, paused, not paired, not away, ineligible, rate-limited, publish failed, stream
failed, flood, expired, bad signature, app quit, waiter killed.

### 3.8 When remote approval is allowed

The coordinator answers `{"d":"none"}` at once unless **every** rule passes:

1. Paired with a phone key, not paused, approval on for this agent.
2. **Away:** screen locked (`CGSessionCopyCurrentDictionary` `CGSSessionScreenIsLocked`), or
   display asleep, or `CGEventSource.secondsSinceLastEventType(.combinedSessionState, …)` at
   least the threshold. No Accessibility or Input Monitoring permission is used.
3. `permission_mode` is `default` or `acceptEdits`.
4. The tool maps to an enabled category (a command-running tool never does; see rule 7):

| Category | Tools | Default | Extra rule |
|---|---|---|---|
| `edit` | `Edit`, `Write`, `MultiEdit`, `NotebookEdit`, Codex `apply_patch` | on | every target path inside the project and not protected |
| `read` | `Read`, `Glob`, `Grep` | on | path inside the project; a `Grep` only on one existing regular file (rule 6) |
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
   `~/.claude` and `~/.codex`** whatever the project is. A `Grep` `glob` or a `Glob` `pattern` is
   refused when it: names any of these (including inside `{a,b}` alternatives); contains `\`, `?`
   or `[`; has a segment that starts with `.` and contains `*`, `?`, `[` or `{` (`.e*`, `.gi*/config`,
   `**/.ss*/*`); or has any segment that, read as an `fnmatch` pattern with a leading dot not
   special, matches a protected name (`*.pe*` matches `.pem`; a bare `*` matches everything, so it
   is refused; so are `*.json`, `*.rs`, `*.toml`, `*.yml`, `*.yaml` and `*.md`). A bare `**` segment
   only recurses and is skipped, so `*.swift` and `Sources/**/*.swift` stay eligible, but a glob
   whose segments are all `**` (`**`, `**/**`, `{**,**}`) reaches everything and is refused. `Glob`
   exposes file names only, never contents. **A `Grep` is remotely eligible only when `path` is
   given and resolves to one existing, non-protected regular file.** A directory or recursive
   search (no `path`; `**`, `**/*.json`, `!*.swift`, `type`) would read hidden, unignored protected
   files (`.envrc`, `.npmrc`, `.claude/settings*.json`) while the phone shows only the pattern, so
   it is refused with reason `directory_search` and answered on the Mac. Its `glob`, `type` and
   `path` are all part of the text the phone shows. An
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

An ineligible request still produces a normal alert ("needs you", or "needs you at the Mac" when
approval is on but this request failed rules 3-9).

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
- **Remote approve/deny: built, off by default, and its switch is shown only if spike S5
  passes**, because X2 proves the output format but not the behaviour. If S5 fails, the Codex
  row in Settings reads "Alerts only" and `approve-install codex` is not offered.
- Codex waits 120 s, not 300 s, until S5 shows whether its own UI stays usable meanwhile.
- The output is the bare `allow`/`deny` shape, which is the only shape Codex does not fail
  closed on (X2).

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
| R5 | `KeychainSecretStore`, `NtfyTransport`, `SystemPresence`, `SystemRelayClock` | R7 |
| R6 | `DecisionServer`; `RelayCoordinator` (`moment(session:moment:)`, `request(_:reply:)`, `beginPairing() -> PairingSession`, `pause()`, `resume()`, `unpair()`, observable `state`) | R7 |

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
| 2 | R5, R6 | 2 |
| 3 | R7 | 1 |

R0 gates only the items it names: S2 gates Claude's 300 s wait; S5 gates the Codex switch; S1 and
S3 gate nothing (their fallbacks are built in) but decide README wording. Waves 1 and 2 may start
before R0 finishes.

### WP-R0 - Spikes (no production code; scratchpad only; results reported in the handoff)

Each spike uses throwaway topics and a throwaway key, never the user's pairing. Nothing is
installed into the real `~/.claude` or `~/.codex`; S2 and S5 use a scratch project directory and
a project-local settings file or a temporary `CODEX_HOME`.

| # | Question | Procedure | Pass | If it fails |
|---|---|---|---|---|
| S1 | Does an iOS tap deliver the fragment to the browser that was paired? Does `ntfy://` subscribe? | Serve a scratch copy of the page from GitHub Pages (or any HTTPS static host). Scan a QR for it with the iPhone camera; let it store a marker in IndexedDB. Subscribe the ntfy iOS app to a throwaway topic. Publish one message whose `click` is the page URL plus `#r=test123`. Tap the notification. Then tap an `ntfy://ntfy.sh/<topic>` link on the page. | The page opens showing the marker **and** `test123`; the link opens ntfy subscribed. | README tells iOS users to bookmark the page and open it after an alert (list mode); "Copy topic" becomes the primary subscribe step. No code change. |
| S2 | Claude: is `allow` honoured while the terminal prompt is showing, and does a local answer end the hook? | Scratch project with `.claude/settings.local.json` holding one `PermissionRequest` hook: a script that sleeps 20 s then prints the bare allow JSON, logging start, signals and exit to a scratch file. Start `claude` there, ask for `touch spike.txt`. Run A: wait. Run B: answer the prompt by hand within 5 s. | A: the prompt is visible during the sleep and the command runs at about 20 s with no keypress. B: the log shows the script signalled or orphaned and the command ran once. | If the prompt is hidden while the hook runs: Claude's expiry becomes 120 s (table in 3.7). If `allow` is not honoured: Claude approval is not offered; alerts only. |
| S3 | Does ntfy.sh accept the page's cross-origin calls? | From the scratch page's console on the phone: `fetch` POST a 100-byte body to a throwaway topic, then `fetch` `…/json?poll=1&since=1m`. | Both succeed and the posted body is read back. | The default server cannot carry replies; approval requires a self-hosted server with CORS open, and the README says so. Alerts are unaffected. |
| S4 | Does an IndexedDB `CryptoKey` survive a day on iOS, and can it still sign? | After S1, leave the phone 24 hours without visiting the page, then open it and sign a test string. | Key present and signs. | README notes that iOS may ask for re-pairing after idle periods. No code change. |
| S5 | Codex: is `allow`/`deny` honoured, is Codex's own approval UI usable while the hook runs, and what does `timeoutSec` do? | Temporary `CODEX_HOME` with one trusted `PermissionRequest` hook (same sleep-then-allow script, `timeoutSec` 60), using the mock model setup in `ws-codex/`. Trigger a command that needs approval. Run A: wait. Run B: script prints deny. Run C: script sleeps 90 s. | A: command runs with no click. B: Codex reports the denial. C: Codex falls back to its own prompt after 60 s. Record whether the UI was usable during the sleep. | Any of A-C failing: Codex is alerts-only (3.10). |
| S6 | Do the presence APIs work unsigned and while locked, and does `sharingType = .none` hide the pairing sheet? | A 30-line scratch Swift script prints lock state and idle seconds once a second; lock the screen; read the output afterwards. Show a scratch window with `.none` and take a screenshot and a screen recording. | Lock state flips and idle seconds grow; the window is absent from both captures. | Presence: fall back to idle time plus the `com.apple.screenIsLocked` distributed notification. Capture: README states the QR is not capture-proof; the 120 s limit and the phone-key design still hold. |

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

#### WP-R6 - Decision server and coordinator

- **Owns:** `Sources/Bellhop/DecisionServer.swift`, `RelayCoordinator.swift`;
  `Tests/BellhopTests/DecisionServerTests.swift`, `RelayCoordinatorTests.swift`.
- **Spec:** 3.3 flow (Mac side), 3.5 (pending table, single use, expiry, flood, on-demand
  stream), 3.7 (`decide.sock`), 3.8 (ordering of checks, alert limits), 3.12. All I/O through the
  seams; tests use fakes for all four.
- **Acceptance:** the scenario table in 6.5 passes with a fake clock (no sleeps over 100 ms).

### Wave 3

#### WP-R7 - Settings, pairing sheet, wiring, docs

- **Owns:** new `Sources/Bellhop/PhoneSettingsView.swift`, `PairingView.swift`,
  `PhoneSettingsModel.swift`, `Tests/BellhopTests/PhoneSettingsModelTests.swift`; and edits to
  files the earlier plans wrote: `SettingsTypes.swift` (a `phone` route), `SettingsView.swift`
  (one row on the main route), `SettingsModel.swift` (route plumbing), `IslandController.swift`,
  `Snapshot.swift`, `README.md`, `docs/TODO.md`.
- **Spec:**
  - Settings > Phone: paired state and Pair/Re-pair/Unpair; pause switch; the alert grid (agent
    by moment); "Only when I'm away" and the threshold; "Session name on lock screen" with its
    caption; per-agent "Approve from phone" with the three category switches (edits, reads,
    network) and no shell switch; "Show Phone Relay Log". Read the existing settings views first and match them.
  - Pairing sheet: QR, countdown, the comparison code with Confirm/Cancel, "Set up by hand".
    `sharingType = .none` while visible. Snapshot mode renders a fixed placeholder pattern and
    the code `000 000`; it never generates `S`.
  - `IslandController`: build the coordinator in `show()` with the real edges; start
    `DecisionServer`; call `relay.moment(session:moment:)` beside the existing
    `sounds.play(agent:moment:)` call; menu items "Pause Phone Relay" and "Show Phone Relay Log";
    run `approve-install`/`approve-uninstall` through `Run.detached` when a switch changes.
  - README "Phone": what leaves the Mac and who can read it; the default posture; setup; how to
    self-host (ntfy with `upstream-base-url` for iOS, ACL advice, hosting your own page copy);
    that Remote Control is the way to type replies to Claude; the residual risks from section 10.
  - `docs/TODO.md`: replace the "Phone alerts and replies (iMessage)" section with a pointer here.
- **Acceptance:** the base gates; `.build/release/Bellhop --snapshot <dir>` renders the Phone
  settings and pairing shots; `grep -rn "UserDefaults" Sources/Bellhop/Relay*.swift
  Sources/Bellhop/Phone*.swift Sources/Bellhop/PairingView.swift` prints nothing.

### After the last package

One reviewer (Opus) gets the diff, this plan and the playbook, with a security brief: try to
obtain an `allow` without a valid signature; try to make the fast path print anything; try to get
a secret into `relay-audit.jsonl`, `UserDefaults`, a log line or a snapshot.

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
- Globs: refused, for `Grep` `glob` and `Glob` `pattern`: `.e*`, `*.pe*`, `.gi*/config`, `.en*`,
  `.git/**`, `**/.ss*/*`, `*`, `*.md`, `*rc`, any `\`, `?` or `[`; eligible: `*.swift`,
  `Sources/**/*.swift`, `src/**/*.{swift,m}`, `*.html`; `Glob` of only `**` forms refused;
  `*.json`, `*.rs`, `*.toml`, `*.md` refused.
- `Grep`: no `path`, a directory, a missing file and a `path` that is a protected file are all
  refused (`.envrc`, `.npmrc`, `.claude/settings.json`); broad globs with or without a `path`;
  one existing regular file is eligible; the real `stat` test accepts a file or a link to one only.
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

### 6.5 Coordinator scenarios (R6, fakes and a fake clock)

| Scenario | Expect |
|---|---|
| Happy path: eligible request, signed `allow` | alert + detail published; waiter gets `allow`; ack `applied`; audit `reply_accepted`, `decision_delivered` |
| Signed `deny` | waiter gets `deny` |
| **Relay down**: publish throws | waiter gets `none` within the 5 s budget; audit `relay_error` |
| Reply stream cannot open | waiter gets `none`; alert still attempted |
| **Expired** | at expiry the waiter gets `none`; a later valid reply gets ack `late` |
| **Replay** | second identical reply: no second write; audit `replay` |
| **Forged** x5 for one `rid` | request cancelled; waiter gets `none` |
| **Flood**: 31 lines in 10 s | stream closed; all pending `none`; approvals blocked for 5 minutes |
| Local answer: waiter connection closes first | entry cancelled; later reply acked `late`; audit `local_answer` |
| Pause while pending; unpair while pending | waiters get `none`; nothing more is published |
| Two sessions pending; replies arrive crossed | each waiter gets its own decision |
| Reply for request A signed over request B's fields | rejected; neither waiter answered |
| Ineligible request | immediate `none`; a plain alert goes out; no detail published |
| Ninth concurrent waiter | immediate `none` |
| Pairing: hello, confirm | Keychain fake holds the config; test alert published |
| Pairing: two different hellos | aborted; nothing saved |
| Pairing: timeout or cancel | nothing saved; `S` gone from memory |
| Alerts: not away with "only when away" on | nothing published |
| Alert text | matches the fixed strings in 3.4; a planted command, path and session id never appear in any published clear-text field |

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
| 6 | Wait length | architect decided: 300 s Claude, 120 s Codex, because Claude's prompt stays live (C4) and Codex's behaviour is unverified (X5). |
| 7 | Reply stream lifetime | architect decided: on demand, because an always-open stream is a standing parser of hostile input and standing metadata. |
| 8 | Deny from the lock screen | architect decided: no, because a relay-forgeable deny is a second, weaker decision path for little gain. |
| 9 | iMessage | architect decided: dropped (1.4). |
| 10 | Free text | architect decided: out of scope; Remote Control for Claude (3.9). |
| 11 | Codex approval | architect decided: gated on spike S5 (3.10). |
| 12 | Certificate pinning, biometric gate | architect decided: not in v1 (3.9); listed as residual risks. |
| 13 | A second push service | architect decided: not now; `AlertTransport` is the seam. |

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
