# Bellhop Remote wire protocol

How the Bellhop app on a Mac and the Bellhop Remote page on a phone talk through an ntfy server:
pairing, the messages in each direction, the signed reply, and test vectors. It is written for
anyone who implements the phone page or another client.

Alerts are clear text. Everything else is protected: request details and the pairing messages are
AES-GCM boxes, a reply is an ECDSA signature made by a key that stays on the phone, and an
acknowledgement carries a MAC. The ntfy server only carries the messages.

Screen layout and wording, and the Mac's approval policy (which tools and paths are eligible, and
how many requests it admits), are not part of the wire protocol and are not described here.

The code is the reference. Where this document and the code differ, the code is right.

| Part | Files |
|---|---|
| Phone page | `docs/remote/relay.mjs` (protocol helpers, then page wiring), `docs/remote/index.html` |
| Page tests and vectors | `docs/remote/relay.test.mjs`; run `node --test docs/remote/` |
| Mac: keys, boxes, messages, reply verifier | `Sources/Bellhop/RelayCrypto.swift`, `Sources/Bellhop/RelayProtocol.swift` |
| Mac: pairing, requests, acknowledgements, transport | `PhonePairing.swift`, `PhoneNotifications.swift`, `ApprovalCoordinator.swift`, `ApprovalPending.swift`, `NtfyTransport.swift`, all in `Sources/Bellhop/` |
| Mac vectors | `RelayVectors` in `Tests/BellhopTests/RelayCryptoTests.swift` |

## Channels

Everything goes through one ntfy server: `https://ntfy.sh` unless the user chose another. Its
address must be `https` with no userinfo, query or fragment. An optional access token is sent as
`Authorization: Bearer <token>`. Neither side follows a redirect, because a redirect could carry a
topic to another host. A pairing has three topics, derived under Keys and topics:

| Topic | Direction | Carries |
|---|---|---|
| alert | Mac to phone | Clear-text alerts. The ntfy app on the phone subscribes to it. |
| data | Mac to phone | Encrypted request details, the pairing commitment and reveal, acknowledgements. Nobody subscribes to it in the ntfy app, so it never notifies; the page polls it. |
| reply | phone to Mac | The pairing hello and signed replies. The Mac holds a live stream on it. |

Publishing and reading:

- The Mac publishes with ntfy's JSON publish: `POST <server>` (the server address, not a topic
  path), `Content-Type: application/json`, body `{"topic":"<topic>","message":"<text>"}`. Alerts
  add `title`, `priority` and, for approvals, `click`. The Mac sends `User-Agent: Bellhop`.
- The page publishes with `POST <server>/<topic>`. The body is the JSON text of the message, which
  ntfy stores as the event's `message`.
- The Mac reads the reply topic as a live stream: `GET <server>/<reply topic>/json?since=30s`. Each
  line is an ntfy event object. Only an event whose `event` is `message` carries a payload, its
  `message` string. An `open` event means the stream is up. `keepalive` lines are dropped.
- The page reads the data topic by polling: `GET <server>/<data topic>/json?poll=1&since=<window>`,
  with a window of `10m` (`5m` while pairing). It keeps events whose `event` is `message` and whose
  `message` is a string, and skips the rest.

The `message` of a data-topic event is a bare box (one base64url string, see Boxes) or a JSON
object, which starts with `{`. A request, commitment or reveal is always a bare box; only
acknowledgements are JSON objects on the data topic, and a request wrapped in JSON is ignored.

## Encodings and primitives

- base64url is RFC 4648 section 5 without padding. The Mac accepts only the canonical spelling.
- hex is lowercase. base32 is RFC 4648 section 6, lowercase, without padding.
- Text is UTF-8. The Mac writes JSON with sorted keys and without escaping `/`. Do not depend on key
  order, and hash or sign the exact bytes received, never a re-serialisation of them.
- Primitives: HKDF-SHA256, AES-256-GCM (12-byte nonce, 16-byte tag), HMAC-SHA256, SHA-256, and ECDSA
  on P-256 with SHA-256. A signature is raw `r || s`, 64 bytes. A public key is X9.63 uncompressed:
  65 bytes, starting with the byte 4.

Context strings, exact ASCII:

| String | Used for |
|---|---|
| `bellhop-relay-v1` | HKDF salt |
| `bellhop-v1\|<pid>\|<kind>` | AES-GCM associated data of a box |
| `bellhop-commit-v1` | prefix of the commitment hash |
| `bellhop-sas-v2` | prefix of the comparison-code hash |
| `bellhop-reply-v2` | first line of the text a reply signs |
| `bellhop-ack-v1` | first line of the text an acknowledgement MAC covers |

## Keys and topics

The Mac generates `S`, 32 random bytes, for each pairing. Everything else is
`HKDF-SHA256(ikm = S, salt = "bellhop-relay-v1", info = <label>, L bytes)`:

| Label | L | Use |
|---|---|---|
| `pid` | 8 | Pairing id, 16 lowercase hex characters. Not secret. |
| `topic-alert` | 20 | Alert topic name. |
| `topic-data` | 20 | Data topic name. |
| `topic-reply` | 20 | Reply topic name. |
| `enc` | 32 | `K_enc`, the AES-256-GCM key for boxes. |
| `ack` | 32 | `K_ack`, the HMAC-SHA256 key for acknowledgements. |

A topic name is `bh` followed by the lowercase base32 of its 20 bytes: 34 characters.

The phone generates an ECDSA P-256 key pair in the page (WebCrypto, `extractable: false`) and keeps
the `CryptoKey` in IndexedDB, one record per `pid`. The Mac stores only the public key. The page
holds `K_enc` and `K_ack` as non-extractable `CryptoKey`s and never stores, shows or logs `S`.

## Boxes

A box is `base64url( nonce(12) || ciphertext || tag(16) )`: AES-256-GCM under `K_enc`, a fresh
random nonce for every box, associated data `bellhop-v1|<pid>|<kind>`. `<kind>` is `req`, `hello`,
`commit` or `reveal`. The kind is authenticated, so a box of one kind never opens as another. A box
that decodes to fewer than 28 bytes, or does not open, is not for this pairing and is ignored.

## Pairing

### The link

The Mac shows this URL as a QR code:

```
<page URL>#v=1&s=<base64url(S)>[&u=<server URL>][&t=<access token>]
```

`u` appears only when the server is not `https://ntfy.sh`, and `t` only when an access token is set.
Their values are percent-encoded: every character outside `A-Za-z0-9-._~`. The fragment is never
sent to the page's host. The page accepts a link only when `v` is `1`, `s` decodes to exactly 32
bytes, no key repeats, no key other than `v`, `s`, `u` and `t` is present, and `u` is a plain
`https` URL. It derives the keys, then removes the fragment from the address bar at once
(`history.replaceState`). Two more routes use the fragment: `#r=<rid>` alone (1 to 64 base64url
characters) opens one request, and an empty fragment lists the pending ones.

### Flow

1. Mac: generates `S` and a 32-byte nonce `nMac`, keeps both in memory only, subscribes to the reply
   topic, and when the stream reports `open` publishes the commitment to the data topic. The QR
   appears once that publish has succeeded. A pairing not confirmed within 120 s is abandoned, and
   `S` and `nMac` are discarded.
2. Phone: opens the link, derives the keys and topic names, generates its key pair and removes the
   fragment. Nothing is stored. If a record for the same `pid` exists it stops and never
   overwrites it.
3. Phone: reads the commitment from the data topic. It needs exactly one distinct commitment. With
   none available it waits, and this wait may be retried. A second, different commitment ends
   pairing, on that read or on any later one.
4. Phone: generates `nPhone`, 32 random bytes, and publishes the hello to the reply topic.
5. Mac: on the first valid hello, publishes the reveal to the data topic. The same hello again is
   ignored. A hello with different contents ends pairing on the Mac. A hello that arrives before
   the commitment is published and the QR is showing is ignored. The Mac reads the reply stream
   while pairing; if that stream ends or fails, or delivers more than 64 lines, pairing ends.
6. Phone: reads the reveal. It must hold 32 bytes whose commitment hash equals the commitment read
   in step 3; otherwise pairing ends.
7. Both sides compute the comparison code and show it, and each asks its user whether the two
   codes match. The page stores its record only when its user says they match, and only if no
   record for that `pid` exists. The Mac stores the pairing only when its user confirms, and then
   sends a test alert. Cancel or timeout on the Mac discards `S` and `nMac`.

Once the page tries to publish the hello, nothing is retried, even if that publish failed, because
it may still have been delivered. The relay has then seen the phone's key and nonce, and a retry
with the same values would let someone who withholds the reveal search for a commitment that makes
both codes agree. Any failure from then on ends pairing: the page wipes `nPhone` and its key pair,
and the next attempt needs a new QR (a new `S`), a new key pair and new nonces. Only the wait for
the commitment in step 3 may be retried.

| Message | Topic | From | Shape |
|---|---|---|---|
| commitment | data | Mac | bare box, kind `commit`, plaintext `{"c":"<hex>"}`, where `<hex>` is `SHA-256("bellhop-commit-v1" \|\| nMac)` |
| hello | reply | phone | `{"v":1,"t":"hello","p":"<pid>","box":"<box>"}`; the box is kind `hello`, plaintext `{"n":"<base64url nPhone>","pub":"<base64url public key>"}` |
| reveal | data | Mac | bare box, kind `reveal`, plaintext `{"n":"<base64url nMac>"}` |

The Mac parses a hello strictly. The object has exactly the keys `v`, `t`, `p` and `box`, with `v`
1 and `t` `hello`. `p` is the pairing id. The box opens as kind `hello` and its plaintext has
exactly `n` and `pub`: `n` decodes to 32 bytes, and `pub` to 65 bytes that form a valid P-256 point.

### Comparison code

Six digits: the first four bytes, big-endian, of `SHA-256("bellhop-sas-v2" || nMac || nPhone || pub)`,
modulo 1,000,000, zero-padded. `nMac` and `nPhone` are 32 bytes and `pub` is the 65-byte public
key. Both sides show it as two groups of three digits, for example `576 511`. The Mac commits to
`nMac` before it sees the phone's key and nonce and reveals it only afterwards, so neither side can
choose its half after seeing the other's, and someone holding the QR cannot search for a key that
makes the codes agree.

### Manual pairing and pairing again

When the page cannot be used, the Mac shows the server address and the alert topic as text for the
user to enter in the ntfy app. That pairing has no phone key: it receives alerts only, and approval
is unavailable.

The Mac keeps one pairing and installs another only after the first is removed. Every pairing uses a
fresh `S`, so the topics, the keys and the phone's key all change. A page may hold records for
several Macs, one per `pid`, and can forget each of them.

## Messages from the Mac

### Alert (alert topic, clear text)

```json
{"topic":"<alert topic>","title":"Bellhop","message":"Claude needs you","priority":4,
 "click":"<page URL>#r=<rid>"}
```

The relay, the push services behind it, the lock screen and notification history can all read an
alert. `message` is one of:

| Message | Priority |
|---|---|
| `<Agent> needs you` | 4 |
| `<n> sessions need you` (several alerts coalesced) | 4 |
| `<Agent> finished` | 3 |
| `<Agent> hit an error` | 3 |
| `Bellhop test notification` (the test alert) | 3 |
| `Local PR signal · ready to merge` (opt-in external signal) | 4 |
| `Local PR signal · review passed` (opt-in external signal) | 3 |
| `Local PR signal · review feedback` (opt-in external signal) | 4 |
| `Local PR signal · checks failed` (opt-in external signal) | 3 |
| `Local PR signal · merge conflict` (opt-in external signal) | 3 |
| `Local PR signal · merged` (opt-in external signal) | 3 |
| `Local PR signal · merge needs review` (opt-in external signal) | 4 |

`<Agent>` is `Claude` or `Codex`. If the user has opted in to session names in alerts,
` · <title>` (a middle dot between spaces) is appended to `<Agent> needs you`, `<Agent> finished`
and `<Agent> hit an error`, but not to an approval alert, the coalesced alert, the test alert or an
external signal alert. The title is the session's authored or resolved title, cut to 40 characters.
A title that trips the Mac's secret scrubber is left out. An alert has no tags, attachments, actions
or icon. `click` is present only for an approval request and carries the request id and nothing
else; external signal alerts never include a `click` URL. Apart from that opt-in title, the text of
an alert never contains a command, a path, a prompt, assistant text, a session id, a topic, or
anything derived from a tool input.

### Request detail (data topic)

Sent for an approval request only, as a bare box of kind `req`. The plaintext is a JSON object with
exactly these fields, `v` 1 and `t` `req`:

```json
{"v":1,"t":"req","rid":"…","sid":"…","agent":"Claude","title":"…","where":"…",
 "tool":"Edit","cat":"edit","show":"…","digest":"…","exp":1796472000}
```

| Field | Meaning |
|---|---|
| `rid` | Request id: 16 random bytes, base64url (22 characters). |
| `sid` | The agent's session id. |
| `agent` | `Claude` or `Codex`. |
| `title` | The session's authored or resolved title, cut to 40 characters, its trailing spaces dropped, and then written as `show` writes a one-line value, so escapes can make it longer. Empty when there is none or it trips the Mac's secret scrubber. |
| `where` | The project folder's name, written as `show` writes a one-line value. |
| `tool` | The tool's name. |
| `cat` | `edit`, `read` or `net`. A page refuses any other value. |
| `show` | The complete decision-relevant text: the tool, what it targets (a resolved path, a pattern, a URL) and, for an edit, the whole new text. Its layout is below. |
| `digest` | SHA-256, lowercase hex, of the tool input re-serialised with sorted keys and unescaped slashes. |
| `exp` | The Mac's expiry as Unix seconds, an integer. The phone's countdown is cosmetic: see Verifying a reply. |

The Mac writes `show` like this:

- The first line is the tool and what it targets. For `net` it is the tool alone.
- A `NotebookEdit` has a second line, `<mode> cell <id>`, where the mode is `replace`, `insert` or
  `delete`. An `edit_mode` that is missing or not a string reads `replace`, and a `cell_id` that is
  missing or not a string reads `?`; a value that is not a string also has a field line. A request with
  any other mode word, or a cell named `?`, cannot be approved from the phone.
- A `Glob` or `Grep` has a second line, `in <folder>`: what it searches, as a resolved path, which is
  the project folder when the request names none. A `Grep` then has `glob: <value>` and
  `type: <value>` where the request has them, written as one-line values, not JSON.
- **Free text is quoted.** Every line of free text (content, source, patch, old and new strings) starts
  with `> `, blank lines included. Lines split on U+000A alone. A line that does not start with `> ` is
  the Mac's own, so no text of a request passes for one.
- An `Edit` is `--- replace` (or `--- replace (every occurrence)`), the old string, `--- with` and the
  new string. A `MultiEdit` has one such block for each edit.
- For `edit` and `read`, an input field that the rest of the text does not cover has a line of its
  own, `key: <value as JSON>`. An empty key, or one with anything but ASCII letters, digits, `_` and
  `-`, is written as a JSON string. An `apply_patch` working directory, which must be the project
  folder, adds none.
- In an edit the call's field lines come before the free text. A `MultiEdit` edit with fields of its
  own has their lines above its block, under a line `--- edit`, so they are not read as the call's. In
  a read the field lines are last.
- For `net`, the whole input is written as indented JSON.
- **Characters** are judged by the allowlist and the look-alike check of the Mac's approval card.
  Written as they are: printable ASCII, the letters and digits the card draws from the Latin, Greek,
  Cyrillic, kana, Han and Hangul blocks, and up to two combining marks (U+0300 to U+036F) above or
  below a letter or digit. Written as a code, `‹U+202E›` (U+2039, `U+`, at least four uppercase hex
  digits, U+203A): every other character, `‹` included; a character outside ASCII that could pass for
  ASCII; and a whole word (the text between spaces, and in free text between spaces or tabs) when those of
  its characters that would be written as they are include one outside ASCII and together could pass for
  ASCII. The rule covers every value
  of the request in `show`: free text (where U+000A ends a line and tabs stay), one-line values such as
  a path or a pattern (where newlines and tabs are codes too) and the JSON of a field line or of `net`
  (whose layout newlines stay). `title` and `where` are written as one-line values.
- **A blank that ends a line** would be drawn as nothing, so it is a code too. A one-line value's own
  trailing spaces are each `‹U+0020›` wherever the value stands, even with the Mac's text after it on the
  line. In free text each space and tab of the run of blanks that ends a line is `‹U+0020›` or `‹U+0009›`,
  so a line of only blanks is all codes. The Mac's own spaces, such as the one in `> ` on an empty line,
  stay. Every other blank is sent as it is: other tabs in free text are drawn as tabs, so a tab can look
  like a run of spaces. Where a row wraps at a run of spaces or tabs, the page does not show how many there
  are, however long the run: they hang past the edge, so that they cannot push text out of view.

The page splits `show` on U+000A and draws each line as a block of its own, its characters unchanged.
A wrapped row is indented, so none starts where a line starts, and a quoted line has a bar down its
left side.

Show all or nothing: a user must never approve text they were not shown. If the plaintext would
exceed 2,600 bytes, or its text trips the Mac's secret scrubber, the Mac does not send the request
and it cannot be approved from the phone. The size is tested first. The scrubber's rules read the text
of `show`, the title and the folder's name before anything is quoted or written as a code, and the
strings written as JSON also unescaped. Where the call's field lines stand between an edit's header and
its text, they also read the two without those lines. Each of these is read three ways: as it is; with
format characters taken out, control characters and line breaks turned into spaces, and runs of space
closed up; and that way again with every default-ignorable code point taken out first, since some of
those, such as U+034F, U+3164 and the variation selectors, are not format characters.

`ct` is never sent. It is the SHA-256, lowercase hex, of the exact plaintext bytes above. The Mac
computes it when it seals and keeps it in its pending table; the page computes it from the bytes it
decrypts. The reply signature covers it, so an approval is valid only for the text the Mac sealed,
not for another box that reuses the `rid`. A page that opens two boxes with the same `rid` and
different plaintexts shows neither and marks the request as conflicting; it cannot be answered. The
same plaintext sealed twice is not a conflict.

### Acknowledgement (data topic)

A JSON object the Mac publishes after it handled a reply:

```json
{"v":1,"t":"ack","p":"<pid>","rid":"<rid>","r":"applied","mac":"<base64url>"}
```

`mac` is `HMAC-SHA256(K_ack, "bellhop-ack-v1\n<pid>\n<rid>\n<r>")`, base64url. `r` is one of:

| `r` | Sent when |
|---|---|
| `applied` | the reply was accepted and the decision reached the waiting hook |
| `late` | the first reply that names a request already expired or cancelled |
| `rejected` | five bad signatures cancelled the request |

The Mac publishes at most one acknowledgement per `rid`, after the waiting hook has been answered or
closed; a failed publish is not retried. A reply rejected for any other reason (malformed, wrong
pairing, unknown `rid`, a bad signature before the fifth) gets none. The reference page keeps the
last acknowledgement it reads for a `rid`, so a second one could turn "applied" into "late".

## Messages from the phone

### Reply (reply topic)

```json
{"v":1,"t":"reply","p":"<pid>","rid":"<rid>","d":"allow","sig":"<base64url, 64 bytes>"}
```

`d` is `allow` or `deny`, and the page signs nothing else. `sig` is ECDSA P-256 with SHA-256, raw
`r || s`, over the UTF-8 bytes of these eight lines joined by line feeds, with no trailing line
feed:

```
bellhop-reply-v2
<pid>
<rid>
<d>
<sid>
<digest>
<exp>
<ct>
```

`exp` is written as decimal digits. `sid`, `digest`, `exp` and `ct` are not transmitted. The page
takes them from the decrypted request, `ct` from the exact bytes it decrypted. The Mac takes them
from its own pending table, `ct` from the plaintext it sealed. A reply therefore verifies only for
this pairing, this request, this decision, this session, this exact tool input, this expiry and
this exact displayed text.

## Verifying a reply

The Mac runs these checks in order. The first failure rejects the line with that reason.

| # | Check | Reason |
|---|---|---|
| 1 | The ntfy line is at most 4,096 bytes and its `event` is `message`. The `message` is at most 512 bytes. It is a JSON object with exactly the keys `v`, `t`, `p`, `rid`, `d`, `sig`, all strings except `v`, with `v` 1 and `t` `reply`, and `sig` is canonical base64url that decodes to 64 bytes. | `malformed` |
| 2 | `p` is the current pairing id. | `wrong_pairing` |
| 3 | `rid` is in the pending table. | `unknown_rid` |
| 4 | The entry is waiting: it has not been answered or ended. | `replay` |
| 5 | The entry's deadline on the Mac's monotonic clock has not passed. | `expired` |
| 6 | `d` is `allow` or `deny`. | `malformed` |
| 7 | The signature verifies under the phone's public key over the text above. | `bad_sig` |

On success the entry becomes consumed before the answer is written to the waiting hook, so a repeat
of the same line is `replay`. One valid reply is accepted per `rid`.

- Five bad signatures for one `rid` cancel it: the waiting hook gets no decision, so the agent asks
  on the Mac as it would without Bellhop.
- More than 30 lines within 10 s on the reply stream close the stream, cancel every pending
  request and block remote approval for 5 minutes.
- If approval is paused, or the pairing record changes or is removed, every pending request is
  cancelled and the stream is closed; later replies are not read. If the stream ends or fails while
  requests are waiting, they are all cancelled, and the stream is not reopened for them.
- The pending table is in memory only. Quitting or crashing Bellhop drops every pending request.
- Expiry is judged only on the Mac's monotonic clock, from the moment the request was created. The
  phone's clock is never trusted.

### Order of events for one request

1. The Mac opens the reply stream (`since=30s`) if none is open, and waits for its `open` event. If
   that has not arrived within 5 s the request is cancelled.
2. It publishes the request box to the data topic.
3. Only then it publishes the alert, with `click`. A phone is never told about a request the Mac
   cannot yet hear an answer to.
4. After a reply is handled, the Mac publishes the acknowledgement, when the rules under
   Acknowledgement give one.

The stream stays open while a request is pending and for 30 s after the last one ends, so a late
reply still gets its `late` acknowledgement. With phone approval off, the Mac opens the reply
stream only while pairing.

## What the page checks

- Every box must open under `K_enc` for the pairing's `pid` and the expected kind. One that does
  not is skipped, not treated as an error.
- A request plaintext must be valid UTF-8 and parse with the types above: `v` 1, `t` `req`, string
  `rid` (1 to 64 base64url characters), `sid`, `agent`, `title`, `where`, `tool`, `show` and
  `digest`, a `cat` of `edit`, `read` or `net`, and an integer `exp`. Otherwise it is skipped.
- `ct` comes from the decrypted bytes, never from a re-serialised object, and must be 64 lowercase
  hex digits before the page signs.
- An acknowledgement counts only if `v` is 1, `t` is `ack`, `p` is this pairing, `r` is `applied`,
  `late` or `rejected`, and `mac` verifies under `K_ack`. After sending a reply the page polls the
  data topic three times over six seconds for one, and otherwise reports no confirmation.
- Once the page has started to send an answer for a `pid` and `rid`, it offers only that answer for
  that request, after a failed send, no confirmation, reopening or a reload: a failed publish may still
  have reached the Mac, and an acknowledgement names the request, not the answer. To change the answer,
  the person uses the Mac. Before it sends, the page writes to `localStorage` the `pid`, the `rid`, the
  answer and `exp`, and never the request's text or any key. Loading the page and recording an answer
  drop entries more than a day past their `exp`. Forgetting a pairing keeps its entries, because
  another open tab may still hold the pairing. Where storage is missing or refuses, the rule holds
  only until the page is closed or reloaded.
- A request is hidden from the list when it has expired by the page's clock or has a verified
  acknowledgement.

## Limits and timing

| Limit | Value |
|---|---|
| Reply or hello line the Mac reads | 4,096 bytes; a longer line is dropped whole |
| Reply or hello `message` | 512 bytes |
| Lines the Mac reads on the reply stream while pairing | 64; more ends pairing |
| Request plaintext | 2,600 bytes; a larger request is not sent |
| Topic and `since` values the Mac puts in a URL | 1 to 64 characters of `A-Za-z0-9_-` |
| Lines kept for a slow reader of the reply stream | the newest 64 |
| Reply-stream flood | more than 30 lines in 10 s |
| Bad signatures per request | 5 |
| Request lifetime | 300 s for Claude, 120 s for Codex, on the Mac's monotonic clock |
| Reply stream to open | 5 s from subscribing to the `open` event |
| Reply stream held | while a request is pending or pairing is in progress, and 30 s after the last request ends |
| Mac publish | 5 s timeout, `https` only, redirects refused |
| Unconfirmed pairing | abandoned after 120 s |
| Page's acknowledgement polling | 3 polls over 6 s |

## Test vectors

Test input only: `S` = the 32 bytes `00 01 02 … 1f`. These are published test values, not secrets.

| Item | Expected |
|---|---|
| `pid` | `2f250188ab592766` |
| alert topic | `bh4tghqz6hchxoiqbbpajhdcgsm57hxvgb` |
| data topic | `bhmhnrvqry27342t5gfm5zqer344etqywq` |
| reply topic | `bhs3hqweztwu5b5fxfauxvveh4xdoox5xj` |
| Box: plaintext `{"v":1,"t":"req","rid":"AAECAwQFBgcICQoLDA0ODw"}`, nonce `000102030405060708090a0b`, aad `bellhop-v1\|2f250188ab592766\|req` | `AAECAwQFBgcICQoLX9Cs9i7SPLxs3dl08iwDlxF7iwTrw8BO34Xf9LvyFY87EVCl3mY9AYDRSXiFrvj2VHaHqSLhmXb5Ymm0FVR-nA` |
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

The same values are asserted by `RelayVectors` in `Tests/BellhopTests/RelayCryptoTests.swift` and by
`V` in `docs/remote/relay.test.mjs`. Both suites also check that the signature fails when any one
signed field changes.
